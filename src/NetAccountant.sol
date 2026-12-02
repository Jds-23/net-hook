// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {NetHook} from "./NetHook.sol";
import {LvrMath} from "./libraries/LvrMath.sol";
import {NetMath} from "./libraries/NetMath.sol";
import {Idx, VaultIdx} from "./libraries/VaultIdx.sol";
import {CloneArgs} from "./libraries/CloneArgs.sol";

/// @dev The NetVault state the accountant reads (all public getters of NetVault).
interface INetVaultState {
    function idx() external view returns (uint256 fee, uint256 lvr, uint256 lsec, uint256 cost);
    function liquidity() external view returns (uint128);
    function tickLower() external view returns (int24);
    function tickUpper() external view returns (int24);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function positionKey() external view returns (bytes32);
    function lvrInsideSnapX128() external view returns (uint256);
    function secondsInsideSnap() external view returns (uint64);
    function totalValue() external view returns (uint256);
}

/// @title NetAccountant
/// @notice Per-LP fee accounting of one NetVault (spec §2.5: "per LP account, never per position"): each
///         LP's benchmark, HODL cap and high-water mark, the exit fee and the preview views. Split out of
///         NetVault (#32) for EIP-170; the rules, rounding and order of operations are the vault's.
/// @dev One implementation per (pool manager, hook); each vault runs a Solady clone of it with immutable
///      args `abi.encodePacked(vault, id, perfBps)`, created by the vault (CREATE from the vault, nonce 1). Only the vault mutates
///      accounts, at the same point of its flow where the vault booked them before the split (after its
///      `_sync`, before shares or liquidity change on exit, after the mint on deposit). Vault state is read
///      through the vault's getters at call time; what the vault would see differently mid-flow (shares
///      before the mint, the vault value at P̂ and at the live price) is passed in.
contract NetAccountant {
    using StateLibrary for IPoolManager;

    error NotVault();

    uint256 internal constant Q64 = 1 << 64;
    uint256 internal constant H_DUST_DIV = 1_000_000; // as the hook: H_DUST = deposited value / 1e6

    IPoolManager public immutable poolManager;
    NetHook public immutable hook;

    // Clone args layout: vault (20) | id (32) | perfBps (2).
    uint256 internal constant ARG_VAULT = 0;
    uint256 internal constant ARG_ID = 20;
    uint256 internal constant ARG_PERF = 52;

    /// @dev Per-LP account (spec §2.2 Account), crystallised at every change of the LP's shares.
    struct Lp {
        uint32 entryTs; // first deposit; 0 = no account
        uint128 lF; // benchmark full-range liquidity ℓ_f
        uint256 snapFee; // idx at the last checkpoint
        uint256 snapLvr;
        uint256 snapLsec;
        uint256 snapCost;
        uint256 phiFeeSnapX128; // Φ_G + Λ_G at the last checkpoint
        uint256 lvrGlobalSnapX128; // Λ_G at the last checkpoint
        uint256 vaultFeesAcc;
        uint256 vaultLvrAcc;
        uint256 vaultLsecAcc; // L·seconds, not X64
        uint256 rebalanceCostAcc;
        uint256 benchmarkFeesAcc;
        uint256 benchmarkLvrAcc;
        uint256 hwmCarry; // benchmark hurdle crystallised at top-ups, subtracted from excess (`_merge`)
        uint256 x0Dep;
        uint256 y0Dep;
    }

    mapping(address => Lp) internal lps;

    /// @dev Implementation only; vaults use clones of it (see the contract notice).
    constructor(IPoolManager _poolManager, NetHook _hook) {
        poolManager = _poolManager;
        hook = _hook;
    }

    function vault() public view returns (INetVaultState) {
        return INetVaultState(CloneArgs.addr(ARG_VAULT));
    }

    function id() public view returns (PoolId) {
        return PoolId.wrap(CloneArgs.word(ARG_ID));
    }

    function perfBps() public view returns (uint16) {
        return CloneArgs.u16(ARG_PERF);
    }

    modifier onlyVault() {
        if (msg.sender != address(vault())) revert NotVault();
        _;
    }

    // ================================================================== vault hooks

    /// @notice Vault only, after it minted the deposit's shares: open the LP's account, or merge a top-up into
    ///         it (`_merge`, at the old shares `shOld`); then add principal (x0, y0) and grow ℓ_f by
    ///         V/(2√P̂) with √P̂ = `s`. No fee is charged at deposit. Returns the LP's new ℓ_f.
    function onDeposit(address lp, uint256 x0, uint256 y0, uint160 s, uint256 shOld)
        external
        onlyVault
        returns (uint128 lF)
    {
        Lp memory p = lps[lp];
        if (p.entryTs == 0) {
            p.entryTs = uint32(block.timestamp);
            _checkpoint(p, _idx(), _bench(), 0); // snapshots only
        } else {
            _merge(p, shOld);
        }
        p.x0Dep += x0;
        p.y0Dep += y0;
        uint128 dl = NetMath.fullRangeLiquidity(NetMath.value0(x0, s, true) + y0, s);
        p.lF += dl;
        lps[lp] = p;
        return p.lF;
    }

    /// @notice Vault only, after its sync and before it redeems or burns: checkpoint the LP at its
    ///         `sharesBefore` shares, book the exit fee at P̂ (√P̂ = `sqrtPriceHat`, `valueAtHat` the whole
    ///         vault there, fees just collected included) for redeeming `shares` of them (spec §2.5), then
    ///         scale the account to the remaining shares or close it. Returns the fee (token1 value) with its
    ///         excess and H.
    function onWithdraw(address lp, uint256 shares, uint256 sharesBefore, uint160 sqrtPriceHat, uint256 valueAtHat)
        external
        onlyVault
        returns (uint256 fee, int256 excess, int256 hodlPnl)
    {
        (Lp memory p, Ctx memory c, PnlSinceEntry memory t) = _checkpointForExit(lp, sharesBefore);
        (fee, excess, hodlPnl) = _exitFeeAt(shares, sharesBefore, sqrtPriceHat, valueAtHat, p, c, t);
        _closeOrShrinkAccount(lp, p, shares, sharesBefore);
    }

    /// @notice As `onWithdraw`, for an exit that skipped the drift guard: charges the larger of the fees at P̂
    ///         and at the live price (√p = `sqrtPriceLive`, `valueAtLive` the vault there), so bypassing the
    ///         guard never lowers the fee. Returns the charged fee with its own excess and H.
    function onEmergencyWithdraw(
        address lp,
        uint256 shares,
        uint256 sharesBefore,
        uint160 sqrtPriceHat,
        uint256 valueAtHat,
        uint160 sqrtPriceLive,
        uint256 valueAtLive
    ) external onlyVault returns (uint256 fee, int256 excess, int256 hodlPnl) {
        (Lp memory p, Ctx memory c, PnlSinceEntry memory t) = _checkpointForExit(lp, sharesBefore);
        (fee, excess, hodlPnl) = _exitFeeAt(shares, sharesBefore, sqrtPriceHat, valueAtHat, p, c, t);
        {
            (uint256 feeLive, int256 excessLive, int256 hodlPnlLive) =
                _exitFeeAt(shares, sharesBefore, sqrtPriceLive, valueAtLive, p, c, t);
            if (feeLive > fee) (fee, excess, hodlPnl) = (feeLive, excessLive, hodlPnlLive);
        }
        _closeOrShrinkAccount(lp, p, shares, sharesBefore);
    }

    /// @dev Load the LP's account and checkpoint it at `sharesBefore`; its totals are price-independent
    ///      (meter state and P̂ from the hook), so one read serves every fee price of the exit.
    function _checkpointForExit(address lp, uint256 sharesBefore)
        internal
        view
        returns (Lp memory p, Ctx memory c, PnlSinceEntry memory t)
    {
        p = lps[lp];
        _checkpoint(p, _idx(), _bench(), sharesBefore);
        c = _ctx();
        t = _pnlSinceEntry(p, c, sharesBefore);
    }

    function _closeOrShrinkAccount(address lp, Lp memory p, uint256 shares, uint256 sharesBefore) internal {
        if (shares == sharesBefore) {
            delete lps[lp];
        } else {
            _scale(p, sharesBefore - shares, sharesBefore);
            lps[lp] = p;
        }
    }

    // ================================================================== vault state

    /// @dev Vault state that does not change during one accountant call.
    struct Ctx {
        uint256 supply;
        uint128 l;
        int24 lo;
        int24 hi;
    }

    function _ctx() internal view returns (Ctx memory c) {
        c.supply = vault().totalSupply();
        c.l = vault().liquidity();
        c.lo = vault().tickLower();
        c.hi = vault().tickUpper();
    }

    function _idx() internal view returns (Idx memory x) {
        (x.fee, x.lvr, x.lsec, x.cost) = vault().idx();
    }

    function _sHat() internal view returns (uint160 s) {
        (s,) = hook.closeState(id());
    }

    /// @dev The vault's indices as a sync now would leave them (fees from v4's feeGrowthInside).
    function _idxNow(Ctx memory c) internal view returns (Idx memory x, uint256 fv) {
        x = _idx();
        if (c.l == 0) return (x, 0);
        (, uint256 f0Last, uint256 f1Last) = poolManager.getPositionInfo(id(), vault().positionKey());
        (uint256 f0, uint256 f1) = poolManager.getFeeGrowthInside(id(), c.lo, c.hi);
        unchecked {
            fv = NetMath.value0(FullMath.mulDiv(f0 - f0Last, c.l, FixedPoint128.Q128), _sHat(), false)
                + FullMath.mulDiv(f1 - f1Last, c.l, FixedPoint128.Q128);
        }
        (uint256 lvrIn, uint64 secIn) = hook.lvrGrowthInside(id(), c.lo, c.hi);
        unchecked {
            lvrIn -= vault().lvrInsideSnapX128();
            secIn -= vault().secondsInsideSnap();
        }
        VaultIdx.accrue(x, fv, lvrIn, secIn, c.l, c.supply);
    }

    // ================================================================== LP accounts (spec §2.5)

    /// @dev Benchmark index values now: Φ_G + Λ_G (fee part) and Λ_G.
    struct Bench {
        uint256 phiFee;
        uint256 lvrGlobal;
    }

    function _bench() internal view returns (Bench memory b) {
        (b.lvrGlobal,) = hook.growth(id());
        unchecked {
            b.phiFee = hook.phiGNow(id()) + b.lvrGlobal;
        }
    }

    /// @dev Crystallise the LP's accruals at `sh` shares and move its snapshots to (x, b).
    function _checkpoint(Lp memory p, Idx memory x, Bench memory b, uint256 sh) internal pure {
        unchecked {
            p.vaultFeesAcc += FullMath.mulDiv(sh, x.fee - p.snapFee, FixedPoint128.Q128);
            p.vaultLvrAcc += FullMath.mulDivRoundingUp(sh, x.lvr - p.snapLvr, FixedPoint128.Q128);
            p.vaultLsecAcc += FullMath.mulDivRoundingUp(sh, x.lsec - p.snapLsec, Q64);
            p.rebalanceCostAcc += FullMath.mulDivRoundingUp(sh, x.cost - p.snapCost, FixedPoint128.Q128);
            p.benchmarkFeesAcc += FullMath.mulDivRoundingUp(p.lF, b.phiFee - p.phiFeeSnapX128, FixedPoint128.Q128);
            p.benchmarkLvrAcc += FullMath.mulDivRoundingUp(p.lF, b.lvrGlobal - p.lvrGlobalSnapX128, FixedPoint128.Q128);
        }
        p.snapFee = x.fee;
        p.snapLvr = x.lvr;
        p.snapLsec = x.lsec;
        p.snapCost = x.cost;
        p.phiFeeSnapX128 = b.phiFee;
        p.lvrGlobalSnapX128 = b.lvrGlobal;
    }

    /// @dev Exit-time meter state.
    struct Exit {
        uint256 W;
        uint256 tau; // seconds since the current window started
        uint256 hold; // seconds since entry
        bool inRange; // vault holds liquidity and lo ≤ mean tick < hi
        int24 lastTick;
        int40 lastMeanQ8;
        uint96 rate;
        uint160 s;
    }

    function _exitState(Lp memory p, Ctx memory c) internal view returns (Exit memory e) {
        NetHook.Meter memory m = hook.getMeter(id());
        (e.s, e.rate) = hook.closeState(id());
        e.W = m.window;
        e.tau = m.lastTs - uint256(m.windowId) * e.W;
        e.hold = m.lastTs - uint256(p.entryTs);
        e.lastTick = m.lastTick;
        e.lastMeanQ8 = m.lastMeanQ8;
        int24 cur = LvrMath.floorTick(m.lastMeanQ8);
        e.inRange = c.l > 0 && c.lo <= cur && cur < c.hi;
    }

    /// @dev Spec net_c = vaultFees − vaultLvr − rebalanceCost; net_f = benchmarkFees − benchmarkLvr.
    struct PnlSinceEntry {
        uint256 vaultFees;
        uint256 vaultLvr; // realised + stub, or expected (short hold)
        uint256 rebalanceCost;
        uint256 benchmarkFees;
        uint256 benchmarkLvr;
    }

    /// @notice P&L since entry (token1) as booked if the LP (already checkpointed) exited `sh` of its
    ///         shares now, at the meter's last touch. Same rules as the phase-2 hook's per-position
    ///         totals (spec §2.4–2.6), per LP:
    ///         the LP's part of the range is lEff = L·sh/supply.
    function _pnlSinceEntry(Lp memory p, Ctx memory c, uint256 sh) internal view returns (PnlSinceEntry memory t) {
        Exit memory e = _exitState(p, c);
        uint256 lEff = c.supply == 0 ? 0 : FullMath.mulDiv(c.l, sh, c.supply);
        t.vaultFees = p.vaultFeesAcc;
        t.rebalanceCost = p.rebalanceCostAcc;
        t.benchmarkFees = p.benchmarkFeesAcc;
        if (e.hold < hook.minHold(e.W)) {
            uint256 ls = p.vaultLsecAcc;
            if (e.inRange) ls += lEff * (e.tau + e.W / 2);
            if (ls > lEff * e.hold) ls = lEff * e.hold;
            t.vaultLvr = FullMath.mulDivRoundingUp(ls, NetMath.expectedPerL(e.rate, 1, e.s), FixedPoint128.Q128);
            t.benchmarkLvr =
                FullMath.mulDivRoundingUp(p.lF, NetMath.expectedPerL(e.rate, e.hold, e.s), FixedPoint128.Q128);
        } else {
            uint256 stub = NetMath.stubPerL(e.lastTick, e.lastMeanQ8, e.tau, e.W, e.rate, e.s);
            t.vaultLvr = p.vaultLvrAcc + (e.inRange ? FullMath.mulDivRoundingUp(lEff, stub, FixedPoint128.Q128) : 0);
            t.benchmarkLvr = p.benchmarkLvrAcc + FullMath.mulDivRoundingUp(p.lF, stub, FixedPoint128.Q128);
        }
    }

    function getLp(address lp) external view returns (Lp memory) {
        return lps[lp];
    }

    /// @notice Curator-side and benchmark totals for `lp` if it exited now (see `_pnlSinceEntry`).
    function pendingPnlSinceEntry(address lp) public view returns (PnlSinceEntry memory t) {
        Lp memory p = lps[lp];
        if (p.entryTs == 0) return t;
        uint256 sh = vault().balanceOf(lp);
        Ctx memory c = _ctx();
        (Idx memory x,) = _idxNow(c);
        _checkpoint(p, x, _bench(), sh);
        t = _pnlSinceEntry(p, c, sh);
    }

    /// @notice Spec net_c (vault side) and net_f (benchmark), token1.
    function pendingNet(address lp) external view returns (int256 netVault, int256 netBenchmark) {
        PnlSinceEntry memory t = pendingPnlSinceEntry(lp);
        netVault = int256(t.vaultFees) - int256(t.vaultLvr) - int256(t.rebalanceCost);
        netBenchmark = int256(t.benchmarkFees) - int256(t.benchmarkLvr);
    }

    /// @dev Top-up merge (#22, spec §2.5 "Top-up"), on the account at its old shares `shOld`, before the new
    ///      lot's principal and ℓ_f are added. Keeps E' = excess − hwmCarry additive across the merge:
    ///          E'(exit) = E'(merge) + excess of the merged account after the merge
    ///      so a top-up neither forgives nor deepens an existing deficit (a loss must be earned back by the
    ///      merged account before any fee) and the new lot's P&L never nets against the old lot's hurdle.
    ///      - Curator side (fees, LVR, L·s, cost) is linear in shares: crystallising at the old shares and
    ///        moving the snapshots to the current indices IS the share-weighted average of the entry
    ///        snapshots, snap = Σ sᵢ·snapᵢ / Σ sᵢ, without the blend's rounding. Kept cumulative.
    ///      - Benchmark side enters E' through the hurdle max(net_f, 0), which is not linear. Crystallise it:
    ///            hwmCarry += max(benchmarkFeesAcc − benchmarkLvrAcc, 0);   benchmarkFeesAcc = benchmarkLvrAcc = 0
    ///        Exact (no new rounding): benchmarkFeesAcc and benchmarkLvrAcc are both rounded up when booked.
    ///      - Inside the minimum hold the short-hold rule books the benchmark's expected LVR over the whole
    ///        hold, so the benchmark stays one segment there (plain cumulative add).
    ///      - entryTs (first deposit), principal and ℓ_f add up as before; the carry is absolute: the new lot
    ///        brings none and the old carry is not diluted by the new shares.
    function _merge(Lp memory p, uint256 shOld) internal view {
        _checkpoint(p, _idx(), _bench(), shOld);
        NetHook.Meter memory m = hook.getMeter(id());
        if (m.lastTs - uint256(p.entryTs) < hook.minHold(m.window)) return;
        if (p.benchmarkFeesAcc > p.benchmarkLvrAcc) p.hwmCarry += p.benchmarkFeesAcc - p.benchmarkLvrAcc;
        p.benchmarkFeesAcc = 0;
        p.benchmarkLvrAcc = 0;
    }

    // ================================================================== exit fee (spec §2.5)

    /// @dev PERF · min(φ·E', φ·H) for redeeming `shares` of the LP's `sharesBefore` (already checkpointed,
    ///      totals `t`), with `vaultValue` the whole vault at √P = `sqrtPrice` including fees just collected.
    ///      Token1, rounded down.
    function _exitFeeAt(
        uint256 shares,
        uint256 sharesBefore,
        uint160 sqrtPrice,
        uint256 vaultValue,
        Lp memory p,
        Ctx memory c,
        PnlSinceEntry memory t
    ) internal view returns (uint256 fee, int256 excess, int256 hodlPnl) {
        {
            int256 netBenchmark = int256(t.benchmarkFees) - int256(t.benchmarkLvr);
            excess = int256(t.vaultFees) - int256(t.vaultLvr) - int256(t.rebalanceCost)
                - (netBenchmark > 0 ? netBenchmark : int256(0)); // hurdle
        }
        uint256 dep = NetMath.value0(p.x0Dep, sqrtPrice, true) + p.y0Dep;
        hodlPnl = int256(FullMath.mulDiv(vaultValue, sharesBefore, c.supply)) - int256(dep); // P&L vs HODL, per LP
        fee = NetMath.perfFee(
            excess, hodlPnl, p.hwmCarry, perfBps(), uint128(shares), uint128(sharesBefore), dep / H_DUST_DIV
        );
    }

    /// @notice (fee, excess, H) that redeeming `shares` of `lp` would book now (token1 at P̂), before the
    ///         split over the withdrawn tokens. Uses the meter's last touch, as the exit does.
    function previewExitFee(address lp, uint256 shares) external view returns (uint256 fee, int256 excess, int256 h) {
        Lp memory p = lps[lp];
        uint256 sh = vault().balanceOf(lp);
        if (p.entryTs == 0 || shares == 0 || shares > sh) return (0, 0, 0);
        Ctx memory c = _ctx();
        (Idx memory x, uint256 fv) = _idxNow(c);
        _checkpoint(p, x, _bench(), sh);
        PnlSinceEntry memory t = _pnlSinceEntry(p, c, sh);
        return _exitFeeAt(shares, sh, _sHat(), vault().totalValue() + fv, p, c, t);
    }

    /// @dev Partial exit (#22, spec §2.5 "HWM carry across partial withdrawals"): keep fraction `keep`/`all`
    ///      of every crystallised amount. The account is never reset, so the remaining shares keep their
    ///      high-water-mark state: their part of the deficit (negative E') stays in the scaled accruals and
    ///          hwmCarry' = ⌈hwmCarry · keep / all⌉
    ///      and a later exit of the rest pays (within rounding) keep/all of what one exit of the whole
    ///      account would. Rounding favours the LP: curator fees down; LVR, cost, benchmark, principal and
    ///      the carry up.
    function _scale(Lp memory p, uint256 keep, uint256 all) internal pure {
        p.vaultFeesAcc = FullMath.mulDiv(p.vaultFeesAcc, keep, all);
        p.vaultLvrAcc = FullMath.mulDivRoundingUp(p.vaultLvrAcc, keep, all);
        p.vaultLsecAcc = FullMath.mulDivRoundingUp(p.vaultLsecAcc, keep, all);
        p.rebalanceCostAcc = FullMath.mulDivRoundingUp(p.rebalanceCostAcc, keep, all);
        p.benchmarkFeesAcc = FullMath.mulDivRoundingUp(p.benchmarkFeesAcc, keep, all);
        p.benchmarkLvrAcc = FullMath.mulDivRoundingUp(p.benchmarkLvrAcc, keep, all);
        p.hwmCarry = FullMath.mulDivRoundingUp(p.hwmCarry, keep, all);
        p.x0Dep = FullMath.mulDivRoundingUp(p.x0Dep, keep, all);
        p.y0Dep = FullMath.mulDivRoundingUp(p.y0Dep, keep, all);
        p.lF = uint128(FullMath.mulDivRoundingUp(p.lF, keep, all));
    }
}
