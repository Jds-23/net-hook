// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {NetHook} from "./NetHook.sol";
import {LvrMath} from "./libraries/LvrMath.sol";
import {VaultIdx, VaultIndices} from "./libraries/VaultIdx.sol";
import {Token1, GrowthX128, SqrtPriceX96, Shares, ProRata} from "./types/Units.sol";
import {INetAccountant} from "./interfaces/INetAccountant.sol";
import {INetVault} from "./interfaces/INetVault.sol";
import {VaultMath} from "./vault/VaultMath.sol";
import {AccountState, Accruals, BenchmarkIndices, LpAccount} from "./accounting/LpAccount.sol";
import {ExitFee, ExitQuote, MeterSnapshot, PnlSinceEntry, Redemption, Valuation} from "./accounting/ExitFee.sol";

/// @title NetAccountant
/// @notice Per-LP accounts of one NetVault (spec §2.5: "per LP account, never per position"): storage, the
///         vault hooks and the views. The rules live in `LpAccount` (account steps) and `ExitFee` (the fee);
///         this contract only reads the vault and the hook and calls those steps in order. Split out of
///         NetVault (#32) for EIP-170. Design: docs/accountant-design.md.
/// @dev Deployed by the NetVault constructor (CREATE from the vault, nonce 1). Vault state is read through
///      the vault's getters at call time; what the vault sees differently mid-flow (shares before the mint
///      or burn, the vault value at P̂ and at the live price) is passed in.
contract NetAccountant is INetAccountant {
    using StateLibrary for IPoolManager;
    using LpAccount for AccountState;

    INetVault public immutable vault;
    IPoolManager public immutable poolManager;
    NetHook public immutable hook;
    PoolId public immutable poolId;
    uint16 public immutable perfBps;

    mapping(address lp => AccountState) internal accounts;

    /// @dev The vault's range and supply, constant during one accountant call.
    struct VaultRange {
        uint128 liquidity; // L of the vault's position
        int24 tickLower;
        int24 tickUpper;
        Shares totalSupply;
    }

    constructor(IPoolManager poolManager_, NetHook hook_, PoolId poolId_, uint16 perfBps_) {
        vault = INetVault(msg.sender);
        poolManager = poolManager_;
        hook = hook_;
        poolId = poolId_;
        perfBps = perfBps_;
    }

    modifier onlyVault() {
        if (msg.sender != address(vault)) revert NotVault();
        _;
    }

    // ================================================================== vault hooks

    /// @inheritdoc INetAccountant
    /// @dev 1. read the booked vault indices and the benchmark indices now;
    ///      2. no account: `open`; else `mergeTopUp` at `sharesBefore`, crystallising the hurdle past MIN_HOLD;
    ///      3. `addPrincipal` (ℓ_f += value at P̂ / (2√P̂)).
    function onDeposit(address lp, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat, Shares sharesBefore)
        external
        onlyVault
        returns (uint128 benchmarkLiquidity)
    {
        AccountState storage account = accounts[lp];
        VaultIndices memory vaultNow = _bookedVaultIndices();
        BenchmarkIndices memory benchmarkNow = _benchmarkIndices();
        if (!account.isOpen()) {
            account.open(vaultNow, benchmarkNow);
        } else {
            bool pastMinHold = !_isShortHold(account.entryTimestamp);
            account.mergeTopUp(vaultNow, benchmarkNow, sharesBefore, pastMinHold);
        }
        return account.addPrincipal(amount0, amount1, sqrtPriceHat);
    }

    /// @inheritdoc INetAccountant
    /// @dev 1. accruals at `sharesBefore` (view) → P&L since entry;  2. quote at P̂;
    ///      3. close the account, or keep the remaining fraction (one write per slot).
    function onWithdraw(address lp, Shares redeemed, Shares sharesBefore, Valuation calldata atHat)
        external
        onlyVault
        returns (ExitQuote memory charged)
    {
        AccountState storage account = accounts[lp];
        ExitBooking memory booking = _exitBooking(account, redeemed, sharesBefore);
        charged = _quote(account, booking, atHat);
        _closeOrKeepRest(account, booking);
    }

    /// @inheritdoc INetAccountant
    /// @dev As `onWithdraw`, step 2 quotes at P̂ and at the live price from the same P&L and keeps the
    ///      higher fee (P̂ on a tie).
    function onEmergencyWithdraw(
        address lp,
        Shares redeemed,
        Shares sharesBefore,
        Valuation calldata atHat,
        Valuation calldata atLive
    ) external onlyVault returns (ExitQuote memory charged) {
        AccountState storage account = accounts[lp];
        ExitBooking memory booking = _exitBooking(account, redeemed, sharesBefore);
        charged = ExitFee.higherFee(_quote(account, booking, atHat), _quote(account, booking, atLive));
        _closeOrKeepRest(account, booking);
    }

    /// @dev Everything an exit books, computed once before anything is written.
    struct ExitBooking {
        VaultIndices vaultNow;
        BenchmarkIndices benchmarkNow;
        Accruals accrued; // totals at sharesBefore, open segment included
        PnlSinceEntry pnl;
        Redemption redemption;
    }

    function _exitBooking(AccountState storage account, Shares redeemed, Shares sharesBefore)
        internal
        view
        returns (ExitBooking memory booking)
    {
        VaultRange memory range = _vaultRange();
        booking.vaultNow = _bookedVaultIndices();
        booking.benchmarkNow = _benchmarkIndices();
        booking.accrued = account.accruedSince(booking.vaultNow, booking.benchmarkNow, sharesBefore);
        booking.pnl = ExitFee.pnlSinceEntry(
            booking.accrued,
            account.benchmark.liquidity,
            _lpLiquidity(range, sharesBefore),
            _meterSnapshot(account.entryTimestamp, range)
        );
        booking.redemption = Redemption(redeemed, sharesBefore, range.totalSupply);
    }

    function _quote(AccountState storage account, ExitBooking memory booking, Valuation memory at)
        internal
        view
        returns (ExitQuote memory)
    {
        return ExitFee.quote(booking.pnl, account.hurdleCarry, account.principal, at, booking.redemption, perfBps);
    }

    function _closeOrKeepRest(AccountState storage account, ExitBooking memory booking) internal {
        Redemption memory redemption = booking.redemption;
        if (redemption.redeemed == redemption.lpSharesBefore) {
            account.close();
        } else {
            account.keepFraction(
                booking.accrued,
                booking.vaultNow,
                booking.benchmarkNow,
                redemption.lpSharesBefore - redemption.redeemed,
                redemption.lpSharesBefore
            );
        }
    }

    // ================================================================== views

    /// @inheritdoc INetAccountant
    function getAccount(address lp) external view returns (AccountState memory) {
        return accounts[lp];
    }

    /// @inheritdoc INetAccountant
    function pendingPnlSinceEntry(address lp) public view returns (PnlSinceEntry memory pnl) {
        AccountState storage account = accounts[lp];
        if (!account.isOpen()) return pnl;
        (pnl,) = _pendingExit(account, Shares.wrap(vault.balanceOf(lp)));
    }

    /// @inheritdoc INetAccountant
    function pendingNet(address lp) external view returns (int256 netVault, int256 netBenchmark) {
        PnlSinceEntry memory pnl = pendingPnlSinceEntry(lp);
        return (ExitFee.netVault(pnl), ExitFee.netBenchmark(pnl));
    }

    /// @inheritdoc INetAccountant
    function previewExitFee(address lp, Shares redeemed) external view returns (ExitQuote memory exitQuote) {
        AccountState storage account = accounts[lp];
        Shares lpShares = Shares.wrap(vault.balanceOf(lp));
        if (!account.isOpen() || redeemed.isZero() || redeemed > lpShares) return exitQuote;
        (PnlSinceEntry memory pnl, Token1 uncollectedFees) = _pendingExit(account, lpShares);
        Valuation memory atHat = Valuation(_sqrtPriceHat(), vault.totalValueAtHat() + uncollectedFees);
        Redemption memory redemption = Redemption(redeemed, lpShares, Shares.wrap(vault.totalSupply()));
        return ExitFee.quote(pnl, account.hurdleCarry, account.principal, atHat, redemption, perfBps);
    }

    /// @dev P&L since entry at `lpShares` with the indices a vault sync now would book, and the value of
    ///      the fees that sync would collect.
    function _pendingExit(AccountState storage account, Shares lpShares)
        internal
        view
        returns (PnlSinceEntry memory pnl, Token1 uncollectedFees)
    {
        VaultRange memory range = _vaultRange();
        VaultIndices memory vaultNow;
        (vaultNow, uncollectedFees) = _vaultIndicesIfSyncedNow(range);
        Accruals memory accrued = account.accruedSince(vaultNow, _benchmarkIndices(), lpShares);
        pnl = ExitFee.pnlSinceEntry(
            accrued,
            account.benchmark.liquidity,
            _lpLiquidity(range, lpShares),
            _meterSnapshot(account.entryTimestamp, range)
        );
    }

    // ================================================================== reads: vault

    function _vaultRange() internal view returns (VaultRange memory range) {
        range.liquidity = vault.liquidity();
        range.tickLower = vault.tickLower();
        range.tickUpper = vault.tickUpper();
        range.totalSupply = Shares.wrap(vault.totalSupply());
    }

    /// @dev The LP's part of the vault's liquidity: ⌊L · lpShares / totalSupply⌋ (0 with no supply).
    ///      Rounded down: curator-favouring by < 1 L (less vault LVR, so a slightly higher fee), kept from main.
    ///      One of two deliberate exceptions to the LP-favouring rounding rule (the other: ExitFee's open span).
    function _lpLiquidity(VaultRange memory range, Shares lpShares) internal pure returns (uint256) {
        if (range.totalSupply.isZero()) return 0;
        return ProRata.down(range.liquidity, lpShares, range.totalSupply);
    }

    /// @dev The vault's per-share indices as booked at its last sync.
    function _bookedVaultIndices() internal view returns (VaultIndices memory booked) {
        (booked.feesPerShare, booked.lvrPerShare, booked.liquiditySecondsPerShareX64, booked.rebalanceCostPerShare) =
            vault.indices();
    }

    /// @dev The vault's indices as a sync now would leave them, and the token1 value (at P̂) of the fees
    ///      that sync would collect (v4 feeGrowthInside since the position's last poke).
    function _vaultIndicesIfSyncedNow(VaultRange memory range)
        internal
        view
        returns (VaultIndices memory indices, Token1 uncollectedFees)
    {
        if (range.liquidity == 0) return (_bookedVaultIndices(), Token1.wrap(0));
        uncollectedFees = _uncollectedFees(range);
        indices = _accrueSinceSync(range, uncollectedFees);
    }

    function _accrueSinceSync(VaultRange memory range, Token1 collectedFees)
        internal
        view
        returns (VaultIndices memory indices)
    {
        indices = _bookedVaultIndices();
        (uint256 lvrInsideX128, uint64 secondsInsideNow) =
            hook.lvrGrowthInside(poolId, range.tickLower, range.tickUpper);
        GrowthX128 lvrInsideGrowth = GrowthX128.wrap(lvrInsideX128) - vault.lvrInsideSnapshot();
        uint64 secondsInsideGrowth = VaultMath.secondsInsideGrowth(secondsInsideNow, vault.secondsInsideSnapshot());
        VaultIdx.accrue(
            indices, collectedFees, lvrInsideGrowth, secondsInsideGrowth, range.liquidity, range.totalSupply
        );
    }

    /// @dev ⌊L·ΔfeeGrowthInside0/2^128⌋ valued at P̂ (down) + ⌊L·ΔfeeGrowthInside1/2^128⌋, as `NetVault._sync`.
    function _uncollectedFees(VaultRange memory range) internal view returns (Token1) {
        (, uint256 feeGrowthInside0Last, uint256 feeGrowthInside1Last) =
            poolManager.getPositionInfo(poolId, vault.positionKey());
        (uint256 feeGrowthInside0, uint256 feeGrowthInside1) =
            poolManager.getFeeGrowthInside(poolId, range.tickLower, range.tickUpper);
        uint256 feeGrowthInside0Delta;
        uint256 feeGrowthInside1Delta;
        // Intended wrap: v4 fee growth wraps mod 2^256; the difference is the growth since the last poke.
        unchecked {
            feeGrowthInside0Delta = feeGrowthInside0 - feeGrowthInside0Last;
            feeGrowthInside1Delta = feeGrowthInside1 - feeGrowthInside1Last;
        }
        uint256 fees0 = FullMath.mulDiv(feeGrowthInside0Delta, range.liquidity, FixedPoint128.Q128);
        uint256 fees1 = FullMath.mulDiv(feeGrowthInside1Delta, range.liquidity, FixedPoint128.Q128);
        return _sqrtPriceHat().valueToken0Down(fees0) + Token1.wrap(fees1);
    }

    // ================================================================== reads: hook

    function _sqrtPriceHat() internal view returns (SqrtPriceX96) {
        (uint160 lastMeanSqrtPriceX96,) = hook.closeState(poolId);
        return SqrtPriceX96.wrap(lastMeanSqrtPriceX96);
    }

    /// @dev Benchmark indices now: Φ_G + Λ_G (fee part, `phiGNow` includes the not-yet-accrued part) and Λ_G.
    function _benchmarkIndices() internal view returns (BenchmarkIndices memory) {
        (uint256 lvrGlobalX128,) = hook.growth(poolId);
        GrowthX128 lvrIndex = GrowthX128.wrap(lvrGlobalX128);
        return BenchmarkIndices({feeIndex: GrowthX128.wrap(hook.phiGNow(poolId)) + lvrIndex, lvrIndex: lvrIndex});
    }

    /// @dev Whether an account entered at `entryTimestamp` is still inside MIN_HOLD at the hook's meter time:
    ///      `ExitFee.isShortHold` (spec §2.6), the same rule the exit applies through `MeterSnapshot`.
    function _isShortHold(uint32 entryTimestamp) internal view returns (bool) {
        NetHook.Meter memory meter = hook.getMeter(poolId);
        return ExitFee.isShortHold(meter.lastTs - uint256(entryTimestamp), hook.minHold(meter.window));
    }

    function _meterSnapshot(uint32 entryTimestamp, VaultRange memory range)
        internal
        view
        returns (MeterSnapshot memory snapshot)
    {
        NetHook.Meter memory meter = hook.getMeter(poolId);
        (uint160 sqrtPriceHat, uint96 lvrRateX32) = hook.closeState(poolId);
        int24 meanTick = LvrMath.floorTick(meter.lastMeanQ8);
        snapshot.windowSeconds = meter.window;
        snapshot.secondsIntoWindow = meter.lastTs - uint256(meter.windowId) * meter.window;
        snapshot.holdSeconds = meter.lastTs - uint256(entryTimestamp);
        snapshot.minHoldSeconds = hook.minHold(meter.window);
        snapshot.vaultRangeActive = range.liquidity > 0 && range.tickLower <= meanTick && meanTick < range.tickUpper;
        snapshot.lastTick = meter.lastTick;
        snapshot.lastMeanTickQ8 = meter.lastMeanQ8;
        snapshot.lvrRateX32 = lvrRateX32;
        snapshot.sqrtPriceHat = SqrtPriceX96.wrap(sqrtPriceHat);
    }
}
