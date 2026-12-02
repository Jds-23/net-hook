// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import {Token1, GrowthX128, SqrtPriceX96, Shares} from "../src/types/Units.sol";
import {AccountState, Accruals, BenchmarkIndices, LpAccount, Principal} from "../src/accounting/LpAccount.sol";
import {VaultIndices} from "../src/libraries/VaultIdx.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

/// @notice Holds LP accounts in storage and exposes every `LpAccount` step externally.
contract LpAccountHarness {
    using LpAccount for AccountState;

    mapping(address => AccountState) internal accounts;

    function get(address lp) external view returns (AccountState memory) {
        return accounts[lp];
    }

    function set(address lp, AccountState memory state) external {
        accounts[lp] = state;
    }

    function isOpen(address lp) external view returns (bool) {
        return accounts[lp].isOpen();
    }

    function open(address lp, VaultIndices memory vaultNow, BenchmarkIndices memory benchmarkNow) external {
        accounts[lp].open(vaultNow, benchmarkNow);
    }

    function accruedSince(
        address lp,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares lpShares
    ) external view returns (Accruals memory) {
        return accounts[lp].accruedSince(vaultNow, benchmarkNow, lpShares);
    }

    function checkpoint(address lp, VaultIndices memory vaultNow, BenchmarkIndices memory benchmarkNow, Shares lpShares)
        external
    {
        Accruals memory accrued = accounts[lp].accruedSince(vaultNow, benchmarkNow, lpShares);
        accounts[lp].crystallise(accrued, vaultNow, benchmarkNow);
    }

    function mergeTopUp(
        address lp,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares sharesBeforeTopUp,
        bool crystalliseHurdle
    ) external {
        accounts[lp].mergeTopUp(vaultNow, benchmarkNow, sharesBeforeTopUp, crystalliseHurdle);
    }

    function addPrincipal(address lp, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat)
        external
        returns (uint128)
    {
        return accounts[lp].addPrincipal(amount0, amount1, sqrtPriceHat);
    }

    /// @dev As the exit calls it: accrue at `sharesBefore`, then keep `keptShares` of them.
    function keepFraction(
        address lp,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares keptShares,
        Shares sharesBefore
    ) external {
        AccountState storage account = accounts[lp];
        Accruals memory accrued = account.accruedSince(vaultNow, benchmarkNow, sharesBefore);
        account.keepFraction(accrued, vaultNow, benchmarkNow, keptShares, sharesBefore);
    }

    function close(address lp) external {
        accounts[lp].close();
    }

    function benchmarkLiquidityUp(Token1 value, SqrtPriceX96 sqrtPriceHat) external pure returns (uint128) {
        return LpAccount.benchmarkLiquidityUp(value, sqrtPriceHat);
    }
}

