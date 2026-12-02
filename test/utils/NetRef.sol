// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {NetHook} from "../../src/NetHook.sol";
import {LvrMath} from "../../src/libraries/LvrMath.sol";
import {NetMath} from "../../src/libraries/NetMath.sol";
import {Token1, GrowthX128, SqrtPriceX96} from "../../src/types/Units.sol";

/// @title NetRef: test-only reference model of one LP's account (spec §2.4–2.6)
/// @notice Computes net_c, net_f, H and the exit fee for an LP holding liquidity L_c on [lo, hi) from the
///         pool's public state and the hook's public meter views only: v4 `feeGrowthInside`, hook
///         `lvrGrowthInside`, benchmark index (`phiGNow` + Λ_G), P̂ and the EWMA rate (`closeState`), the
///         meter (`getMeter`) and `minHold`. It never reads NetVault or NetAccountant, and it does not import
///         `LpAccount` or `ExitFee`, so the accountant can be tested against it as an independent oracle.
///         Names follow the glossary in docs/accountant-design.md.
/// @dev Same booking rules as the vault and hook: the account is crystallised into segments at every
///      `checkpoint`, each segment valued at the P̂ of its checkpoint. Callers checkpoint whenever the
///      system under test collects fees (a vault sync), so both value the same fees at the same P̂.
///      Top-ups and partial exits (#22): liquidity, principal, ℓ_f and the short-hold L·seconds are
///      accumulators. A second `deposit` merges the new lot into the account (`_mergeTopUp`: weighted-average
///      entry, benchmark hurdle crystallised into the carry) and `keepFraction` keeps a fraction (partial
///      exit). The merge is per unit of liquidity here, independent of NetVault's per-share indices.
///
///      Rounding (same direction as the accountant: in the LP's favour, i.e. a lower exit fee): vault fees
///      down; vault LVR, L·seconds, benchmark fees and LVR, principal, ℓ_f and the carry up; the fee down.
///
///      Reported excess is E' = excess − hurdleCarry, where excess = net_c − max(net_f, 0). This is the
///      number the fee is the min of, and what the accountant's quote and the vault's `ExitFee` event report.
library NetRef {
    using StateLibrary for IPoolManager;

    /// @dev The pool and hook the account is read from, and the vault's PERF.
    struct PoolContext {
        IPoolManager manager;
        NetHook hook;
        PoolId poolId;
        uint16 perfBps;
    }

    struct RefAccount {
        int24 tickLower;
        int24 tickUpper;
        uint32 entryTimestamp; // 0 = no account
        uint128 liquidity; // L_c: the LP's liquidity on [tickLower, tickUpper)
        uint128 benchmarkLiquidity; // ℓ_f
        uint256 principalToken0; // x0Dep, raw token0
        uint256 principalToken1; // y0Dep, raw token1
        Token1 hurdleCarry; // hwmCarry
        // snapshots at the last checkpoint
        GrowthX128 feeGrowthInside0Snapshot;
        GrowthX128 feeGrowthInside1Snapshot;
        GrowthX128 lvrGrowthInsideSnapshot;
        uint64 secondsInsideSnapshot;
        GrowthX128 feeIndexSnapshot; // Φ_G + Λ_G
        GrowthX128 lvrIndexSnapshot; // Λ_G
        // crystallised since entry
        Token1 vaultFees;
        Token1 vaultLvr;
        uint256 vaultLiquiditySeconds; // Σ L_c·seconds inside (short-hold rule), unscaled
        Token1 benchmarkFees;
        Token1 benchmarkLvr;
    }

    /// @dev Spec net_c = vaultFees − vaultLvr; net_f = benchmarkFees − benchmarkLvr.
    struct PnlSinceEntry {
        Token1 vaultFees;
        Token1 vaultLvr; // realised + stub, or expected (short hold)
        Token1 benchmarkFees;
        Token1 benchmarkLvr;
    }

    /// @dev Growth values now, read from v4 and the hook.
    struct Observation {
        GrowthX128 feeGrowthInside0;
        GrowthX128 feeGrowthInside1;
        GrowthX128 lvrGrowthInside;
        uint64 secondsInside;
        GrowthX128 feeIndex; // Φ_G + Λ_G
        GrowthX128 lvrIndex; // Λ_G
        SqrtPriceX96 sqrtPriceHat; // P̂
    }

    /// @dev What an exit of part of the account would book. `excessOverHurdle` is E' (after the carry).
    struct RefQuote {
        Token1 fee;
        int256 excessOverHurdle;
        int256 pnlVsHodl;
    }

    function observe(PoolContext memory pool, int24 tickLower, int24 tickUpper)
        internal
        view
        returns (Observation memory now_)
    {
        (uint256 fee0, uint256 fee1) = pool.manager.getFeeGrowthInside(pool.poolId, tickLower, tickUpper);
        now_.feeGrowthInside0 = GrowthX128.wrap(fee0);
        now_.feeGrowthInside1 = GrowthX128.wrap(fee1);
        uint256 lvrInside;
        (lvrInside, now_.secondsInside) = pool.hook.lvrGrowthInside(pool.poolId, tickLower, tickUpper);
        now_.lvrGrowthInside = GrowthX128.wrap(lvrInside);
        (uint256 lvrGlobal,) = pool.hook.growth(pool.poolId);
        now_.lvrIndex = GrowthX128.wrap(lvrGlobal);
        // Intended wrap: Φ_G is a modular index.
        now_.feeIndex = GrowthX128.wrap(pool.hook.phiGNow(pool.poolId)) + now_.lvrIndex;
        now_.sqrtPriceHat = _sqrtPriceHat(pool);
    }

    // ---------------------------------------------------------------- mutations

    /// @notice Add `liquidityAdded` on [tickLower, tickUpper) bought with principal (amount0, amount1);
    ///         grows ℓ_f by ⌈value at P̂⌉ / (2√P̂).
    function deposit(
        RefAccount storage account,
        PoolContext memory pool,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidityAdded,
        uint256 amount0,
        uint256 amount1
    ) internal {
        if (account.entryTimestamp == 0) {
            account.entryTimestamp = uint32(block.timestamp);
            account.tickLower = tickLower;
            account.tickUpper = tickUpper;
            _snapshot(account, observe(pool, tickLower, tickUpper));
        } else {
            require(account.tickLower == tickLower && account.tickUpper == tickUpper, "NetRef: one range");
            _mergeTopUp(account, pool);
        }
        SqrtPriceX96 sqrtPriceHat = _sqrtPriceHat(pool);
        account.liquidity += liquidityAdded;
        account.principalToken0 += amount0;
        account.principalToken1 += amount1;
        // Deposit value rounded up (a bigger ℓ_f raises the benchmark, which lowers the fee).
        uint256 depositValueUp = NetMath.value0(amount0, sqrtPriceHat.raw(), true) + amount1;
        account.benchmarkLiquidity += _fullRangeLiquidityUp(depositValueUp, sqrtPriceHat.raw());
    }

    /// @notice Partial exit: crystallise, then keep `keptShares` of `sharesBefore` of the account. A full exit
    ///         (`keptShares == 0`) closes it, so a later deposit opens a fresh account.
    function exitPart(RefAccount storage account, PoolContext memory pool, uint256 keptShares, uint256 sharesBefore)
        internal
    {
        checkpoint(account, pool);
        keepFraction(account, keptShares, sharesBefore);
        if (keptShares == 0) account.entryTimestamp = 0;
    }

    /// @notice Crystallise the open segment at the current liquidity, at the current P̂.
    function checkpoint(RefAccount storage account, PoolContext memory pool) internal {
        RefAccount memory booked = account;
        Observation memory now_ = observe(pool, booked.tickLower, booked.tickUpper);
        _accrueOpenSegment(booked, now_);
        account.vaultFees = booked.vaultFees;
        account.vaultLvr = booked.vaultLvr;
        account.vaultLiquiditySeconds = booked.vaultLiquiditySeconds;
        account.benchmarkFees = booked.benchmarkFees;
        account.benchmarkLvr = booked.benchmarkLvr;
        _snapshot(account, now_);
    }

    /// @notice Keep fraction `kept / whole` of the (checkpointed) account. Partial exit.
    /// @dev Liquidity and vault fees round down; everything else up (see the library rounding note).
    function keepFraction(RefAccount storage account, uint256 kept, uint256 whole) internal {
        account.liquidity = uint128(FullMath.mulDiv(account.liquidity, kept, whole));
        account.vaultFees = account.vaultFees.mulDivDown(kept, whole);
        account.vaultLvr = account.vaultLvr.mulDivUp(kept, whole);
        account.vaultLiquiditySeconds = FullMath.mulDivRoundingUp(account.vaultLiquiditySeconds, kept, whole);
        account.benchmarkFees = account.benchmarkFees.mulDivUp(kept, whole);
        account.benchmarkLvr = account.benchmarkLvr.mulDivUp(kept, whole);
        account.hurdleCarry = account.hurdleCarry.mulDivUp(kept, whole);
        account.principalToken0 = FullMath.mulDivRoundingUp(account.principalToken0, kept, whole);
        account.principalToken1 = FullMath.mulDivRoundingUp(account.principalToken1, kept, whole);
        account.benchmarkLiquidity = uint128(FullMath.mulDivRoundingUp(account.benchmarkLiquidity, kept, whole));
    }

    // ---------------------------------------------------------------- views

    /// @notice P&L since entry if the LP exited now, at the meter's last touch. The open segment is
    ///         valued at the current P̂ (what a checkpoint now would book).
    function pnlSinceEntry(RefAccount storage account, PoolContext memory pool)
        internal
        view
        returns (PnlSinceEntry memory pnl)
    {
        RefAccount memory booked = account;
        if (booked.entryTimestamp == 0) return pnl;
        Observation memory now_ = observe(pool, booked.tickLower, booked.tickUpper);
        _accrueOpenSegment(booked, now_);
        pnl.vaultFees = booked.vaultFees;
        pnl.benchmarkFees = booked.benchmarkFees;

        NetHook.Meter memory meter = pool.hook.getMeter(pool.poolId);
        (, uint96 lvrRateX32) = pool.hook.closeState(pool.poolId);
        uint256 windowSeconds = meter.window; // W
        uint256 secondsIntoWindow = meter.lastTs - uint256(meter.windowId) * windowSeconds; // τ
        uint256 holdSeconds = meter.lastTs - uint256(booked.entryTimestamp);
        int24 meanTick = LvrMath.floorTick(meter.lastMeanQ8);
        bool vaultRangeActive = booked.liquidity > 0 && booked.tickLower <= meanTick && meanTick < booked.tickUpper;
        uint160 sqrtPriceHat = now_.sqrtPriceHat.raw();

        if (holdSeconds < pool.hook.minHold(windowSeconds)) {
            // Spec §2.6 short hold: expected LVR over the L·seconds inside (closed windows since entry,
            // plus the open span W/2 + τ if in range), capped at L·hold; benchmark over the whole hold.
            // Both round up (a higher LVR lowers the fee).
            uint256 liquiditySeconds = booked.vaultLiquiditySeconds;
            if (vaultRangeActive) {
                liquiditySeconds += uint256(booked.liquidity) * (secondsIntoWindow + windowSeconds / 2);
            }
            uint256 liquiditySecondsCap = uint256(booked.liquidity) * holdSeconds;
            if (liquiditySeconds > liquiditySecondsCap) liquiditySeconds = liquiditySecondsCap;
            uint256 expectedLvrPerSecondX128 = NetMath.expectedPerL(lvrRateX32, 1, sqrtPriceHat);
            uint256 expectedLvrPerLiquidityX128 = NetMath.expectedPerL(lvrRateX32, holdSeconds, sqrtPriceHat);
            pnl.vaultLvr =
                Token1.wrap(FullMath.mulDivRoundingUp(liquiditySeconds, expectedLvrPerSecondX128, FixedPoint128.Q128));
            pnl.benchmarkLvr = Token1.wrap(
                FullMath.mulDivRoundingUp(booked.benchmarkLiquidity, expectedLvrPerLiquidityX128, FixedPoint128.Q128)
            );
        } else {
            // Spec §2.4: realised LVR plus the exit stub per unit of liquidity; the vault pays it only while
            // its range is active. Rounded up.
            uint256 stubPerLiquidityX128 = NetMath.stubPerL(
                meter.lastTick, meter.lastMeanQ8, secondsIntoWindow, windowSeconds, lvrRateX32, sqrtPriceHat
            );
            Token1 vaultStub = vaultRangeActive
                ? Token1.wrap(FullMath.mulDivRoundingUp(booked.liquidity, stubPerLiquidityX128, FixedPoint128.Q128))
                : Token1.wrap(0);
            Token1 benchmarkStub = Token1.wrap(
                FullMath.mulDivRoundingUp(booked.benchmarkLiquidity, stubPerLiquidityX128, FixedPoint128.Q128)
            );
            pnl.vaultLvr = booked.vaultLvr + vaultStub;
            pnl.benchmarkLvr = booked.benchmarkLvr + benchmarkStub;
        }
    }

    /// @notice net_c = fees − LVR, net_f = benchmark fees − benchmark LVR (token1).
    function net(RefAccount storage account, PoolContext memory pool)
        internal
        view
        returns (int256 netVault, int256 netBenchmark)
    {
        PnlSinceEntry memory pnl = pnlSinceEntry(account, pool);
        netVault = pnl.vaultFees.signedSub(pnl.vaultLvr);
        netBenchmark = pnl.benchmarkFees.signedSub(pnl.benchmarkLvr);
    }

    /// @notice H = value of the LP's position at P̂ + fees earned − principal at P̂ (P&L vs HODL).
    function hodlPnl(RefAccount storage account, PoolContext memory pool) internal view returns (int256) {
        PnlSinceEntry memory pnl = pnlSinceEntry(account, pool);
        return _pnlVsHodl(account, pnl, _sqrtPriceHat(pool));
    }

    /// @notice Exit fee for withdrawing `liquidityRedeemed` of the LP's liquidity now: PERF·min(φ·E', φ·H),
    ///         token1, before the split over withdrawn tokens. Reports E' (after the carry), not the excess.
    function exitFee(RefAccount storage account, PoolContext memory pool, uint128 liquidityRedeemed)
        internal
        view
        returns (RefQuote memory quote)
    {
        PnlSinceEntry memory pnl = pnlSinceEntry(account, pool);
        SqrtPriceX96 sqrtPriceHat = _sqrtPriceHat(pool);

        int256 netBenchmark = pnl.benchmarkFees.signedSub(pnl.benchmarkLvr);
        int256 excessOverBenchmark =
            pnl.vaultFees.signedSub(pnl.vaultLvr) - (netBenchmark > 0 ? netBenchmark : int256(0));
        quote.excessOverHurdle = excessOverBenchmark - account.hurdleCarry.toInt256();
        quote.pnlVsHodl = _pnlVsHodl(account, pnl, sqrtPriceHat);

        // Spec §2.5: fee = (E' > 0 ∧ H > dust) ? ⌊⌊min(E', H)·φ⌋·PERF / 10⁴⌋ : 0, with φ = redeemed / before.
        uint256 dust = _hodlValueUp(account, sqrtPriceHat) / pool.hook.H_DUST_DIV();
        if (quote.excessOverHurdle <= 0 || quote.pnlVsHodl <= 0 || uint256(quote.pnlVsHodl) <= dust) return quote;
        uint256 binding = uint256(quote.excessOverHurdle) < uint256(quote.pnlVsHodl)
            ? uint256(quote.excessOverHurdle)
            : uint256(quote.pnlVsHodl);
        uint256 feeForRedeemed = FullMath.mulDiv(binding, liquidityRedeemed, account.liquidity);
        quote.fee = Token1.wrap(FullMath.mulDiv(feeForRedeemed, pool.perfBps, 10_000));
    }

    // ---------------------------------------------------------------- internals

    function _sqrtPriceHat(PoolContext memory pool) private view returns (SqrtPriceX96 sqrtPriceHat) {
        (uint160 hat,) = pool.hook.closeState(pool.poolId);
        return SqrtPriceX96.wrap(hat);
    }

    /// @dev HODL basis x0·P + y0 at P̂, token0 rounded up (a larger basis lowers H).
    function _hodlValueUp(RefAccount storage account, SqrtPriceX96 sqrtPriceHat) private view returns (uint256) {
        return sqrtPriceHat.valueToken0Up(account.principalToken0).raw() + account.principalToken1;
    }

    /// @dev H = (position value at P̂ + vault fees) − HODL basis.
    function _pnlVsHodl(RefAccount storage account, PnlSinceEntry memory pnl, SqrtPriceX96 sqrtPriceHat)
        private
        view
        returns (int256)
    {
        uint256 positionValue =
            NetMath.positionValue(account.liquidity, account.tickLower, account.tickUpper, sqrtPriceHat.raw());
        return int256(positionValue + pnl.vaultFees.raw()) - int256(_hodlValueUp(account, sqrtPriceHat));
    }

    /// @notice Merge a top-up into the account, before the new lot's liquidity, principal and ℓ_f are added.
    /// @dev Weighted-average entry: the merged snapshots are the liquidity-weighted mean
    ///      (L·snap_old + ΔL·now)/(L + ΔL). Crystallising the old lot's open segment at its own L first makes
    ///      snap_old = now, so that mean is exactly `now` (no blend rounding). The benchmark hurdle
    ///      max(net_f, 0) is nonlinear, so it is crystallised into the carry, unless the account is still
    ///      inside the minimum hold (the short-hold rule books the benchmark over the whole hold):
    ///          hurdleCarry += max(benchmarkFees − benchmarkLvr, 0);  benchmarkFees = benchmarkLvr = 0
    ///      Then E' = excess − hurdleCarry is additive across the merge.
    function _mergeTopUp(RefAccount storage account, PoolContext memory pool) private {
        checkpoint(account, pool);
        NetHook.Meter memory meter = pool.hook.getMeter(pool.poolId);
        uint256 holdSeconds = meter.lastTs - uint256(account.entryTimestamp);
        if (holdSeconds < pool.hook.minHold(meter.window)) return;
        if (account.benchmarkFees > account.benchmarkLvr) {
            account.hurdleCarry = account.hurdleCarry + (account.benchmarkFees - account.benchmarkLvr);
        }
        account.benchmarkFees = Token1.wrap(0);
        account.benchmarkLvr = Token1.wrap(0);
    }

    /// @dev Add the open segment (snapshots → now) at liquidity L_c and ℓ_f to `booked`'s accumulators.
    function _accrueOpenSegment(RefAccount memory booked, Observation memory now_) private pure {
        // Intended wrap: `now − snapshot` is the growth since the snapshot (modular indices; the seconds
        // counter is uint64). Adding to the accumulators cannot overflow (token1 amounts, L·seconds).
        unchecked {
            booked.vaultLiquiditySeconds += uint256(booked.liquidity)
            * (now_.secondsInside - booked.secondsInsideSnapshot);
        }
        Token1 fees0 = (now_.feeGrowthInside0 - booked.feeGrowthInside0Snapshot).mulDown(booked.liquidity);
        Token1 fees1 = (now_.feeGrowthInside1 - booked.feeGrowthInside1Snapshot).mulDown(booked.liquidity);
        Token1 fees0Value = now_.sqrtPriceHat.valueToken0Down(fees0.raw());
        booked.vaultFees = booked.vaultFees + fees0Value + fees1;
        booked.vaultLvr =
            booked.vaultLvr + (now_.lvrGrowthInside - booked.lvrGrowthInsideSnapshot).mulUp(booked.liquidity);
        booked.benchmarkFees =
            booked.benchmarkFees + (now_.feeIndex - booked.feeIndexSnapshot).mulUp(booked.benchmarkLiquidity);
        booked.benchmarkLvr =
            booked.benchmarkLvr + (now_.lvrIndex - booked.lvrIndexSnapshot).mulUp(booked.benchmarkLiquidity);
    }

    function _fullRangeLiquidityUp(uint256 value, uint160 sqrtPriceX96) private pure returns (uint128) {
        uint256 liquidityUp = FullMath.mulDivRoundingUp(value, 1 << 96, 2 * uint256(sqrtPriceX96));
        // forge-lint: disable-next-line(unsafe-typecast)
        return liquidityUp > type(uint128).max ? type(uint128).max : uint128(liquidityUp);
    }

    function _snapshot(RefAccount storage account, Observation memory now_) private {
        account.feeGrowthInside0Snapshot = now_.feeGrowthInside0;
        account.feeGrowthInside1Snapshot = now_.feeGrowthInside1;
        account.lvrGrowthInsideSnapshot = now_.lvrGrowthInside;
        account.secondsInsideSnapshot = now_.secondsInside;
        account.feeIndexSnapshot = now_.feeIndex;
        account.lvrIndexSnapshot = now_.lvrIndex;
    }
}