/// @notice LpAccount steps: open, accrual (wrapping indices, rounding direction, additivity), top-up merge
///         (hurdle crystallisation keeps E' additive), add principal, keep a fraction, close.
contract LpAccountTest is Test {
    uint256 constant Q64 = 1 << 64;
    uint256 constant Q128 = 1 << 128;
    address constant LP = address(0xA11CE);
    address constant TWIN = address(0xB0B);

    LpAccountHarness harness;

    function setUp() public {
        harness = new LpAccountHarness();
        vm.warp(1_700_000_000);
    }

    // ------------------------------------------------------------------ fixtures

    /// @dev Vault and benchmark indices all equal to `start + step · k` for distinct k, so every field moves.
    function _vaultAt(uint256 start, uint256 step) internal pure returns (VaultIndices memory v) {
        unchecked {
            v.feesPerShare = GrowthX128.wrap(start + step);
            v.lvrPerShare = GrowthX128.wrap(start + step * 2);
            v.liquiditySecondsPerShareX64 = start + step * 3;
            v.rebalanceCostPerShare = GrowthX128.wrap(start + step * 4);
        }
    }

    function _benchmarkAt(uint256 start, uint256 feeStep, uint256 lvrStep)
        internal
        pure
        returns (BenchmarkIndices memory b)
    {
        unchecked {
            b.feeIndex = GrowthX128.wrap(start + feeStep);
            b.lvrIndex = GrowthX128.wrap(start + lvrStep);
        }
    }

    /// @dev An open account at indices (start, 0) with ℓ_f = `benchmarkLiquidity` and some prior totals.
    function _seed(address lp, uint256 start, uint128 benchmarkLiquidity, uint96 priorTotal) internal {
        AccountState memory state;
        state.entryTimestamp = uint32(vm.getBlockTimestamp());
        state.principal = Principal(1e18, 2e18);
        state.vault.feesPerShareSnapshot = GrowthX128.wrap(start);
        state.vault.lvrPerShareSnapshot = GrowthX128.wrap(start);
        state.vault.liquiditySecondsPerShareX64Snapshot = start;
        state.vault.rebalanceCostPerShareSnapshot = GrowthX128.wrap(start);
        state.vault.fees = Token1.wrap(priorTotal);
        state.vault.lvr = Token1.wrap(priorTotal / 2);
        state.vault.liquiditySeconds = priorTotal / 3;
        state.vault.rebalanceCost = Token1.wrap(priorTotal / 4);
        state.benchmark.liquidity = benchmarkLiquidity;
        state.benchmark.feeIndexSnapshot = GrowthX128.wrap(start);
        state.benchmark.lvrIndexSnapshot = GrowthX128.wrap(start);
        state.benchmark.fees = Token1.wrap(priorTotal / 5);
        state.benchmark.lvr = Token1.wrap(priorTotal / 6);
        state.hurdleCarry = Token1.wrap(priorTotal / 7);
        harness.set(lp, state);
    }

    function _totals(AccountState memory state) internal pure returns (Accruals memory a) {
        a.vaultFees = state.vault.fees;
        a.vaultLvr = state.vault.lvr;
        a.vaultLiquiditySeconds = state.vault.liquiditySeconds;
        a.rebalanceCost = state.vault.rebalanceCost;
        a.benchmarkFees = state.benchmark.fees;
        a.benchmarkLvr = state.benchmark.lvr;
    }

    /// @dev E' = net_c − max(net_f, 0) − hurdleCarry (the vault minus the hurdle, what the fee is the min of).
    function _excessOverHurdle(Accruals memory a, Token1 hurdleCarry) internal pure returns (int256) {
        int256 netVault = int256(a.vaultFees.raw()) - int256(a.vaultLvr.raw()) - int256(a.rebalanceCost.raw());
        int256 netBenchmark = int256(a.benchmarkFees.raw()) - int256(a.benchmarkLvr.raw());
        return netVault - (netBenchmark > 0 ? netBenchmark : int256(0)) - int256(hurdleCarry.raw());
    }

    function _assertSnapshotsAt(AccountState memory state, VaultIndices memory v, BenchmarkIndices memory b)
        internal
        pure
    {
        assertEq(state.vault.feesPerShareSnapshot.raw(), v.feesPerShare.raw(), "fees snapshot");
        assertEq(state.vault.lvrPerShareSnapshot.raw(), v.lvrPerShare.raw(), "lvr snapshot");
        assertEq(state.vault.liquiditySecondsPerShareX64Snapshot, v.liquiditySecondsPerShareX64, "lsec snapshot");
        assertEq(state.vault.rebalanceCostPerShareSnapshot.raw(), v.rebalanceCostPerShare.raw(), "cost snapshot");
        assertEq(state.benchmark.feeIndexSnapshot.raw(), b.feeIndex.raw(), "fee index snapshot");
        assertEq(state.benchmark.lvrIndexSnapshot.raw(), b.lvrIndex.raw(), "lvr index snapshot");
    }

    function _assertTotalsEq(Accruals memory a, Accruals memory b) internal pure {
        assertEq(a.vaultFees.raw(), b.vaultFees.raw(), "vaultFees");
        assertEq(a.vaultLvr.raw(), b.vaultLvr.raw(), "vaultLvr");
        assertEq(a.vaultLiquiditySeconds, b.vaultLiquiditySeconds, "vaultLiquiditySeconds");
        assertEq(a.rebalanceCost.raw(), b.rebalanceCost.raw(), "rebalanceCost");
        assertEq(a.benchmarkFees.raw(), b.benchmarkFees.raw(), "benchmarkFees");
        assertEq(a.benchmarkLvr.raw(), b.benchmarkLvr.raw(), "benchmarkLvr");
    }

    // ------------------------------------------------------------------ open / isOpen / close

    function test_open_setsEntryAndSnapshotsWithZeroTotals() public {
        assertFalse(harness.isOpen(LP));
        VaultIndices memory v = _vaultAt(123, 7);
        BenchmarkIndices memory b = _benchmarkAt(456, 11, 3);
        harness.open(LP, v, b);

        AccountState memory state = harness.get(LP);
        assertTrue(harness.isOpen(LP));
        assertEq(state.entryTimestamp, uint32(vm.getBlockTimestamp()));
        _assertSnapshotsAt(state, v, b);
        _assertTotalsEq(
            _totals(state), Accruals(Token1.wrap(0), Token1.wrap(0), 0, Token1.wrap(0), Token1.wrap(0), Token1.wrap(0))
        );
        assertEq(state.benchmark.liquidity, 0);
        assertEq(state.hurdleCarry.raw(), 0);
    }

    function test_close_deletesEverything_thenReopensFresh() public {
        _seed(LP, 5, 1e18, 1e20);
        harness.close(LP);
        assertFalse(harness.isOpen(LP));
        assertEq(keccak256(abi.encode(harness.get(LP))), keccak256(abi.encode(_emptyAccount())));

        vm.warp(vm.getBlockTimestamp() + 1 days);
        VaultIndices memory v = _vaultAt(99, 1);
        BenchmarkIndices memory b = _benchmarkAt(77, 2, 1);
        harness.open(LP, v, b);
        AccountState memory state = harness.get(LP);
        assertEq(state.entryTimestamp, uint32(vm.getBlockTimestamp()));
        assertEq(state.principal.token0, 0);
        assertEq(state.benchmark.liquidity, 0);
        assertEq(state.hurdleCarry.raw(), 0);
        _assertSnapshotsAt(state, v, b);
    }

    function _emptyAccount() internal pure returns (AccountState memory empty) {}

    // ------------------------------------------------------------------ accruedSince / checkpoint

    /// @dev One unit of growth per share (2^128 X128) books exactly `shares` of each total.
    function test_accruedSince_exactUnits() public {
        _seed(LP, 0, 3e18, 0);
        uint256 shares = 5e18;
        Accruals memory a =
            harness.accruedSince(LP, _vaultAt(0, Q128), _benchmarkAt(0, Q128, Q128 / 2), Shares.wrap(shares));
        assertEq(a.vaultFees.raw(), shares);
        assertEq(a.vaultLvr.raw(), shares * 2);
        // liquiditySeconds index is X64: 3·2^128 per share is 3·2^64 L·s per share.
        assertEq(a.vaultLiquiditySeconds, shares * 3 * Q64);
        assertEq(a.rebalanceCost.raw(), shares * 4);
        assertEq(a.benchmarkFees.raw(), 3e18);
        assertEq(a.benchmarkLvr.raw(), 1.5e18);
    }

    /// @dev A growth of 1 (in X128) at 1 share is far below one wei: fees floor to 0, the rest ceil to 1.
    function test_accruedSince_roundingFavoursLp() public {
        _seed(LP, 0, 1, 0);
        Accruals memory a = harness.accruedSince(LP, _vaultAt(0, 1), _benchmarkAt(0, 1, 1), Shares.wrap(1));
        assertEq(a.vaultFees.raw(), 0, "fees down");
        assertEq(a.vaultLvr.raw(), 1, "lvr up");
        assertEq(a.vaultLiquiditySeconds, 1, "lsec up");
        assertEq(a.rebalanceCost.raw(), 1, "cost up");
        assertEq(a.benchmarkFees.raw(), 1, "benchmark fees up");
        assertEq(a.benchmarkLvr.raw(), 1, "benchmark lvr up");
    }

    /// @dev Indices that wrapped past 2^256 since the snapshot accrue their true (modular) growth.
    function testFuzz_accruedSince_wrapsAcrossIndexOverflow(uint128 growth, uint128 shares, uint128 benchmarkLiquidity)
        public
    {
        growth = uint128(bound(growth, 1, type(uint128).max));
        uint256 start = type(uint256).max - growth / 2; // the index wraps halfway through the move
        _seed(LP, start, benchmarkLiquidity, 0);
        Accruals memory wrapped =
            harness.accruedSince(LP, _vaultAt(start, growth), _benchmarkAt(start, growth, growth), Shares.wrap(shares));

        _seed(TWIN, 0, benchmarkLiquidity, 0);
        Accruals memory plain =
            harness.accruedSince(TWIN, _vaultAt(0, growth), _benchmarkAt(0, growth, growth), Shares.wrap(shares));
        _assertTotalsEq(wrapped, plain);
        assertEq(wrapped.vaultFees.raw(), FullMath.mulDiv(shares, growth, Q128));
    }

    /// @dev accruedSince writes nothing, and checkpoint stores exactly what it returned, snapshots at now.
    function testFuzz_accruedSince_isWhatCheckpointWrites(
        uint256 start,
        uint128 step,
        uint128 shares,
        uint128 benchmarkLiquidity,
        uint96 priorTotal
    ) public {
        _seed(LP, start, benchmarkLiquidity, priorTotal);
        VaultIndices memory v = _vaultAt(start, step);
        BenchmarkIndices memory b = _benchmarkAt(start, step, step / 3);

        bytes32 before = keccak256(abi.encode(harness.get(LP)));
        Accruals memory viewed = harness.accruedSince(LP, v, b, Shares.wrap(shares));
        assertEq(keccak256(abi.encode(harness.get(LP))), before, "view wrote");

        harness.checkpoint(LP, v, b, Shares.wrap(shares));
        AccountState memory state = harness.get(LP);
        _assertTotalsEq(_totals(state), viewed);
        _assertSnapshotsAt(state, v, b);
        assertEq(state.benchmark.liquidity, benchmarkLiquidity, "l_f kept");
        assertEq(state.hurdleCarry.raw(), priorTotal / 7, "carry kept");
    }

    /// @dev Two checkpoints over a move == one checkpoint over the whole move, within 1 wei per field, and the
    ///      split never books against the LP: fees ≤, LVR/L·s/cost/benchmark ≥ the single checkpoint.
    function testFuzz_checkpoint_additive(
        uint256 start,
        uint128 firstStep,
        uint128 secondStep,
        uint128 shares,
        uint128 benchmarkLiquidity
    ) public {
        _seed(LP, start, benchmarkLiquidity, 0);
        _seed(TWIN, start, benchmarkLiquidity, 0);
        uint256 totalStep = uint256(firstStep) + secondStep;
        VaultIndices memory vMid = _vaultAt(start, firstStep);
        BenchmarkIndices memory bMid = _benchmarkAt(start, firstStep, firstStep / 2);
        VaultIndices memory vEnd = _vaultAt(start, totalStep);
        BenchmarkIndices memory bEnd = _benchmarkAt(start, totalStep, totalStep / 2);

        harness.checkpoint(LP, vMid, bMid, Shares.wrap(shares));
        harness.checkpoint(LP, vEnd, bEnd, Shares.wrap(shares));
        harness.checkpoint(TWIN, vEnd, bEnd, Shares.wrap(shares));

        Accruals memory split = _totals(harness.get(LP));
        Accruals memory whole = _totals(harness.get(TWIN));
        _assertWithinOneDown(split.vaultFees.raw(), whole.vaultFees.raw(), "vaultFees");
        _assertWithinOneUp(split.vaultLvr.raw(), whole.vaultLvr.raw(), "vaultLvr");
        _assertWithinOneUp(split.vaultLiquiditySeconds, whole.vaultLiquiditySeconds, "vaultLiquiditySeconds");
        _assertWithinOneUp(split.rebalanceCost.raw(), whole.rebalanceCost.raw(), "rebalanceCost");
        _assertWithinOneUp(split.benchmarkFees.raw(), whole.benchmarkFees.raw(), "benchmarkFees");
        _assertWithinOneUp(split.benchmarkLvr.raw(), whole.benchmarkLvr.raw(), "benchmarkLvr");
    }

    /// @dev split ≤ whole ≤ split + 1 (two floors lose at most one unit together).
    function _assertWithinOneDown(uint256 split, uint256 whole, string memory field) internal pure {
        assertLe(split, whole, field);
        assertLe(whole - split, 1, field);
    }

    /// @dev whole ≤ split ≤ whole + 1 (two ceilings gain at most one unit together).
    function _assertWithinOneUp(uint256 split, uint256 whole, string memory field) internal pure {
        assertGe(split, whole, field);
        assertLe(split - whole, 1, field);
    }

    // ------------------------------------------------------------------ mergeTopUp

    /// @dev Without crystallisation a merge is a plain checkpoint at the old shares.
    function testFuzz_mergeTopUp_withoutHurdle_isCheckpoint(
        uint256 start,
        uint128 step,
        uint128 sharesBefore,
        uint128 benchmarkLiquidity,
        uint96 priorTotal
    ) public {
        _seed(LP, start, benchmarkLiquidity, priorTotal);
        _seed(TWIN, start, benchmarkLiquidity, priorTotal);
        VaultIndices memory v = _vaultAt(start, step);
        BenchmarkIndices memory b = _benchmarkAt(start, step, step / 2);
        uint32 entry = harness.get(LP).entryTimestamp;
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        harness.mergeTopUp(LP, v, b, Shares.wrap(sharesBefore), false);
        harness.checkpoint(TWIN, v, b, Shares.wrap(sharesBefore));
        assertEq(keccak256(abi.encode(harness.get(LP))), keccak256(abi.encode(harness.get(TWIN))));
        assertEq(harness.get(LP).entryTimestamp, entry, "entry kept");
    }

    /// @dev Past MIN_HOLD: carry += max(net_f, 0), benchmark totals restart at zero, vault side checkpointed,
    ///      and E' = net_c − max(net_f, 0) − carry is unchanged by the merge.
    function testFuzz_mergeTopUp_withHurdle_crystallisesAndKeepsExcessAdditive(
        uint256 start,
        uint128 step,
        uint128 lvrStep,
        uint128 sharesBefore,
        uint128 benchmarkLiquidity,
        uint96 priorTotal
    ) public {
        _seed(LP, start, benchmarkLiquidity, priorTotal);
        VaultIndices memory v = _vaultAt(start, step);
        BenchmarkIndices memory b = _benchmarkAt(start, step, lvrStep); // net_f of either sign
        uint32 entry = harness.get(LP).entryTimestamp;
        Token1 carryBefore = harness.get(LP).hurdleCarry;
        Accruals memory accrued = harness.accruedSince(LP, v, b, Shares.wrap(sharesBefore));

        harness.mergeTopUp(LP, v, b, Shares.wrap(sharesBefore), true);
        AccountState memory state = harness.get(LP);

        uint256 hurdle =
            accrued.benchmarkFees > accrued.benchmarkLvr ? (accrued.benchmarkFees - accrued.benchmarkLvr).raw() : 0;
        assertEq(state.hurdleCarry.raw(), carryBefore.raw() + hurdle, "carry");
        assertEq(state.benchmark.fees.raw(), 0, "benchmark fees reset");
        assertEq(state.benchmark.lvr.raw(), 0, "benchmark lvr reset");
        assertEq(state.vault.fees.raw(), accrued.vaultFees.raw(), "vault fees");
        assertEq(state.vault.lvr.raw(), accrued.vaultLvr.raw(), "vault lvr");
        assertEq(state.vault.liquiditySeconds, accrued.vaultLiquiditySeconds, "vault lsec");
        assertEq(state.vault.rebalanceCost.raw(), accrued.rebalanceCost.raw(), "vault cost");
        assertEq(state.benchmark.liquidity, benchmarkLiquidity, "l_f kept until addPrincipal");
        assertEq(state.entryTimestamp, entry, "entry kept");
        _assertSnapshotsAt(state, v, b);

        assertEq(_excessOverHurdle(_totals(state), state.hurdleCarry), _excessOverHurdle(accrued, carryBefore), "E'");
    }

    /// @dev A negative benchmark (LVR > fees) adds no carry but still restarts the benchmark.
    function test_mergeTopUp_negativeBenchmark_addsNoCarry() public {
        _seed(LP, 0, 1e18, 0);
        harness.mergeTopUp(LP, _vaultAt(0, Q128), _benchmarkAt(0, Q128, 2 * Q128), Shares.wrap(1e18), true);
        AccountState memory state = harness.get(LP);
        assertEq(state.hurdleCarry.raw(), 0);
        assertEq(state.benchmark.fees.raw(), 0);
        assertEq(state.benchmark.lvr.raw(), 0);
    }

    // ------------------------------------------------------------------ addPrincipal / benchmarkLiquidityUp

    /// @dev Principal adds; ℓ_f grows by the deleted NetMath.fullRangeLiquidity(⌈x0·P̂⌉ + y0, √P̂).
    function testFuzz_addPrincipal_matchesOldDeposit(uint96 amount0, uint96 amount1, uint160 sqrtPrice, uint64 l0)
        public
    {
        // Prices 2^-64 .. 2^64 keep ℓ_f below uint128 (above it the old and new code both revert on the add).
        sqrtPrice = uint160(bound(sqrtPrice, 1 << 64, 1 << 128));
        _seed(LP, 0, l0, 0);
        Principal memory before = harness.get(LP).principal;

        uint128 benchmarkLiquidity = harness.addPrincipal(LP, amount0, amount1, SqrtPriceX96.wrap(sqrtPrice));

        uint128 expectedGrowth = _oldFullRangeLiquidity(NetMath.value0(amount0, sqrtPrice, true) + amount1, sqrtPrice);
        AccountState memory state = harness.get(LP);
        assertEq(benchmarkLiquidity, uint256(l0) + expectedGrowth, "returned l_f");
        assertEq(state.benchmark.liquidity, benchmarkLiquidity, "stored l_f");
        assertEq(state.principal.token0, before.token0 + amount0);
        assertEq(state.principal.token1, before.token1 + amount1);
    }

    function testFuzz_benchmarkLiquidityUp_matchesOldFullRangeLiquidity(uint256 value, uint160 sqrtPrice) public view {
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        value = bound(value, 0, type(uint256).max / (1 << 96)); // keep the 512-bit quotient within uint256
        assertEq(
            harness.benchmarkLiquidityUp(Token1.wrap(value), SqrtPriceX96.wrap(sqrtPrice)),
            _oldFullRangeLiquidity(value, sqrtPrice)
        );
    }

    function test_benchmarkLiquidityUp_roundsUpAndSaturates() public view {
        SqrtPriceX96 one = SqrtPriceX96.wrap(uint160(1 << 96)); // P = 1: ℓ = value / 2
        assertEq(harness.benchmarkLiquidityUp(Token1.wrap(3), one), 2, "1.5 rounds up");
        assertEq(harness.benchmarkLiquidityUp(Token1.wrap(4), one), 2);
        SqrtPriceX96 tiny = SqrtPriceX96.wrap(TickMath.MIN_SQRT_PRICE);
        assertEq(harness.benchmarkLiquidityUp(Token1.wrap(1 << 150), tiny), type(uint128).max, "saturates");
    }

    // ------------------------------------------------------------------ keepFraction

    /// @dev Every amount keeps kept/before of itself: fees floored, everything else ceiled. Snapshots move to
    ///      now, entryTimestamp stays.
    function testFuzz_keepFraction_proportionalWithLpFavouringRounding(
        uint256 start,
        uint128 step,
        uint128 sharesBefore,
        uint128 keptShares,
        uint128 benchmarkLiquidity,
        uint96 priorTotal
    ) public {
        sharesBefore = uint128(bound(sharesBefore, 1, type(uint128).max));
        keptShares = uint128(bound(keptShares, 0, sharesBefore));
        _seed(LP, start, benchmarkLiquidity, priorTotal);
        VaultIndices memory v = _vaultAt(start, step);
        BenchmarkIndices memory b = _benchmarkAt(start, step, step / 2);
        AccountState memory old = harness.get(LP);
        Accruals memory accrued = harness.accruedSince(LP, v, b, Shares.wrap(sharesBefore));

        harness.keepFraction(LP, v, b, Shares.wrap(keptShares), Shares.wrap(sharesBefore));
        AccountState memory state = harness.get(LP);

        uint256 k = keptShares;
        uint256 w = sharesBefore;
        assertEq(state.vault.fees.raw(), FullMath.mulDiv(accrued.vaultFees.raw(), k, w), "fees down");
        assertEq(state.vault.lvr.raw(), FullMath.mulDivRoundingUp(accrued.vaultLvr.raw(), k, w), "lvr up");
        assertEq(
            state.vault.liquiditySeconds, FullMath.mulDivRoundingUp(accrued.vaultLiquiditySeconds, k, w), "lsec up"
        );
        assertEq(
            state.vault.rebalanceCost.raw(), FullMath.mulDivRoundingUp(accrued.rebalanceCost.raw(), k, w), "cost up"
        );
        assertEq(state.benchmark.fees.raw(), FullMath.mulDivRoundingUp(accrued.benchmarkFees.raw(), k, w), "bf up");
        assertEq(state.benchmark.lvr.raw(), FullMath.mulDivRoundingUp(accrued.benchmarkLvr.raw(), k, w), "bl up");
        assertEq(state.hurdleCarry.raw(), FullMath.mulDivRoundingUp(old.hurdleCarry.raw(), k, w), "carry up");
        assertEq(state.principal.token0, FullMath.mulDivRoundingUp(old.principal.token0, k, w), "x0 up");
        assertEq(state.principal.token1, FullMath.mulDivRoundingUp(old.principal.token1, k, w), "y0 up");
        assertEq(state.benchmark.liquidity, FullMath.mulDivRoundingUp(benchmarkLiquidity, k, w), "l_f up");
        assertEq(state.entryTimestamp, old.entryTimestamp, "entry kept");
        _assertSnapshotsAt(state, v, b);
    }

    /// @dev Concrete directions: a third of odd totals floors the fees and ceils the rest.
    function test_keepFraction_roundingDirections() public {
        AccountState memory state;
        state.entryTimestamp = uint32(vm.getBlockTimestamp());
        state.principal = Principal(10, 10);
        state.vault.fees = Token1.wrap(10);
        state.vault.lvr = Token1.wrap(10);
        state.vault.liquiditySeconds = 10;
        state.vault.rebalanceCost = Token1.wrap(10);
        state.benchmark.liquidity = 10;
        state.benchmark.fees = Token1.wrap(10);
        state.benchmark.lvr = Token1.wrap(10);
        state.hurdleCarry = Token1.wrap(10);
        harness.set(LP, state);

        // Indices all 0 = snapshots: nothing accrues, so the step only scales.
        harness.keepFraction(LP, _vaultAt(0, 0), _benchmarkAt(0, 0, 0), Shares.wrap(1), Shares.wrap(3));
        state = harness.get(LP);
        assertEq(state.vault.fees.raw(), 3, "fees down");
        assertEq(state.vault.lvr.raw(), 4);
        assertEq(state.vault.liquiditySeconds, 4);
        assertEq(state.vault.rebalanceCost.raw(), 4);
        assertEq(state.benchmark.fees.raw(), 4);
        assertEq(state.benchmark.lvr.raw(), 4);
        assertEq(state.hurdleCarry.raw(), 4);
        assertEq(state.principal.token0, 4);
        assertEq(state.principal.token1, 4);
        assertEq(state.benchmark.liquidity, 4);
    }

    /// @dev Keeping all shares is a plain checkpoint at sharesBefore.
    function testFuzz_keepFraction_keepAll_isCheckpoint(
        uint256 start,
        uint128 step,
        uint128 shares,
        uint128 benchmarkLiquidity,
        uint96 priorTotal
    ) public {
        shares = uint128(bound(shares, 1, type(uint128).max));
        _seed(LP, start, benchmarkLiquidity, priorTotal);
        _seed(TWIN, start, benchmarkLiquidity, priorTotal);
        VaultIndices memory v = _vaultAt(start, step);
        BenchmarkIndices memory b = _benchmarkAt(start, step, step / 2);

        harness.keepFraction(LP, v, b, Shares.wrap(shares), Shares.wrap(shares));
        harness.checkpoint(TWIN, v, b, Shares.wrap(shares));
        assertEq(keccak256(abi.encode(harness.get(LP))), keccak256(abi.encode(harness.get(TWIN))));
    }

    /// @dev Partial exit, then more accrues on the kept shares: the kept account tracks kept/before of an
    ///      account that never exited, within a few wei (each floor or ceiling moves it by < 1).
    function testFuzz_keepFraction_thenAccrue_tracksProportionalShare(
        uint128 firstStep,
        uint128 secondStep,
        uint64 sharesBefore,
        uint64 keptShares,
        uint64 benchmarkLiquidity
    ) public {
        sharesBefore = uint64(bound(sharesBefore, 1, type(uint64).max));
        keptShares = uint64(bound(keptShares, 1, sharesBefore));
        _seed(LP, 0, benchmarkLiquidity, 0);
        _seed(TWIN, 0, benchmarkLiquidity, 0);
        uint256 totalStep = uint256(firstStep) + secondStep;

        harness.keepFraction(
            LP,
            _vaultAt(0, firstStep),
            _benchmarkAt(0, firstStep, 0),
            Shares.wrap(keptShares),
            Shares.wrap(sharesBefore)
        );
        Accruals memory partThenRest =
            harness.accruedSince(LP, _vaultAt(0, totalStep), _benchmarkAt(0, totalStep, 0), Shares.wrap(keptShares));
        Accruals memory neverExited = harness.accruedSince(
            TWIN, _vaultAt(0, totalStep), _benchmarkAt(0, totalStep, 0), Shares.wrap(sharesBefore)
        );

        uint256 k = keptShares;
        uint256 w = sharesBefore;
        uint256 feesShare = FullMath.mulDiv(neverExited.vaultFees.raw(), k, w);
        uint256 lvrShare = FullMath.mulDiv(neverExited.vaultLvr.raw(), k, w);
        assertApproxEqAbs(partThenRest.vaultFees.raw(), feesShare, 3, "fees");
        assertApproxEqAbs(partThenRest.vaultLvr.raw(), lvrShare, 3, "lvr");
    }

    function _oldFullRangeLiquidity(uint256 v, uint160 sX96) private pure returns (uint128) {
        uint256 l = FullMath.mulDivRoundingUp(v, 1 << 96, 2 * uint256(sX96));
        // forge-lint: disable-next-line(unsafe-typecast)
        return l > type(uint128).max ? type(uint128).max : uint128(l);
    }
}
