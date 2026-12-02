// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {Token1, SqrtPriceX96, Shares} from "../src/types/Units.sol";
import {Accruals, Principal} from "../src/accounting/LpAccount.sol";
import {ExitFee, ExitQuote, MeterSnapshot, PnlSinceEntry, Redemption, Valuation} from "../src/accounting/ExitFee.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

/// @notice Unit and fuzz tests of the pure exit-fee rule (spec §2.4–2.6). No pool: every input is built here.
contract ExitFeeTest is Test {
    uint256 constant Q128 = 1 << 128;
    uint256 constant W = 600;
    uint256 constant MIN_HOLD = 3600; // max(3600, 2W)
    uint16 constant PERF_BPS = 2000;

    // ---------------------------------------------------------------- fixtures

    function _meter(uint256 holdSeconds, bool vaultRangeActive) internal pure returns (MeterSnapshot memory meter) {
        meter.windowSeconds = W;
        meter.secondsIntoWindow = 123;
        meter.holdSeconds = holdSeconds;
        meter.minHoldSeconds = MIN_HOLD;
        meter.vaultRangeActive = vaultRangeActive;
        meter.lastTick = 1010;
        meter.lastMeanTickQ8 = 1000 * 256;
        meter.lvrRateX32 = uint96(3 << 32); // 3 ticks²/s
        meter.sqrtPriceHat = SqrtPriceX96.wrap(TickMath.getSqrtPriceAtTick(1000));
    }

    function _accrued() internal pure returns (Accruals memory accrued) {
        accrued.vaultFees = Token1.wrap(5e18);
        accrued.vaultLvr = Token1.wrap(1e18);
        accrued.vaultLiquiditySeconds = 7e20;
        accrued.rebalanceCost = Token1.wrap(2e17);
        accrued.benchmarkFees = Token1.wrap(3e18);
        accrued.benchmarkLvr = Token1.wrap(8e17);
    }

    function _pnl(uint256 vaultFees, uint256 vaultLvr, uint256 cost, uint256 benchFees, uint256 benchLvr)
        internal
        pure
        returns (PnlSinceEntry memory pnl)
    {
        pnl.vaultFees = Token1.wrap(vaultFees);
        pnl.vaultLvr = Token1.wrap(vaultLvr);
        pnl.rebalanceCost = Token1.wrap(cost);
        pnl.benchmarkFees = Token1.wrap(benchFees);
        pnl.benchmarkLvr = Token1.wrap(benchLvr);
    }

    function _eq(PnlSinceEntry memory a, PnlSinceEntry memory b) internal pure {
        assertEq(a.vaultFees.raw(), b.vaultFees.raw(), "vaultFees");
        assertEq(a.vaultLvr.raw(), b.vaultLvr.raw(), "vaultLvr");
        assertEq(a.rebalanceCost.raw(), b.rebalanceCost.raw(), "rebalanceCost");
        assertEq(a.benchmarkFees.raw(), b.benchmarkFees.raw(), "benchmarkFees");
        assertEq(a.benchmarkLvr.raw(), b.benchmarkLvr.raw(), "benchmarkLvr");
    }

    // ---------------------------------------------------------------- branch selection (§2.6 vs §2.4)

    function test_pnlSinceEntry_minHoldBoundary() public pure {
        Accruals memory accrued = _accrued();
        uint256 lpLiquidity = 1e12;
        uint128 benchmarkLiquidity = 2e12;

        MeterSnapshot memory justShort = _meter(MIN_HOLD - 1, true);
        assertTrue(ExitFee.isShortHold(justShort.holdSeconds, justShort.minHoldSeconds));
        _eq(
            ExitFee.pnlSinceEntry(accrued, benchmarkLiquidity, lpLiquidity, justShort),
            ExitFee.pnlShortHold(accrued, benchmarkLiquidity, lpLiquidity, justShort)
        );

        MeterSnapshot memory atMin = _meter(MIN_HOLD, true);
        assertFalse(ExitFee.isShortHold(atMin.holdSeconds, atMin.minHoldSeconds));
        _eq(
            ExitFee.pnlSinceEntry(accrued, benchmarkLiquidity, lpLiquidity, atMin),
            ExitFee.pnlWithExitStub(accrued, benchmarkLiquidity, lpLiquidity, atMin)
        );
    }

    function testFuzz_pnlSinceEntry_dispatch(uint32 holdSeconds, bool inRange, uint64 lpLiquidity, uint64 lF)
        public
        pure
    {
        MeterSnapshot memory meter = _meter(holdSeconds, inRange);
        Accruals memory accrued = _accrued();
        PnlSinceEntry memory got = ExitFee.pnlSinceEntry(accrued, lF, lpLiquidity, meter);
        PnlSinceEntry memory want = holdSeconds < MIN_HOLD
            ? ExitFee.pnlShortHold(accrued, lF, lpLiquidity, meter)
            : ExitFee.pnlWithExitStub(accrued, lF, lpLiquidity, meter);
        _eq(got, want);
        // Fees and rebalance cost pass through on both branches.
        assertEq(got.vaultFees.raw(), accrued.vaultFees.raw());
        assertEq(got.rebalanceCost.raw(), accrued.rebalanceCost.raw());
        assertEq(got.benchmarkFees.raw(), accrued.benchmarkFees.raw());
    }

    // ---------------------------------------------------------------- short hold (§2.6)

    function _expected(MeterSnapshot memory meter, uint256 secs) internal pure returns (uint256) {
        return NetMath.expectedPerL(meter.lvrRateX32, secs, meter.sqrtPriceHat.raw());
    }

    /// @dev Below the cap: L·s = accrued + (in range ? L·(τ + ⌊W/2⌋) : 0), LVR rounded up.
    function testFuzz_shortHold_liquiditySecondsUncapped(uint64 lpLiquidity, uint64 accruedLs, bool inRange)
        public
        pure
    {
        MeterSnapshot memory meter = _meter(MIN_HOLD - 1, inRange);
        uint256 openSpan = inRange ? uint256(lpLiquidity) * (meter.secondsIntoWindow + W / 2) : 0;
        // keep the sum under L·hold so the cap does not bind
        uint256 maxLs = uint256(lpLiquidity) * meter.holdSeconds;
        uint256 accruedLsBounded = bound(accruedLs, 0, maxLs - openSpan);
        Accruals memory accrued = _accrued();
        accrued.vaultLiquiditySeconds = accruedLsBounded;

        PnlSinceEntry memory pnl = ExitFee.pnlShortHold(accrued, 0, lpLiquidity, meter);
        uint256 ls = accruedLsBounded + openSpan;
        assertEq(pnl.vaultLvr.raw(), FullMath.mulDivRoundingUp(ls, _expected(meter, 1), Q128));
    }

    /// @dev L·s is clamped at lpLiquidity · hold however large the accrued total is.
    function testFuzz_shortHold_liquiditySecondsCap(uint64 lpLiquidity, uint32 holdSeconds, uint128 excessLs)
        public
        pure
    {
        holdSeconds = uint32(bound(holdSeconds, 0, MIN_HOLD - 1));
        MeterSnapshot memory meter = _meter(holdSeconds, true);
        uint256 cap = uint256(lpLiquidity) * holdSeconds;
        Accruals memory accrued = _accrued();
        accrued.vaultLiquiditySeconds = cap + excessLs;

        PnlSinceEntry memory pnl = ExitFee.pnlShortHold(accrued, 0, lpLiquidity, meter);
        assertEq(pnl.vaultLvr.raw(), FullMath.mulDivRoundingUp(cap, _expected(meter, 1), Q128));
    }

    /// @dev Benchmark LVR is ⌈ℓ_f · e(hold)⌉ over the whole hold; the accrued benchmark LVR is ignored.
    function testFuzz_shortHold_benchmarkWholeHold(uint128 lF, uint32 holdSeconds, uint128 accruedBenchLvr)
        public
        pure
    {
        holdSeconds = uint32(bound(holdSeconds, 0, MIN_HOLD - 1));
        MeterSnapshot memory meter = _meter(holdSeconds, false);
        Accruals memory accrued = _accrued();
        accrued.benchmarkLvr = Token1.wrap(accruedBenchLvr);

        PnlSinceEntry memory pnl = ExitFee.pnlShortHold(accrued, lF, 1e12, meter);
        assertEq(pnl.benchmarkLvr.raw(), FullMath.mulDivRoundingUp(lF, _expected(meter, holdSeconds), Q128));
    }

    // ---------------------------------------------------------------- exit stub (§2.4)

    function _stub(MeterSnapshot memory meter) internal pure returns (uint256) {
        return NetMath.stubPerL(
            meter.lastTick,
            meter.lastMeanTickQ8,
            meter.secondsIntoWindow,
            meter.windowSeconds,
            meter.lvrRateX32,
            meter.sqrtPriceHat.raw()
        );
    }

    function testFuzz_stub_vaultOnlyWhenInRange(uint128 lpLiquidity, uint128 lF, uint32 extraHold) public pure {
        Accruals memory accrued = _accrued();
        MeterSnapshot memory inRange = _meter(MIN_HOLD + uint256(extraHold), true);
        MeterSnapshot memory outOfRange = _meter(MIN_HOLD + uint256(extraHold), false);
        uint256 stub = _stub(inRange);
        assertGt(stub, 0);

        PnlSinceEntry memory pIn = ExitFee.pnlWithExitStub(accrued, lF, lpLiquidity, inRange);
        PnlSinceEntry memory pOut = ExitFee.pnlWithExitStub(accrued, lF, lpLiquidity, outOfRange);

        assertEq(pIn.vaultLvr.raw(), accrued.vaultLvr.raw() + FullMath.mulDivRoundingUp(lpLiquidity, stub, Q128));
        assertEq(pOut.vaultLvr.raw(), accrued.vaultLvr.raw(), "out of range: no vault stub");
        // The benchmark is full range: the same stub either way.
        uint256 benchStub = FullMath.mulDivRoundingUp(lF, stub, Q128);
        assertEq(pIn.benchmarkLvr.raw(), accrued.benchmarkLvr.raw() + benchStub);
        assertEq(pOut.benchmarkLvr.raw(), accrued.benchmarkLvr.raw() + benchStub);
    }

    function test_stub_roundsUp() public pure {
        MeterSnapshot memory meter = _meter(MIN_HOLD, true);
        Accruals memory accrued; // all zero
        PnlSinceEntry memory pnl = ExitFee.pnlWithExitStub(accrued, 1, 1, meter);
        // 1 unit of liquidity earns stub/2^128 < 1 wei, rounded up to 1.
        assertLt(_stub(meter), Q128);
        assertEq(pnl.vaultLvr.raw(), 1);
        assertEq(pnl.benchmarkLvr.raw(), 1);
    }

    // ---------------------------------------------------------------- net, excess, E'

    function testFuzz_excessOverBenchmark_hurdleIsMaxNetBenchmarkZero(
        uint64 vaultFees,
        uint64 vaultLvr,
        uint64 cost,
        uint64 benchFees,
        uint64 benchLvr
    ) public pure {
        PnlSinceEntry memory pnl = _pnl(vaultFees, vaultLvr, cost, benchFees, benchLvr);
        int256 netC = int256(uint256(vaultFees)) - int256(uint256(vaultLvr)) - int256(uint256(cost));
        int256 netF = int256(uint256(benchFees)) - int256(uint256(benchLvr));
        assertEq(ExitFee.netVault(pnl), netC);
        assertEq(ExitFee.netBenchmark(pnl), netF);
        assertEq(ExitFee.excessOverBenchmark(pnl), netF > 0 ? netC - netF : netC);
    }

    function test_excessOverBenchmark_losingBenchmarkSetsNoHurdle() public pure {
        PnlSinceEntry memory pnl = _pnl(100, 10, 5, 1, 50); // net_c = 85, net_f = −49
        assertEq(ExitFee.excessOverBenchmark(pnl), 85);
        pnl = _pnl(100, 10, 5, 50, 1); // net_f = 49
        assertEq(ExitFee.excessOverBenchmark(pnl), 36);
    }

    function testFuzz_excessOverHurdle_subtractsCarry(uint64 vaultFees, uint64 benchFees, uint128 carry) public pure {
        PnlSinceEntry memory pnl = _pnl(vaultFees, 0, 0, benchFees, 0);
        assertEq(
            ExitFee.excessOverHurdle(pnl, Token1.wrap(carry)), ExitFee.excessOverBenchmark(pnl) - int256(uint256(carry))
        );
    }

    // ---------------------------------------------------------------- HODL basis and H

    function testFuzz_hodlValueUp_roundsUp(uint128 amount0, uint128 amount1, int24 tick) public pure {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(tick);
        Token1 hodl = ExitFee.hodlValueUp(Principal(amount0, amount1), SqrtPriceX96.wrap(sqrtPrice));
        assertEq(hodl.raw(), NetMath.value0(amount0, sqrtPrice, true) + amount1);
        assertGe(hodl.raw(), NetMath.value0(amount0, sqrtPrice, false) + amount1);
    }

    function testFuzz_lpValueDown_andH(uint128 vaultValue, uint128 lpShares, uint128 extraSupply, uint128 hodl)
        public
        pure
    {
        vm.assume(lpShares > 0);
        Shares supply = Shares.wrap(uint256(lpShares) + extraSupply);
        Valuation memory at = Valuation(SqrtPriceX96.wrap(1 << 96), Token1.wrap(vaultValue));
        Redemption memory r = Redemption(Shares.wrap(1), Shares.wrap(lpShares), supply);
        Token1 lpValue = ExitFee.lpValueDown(at, r);
        assertEq(lpValue.raw(), FullMath.mulDiv(vaultValue, lpShares, supply.raw()));
        assertEq(ExitFee.pnlVsHodl(lpValue, Token1.wrap(hodl)), int256(lpValue.raw()) - int256(uint256(hodl)));
    }

    // ---------------------------------------------------------------- the fee

    function test_performanceFee_zeroWhenExcessNotPositive() public pure {
        Shares one = Shares.wrap(1e18);
        assertEq(ExitFee.performanceFee(0, 1e18, Token1.wrap(0), PERF_BPS, one, one).raw(), 0);
        assertEq(ExitFee.performanceFee(-1, 1e18, Token1.wrap(0), PERF_BPS, one, one).raw(), 0);
        assertGt(ExitFee.performanceFee(1e18, 1e18, Token1.wrap(0), PERF_BPS, one, one).raw(), 0);
    }

    function test_performanceFee_dustBoundary() public pure {
        Shares one = Shares.wrap(1e18);
        Token1 dust = Token1.wrap(1e12);
        assertEq(ExitFee.performanceFee(1e18, -1, dust, PERF_BPS, one, one).raw(), 0, "H < 0");
        assertEq(ExitFee.performanceFee(1e18, 0, dust, PERF_BPS, one, one).raw(), 0, "H = 0");
        assertEq(ExitFee.performanceFee(1e18, 1e12, dust, PERF_BPS, one, one).raw(), 0, "H = dust");
        assertEq(
            ExitFee.performanceFee(1e18, 1e12 + 1, dust, PERF_BPS, one, one).raw(), uint256(1e12 + 1) * 2000 / 10_000
        );
    }

    /// @dev fee = ⌊⌊min(E', H) · r / b⌋ · bps / 10⁴⌋ exactly, so ≤ PERF · min(E', H) · r / b and within 2 wei of it.
    function testFuzz_performanceFee_boundAndRounding(
        int128 excess,
        int128 hodlPnl,
        uint64 dust,
        uint16 perfBps,
        uint128 redeemed,
        uint128 lpSharesBefore
    ) public pure {
        perfBps = uint16(bound(perfBps, 0, 10_000));
        lpSharesBefore = uint128(bound(lpSharesBefore, 1, type(uint128).max));
        redeemed = uint128(bound(redeemed, 0, lpSharesBefore));
        Token1 fee = ExitFee.performanceFee(
            excess, hodlPnl, Token1.wrap(dust), perfBps, Shares.wrap(redeemed), Shares.wrap(lpSharesBefore)
        );
        if (excess <= 0 || hodlPnl <= 0 || uint256(int256(hodlPnl)) <= dust) {
            assertEq(fee.raw(), 0);
            return;
        }
        uint256 feeBase = uint256(int256(excess < hodlPnl ? excess : hodlPnl));
        uint256 want = FullMath.mulDiv(FullMath.mulDiv(feeBase, redeemed, lpSharesBefore), perfBps, 10_000);
        assertEq(fee.raw(), want, "two floors");
        // fee · b · 10⁴ ≤ min · r · bps (never above the exact value) ...
        uint256 exactNumerator = feeBase * redeemed; // < 2^255
        assertLe(fee.raw(), FullMath.mulDiv(exactNumerator, perfBps, uint256(lpSharesBefore) * 10_000));
        // ... and at most 2 wei below it (one floor each).
        assertGe(fee.raw() + 2, FullMath.mulDiv(exactNumerator, perfBps, uint256(lpSharesBefore) * 10_000));
    }

    /// @dev The pre-rewrite `NetMath.perfFee`, verbatim (deleted from src): takes the pre-carry excess and
    ///      the carry. Kept here as the oracle that `performanceFee` and `quote` charge the same fee.
    function _oldPerfFee(
        int256 excess,
        int256 h,
        uint256 carry,
        uint16 perfBps,
        uint128 lRem,
        uint128 lBefore,
        uint256 dust
    ) internal pure returns (uint256 fee) {
        int256 e = excess - int256(carry);
        if (e <= 0 || h <= 0 || uint256(h) <= dust) return 0;
        uint256 m = uint256(e) < uint256(h) ? uint256(e) : uint256(h);
        fee = FullMath.mulDiv(FullMath.mulDiv(m, lRem, lBefore), perfBps, 10_000);
    }

    /// @dev Same result as the old `NetMath.perfFee(excess, H, carry, ...)` with E' = excess − carry.
    function testFuzz_performanceFee_matchesOldPerfFee(
        int128 excess,
        int128 hodlPnl,
        uint64 carry,
        uint64 dust,
        uint128 redeemed,
        uint128 lpSharesBefore
    ) public pure {
        lpSharesBefore = uint128(bound(lpSharesBefore, 1, type(uint128).max));
        redeemed = uint128(bound(redeemed, 0, lpSharesBefore));
        Token1 fee = ExitFee.performanceFee(
            int256(excess) - int256(uint256(carry)),
            hodlPnl,
            Token1.wrap(dust),
            PERF_BPS,
            Shares.wrap(redeemed),
            Shares.wrap(lpSharesBefore)
        );
        assertEq(fee.raw(), _oldPerfFee(excess, hodlPnl, carry, PERF_BPS, redeemed, lpSharesBefore, dust));
    }

    // ---------------------------------------------------------------- quote

    /// @dev quote reports E' (after the carry) and H at the valuation; the fee is unchanged from the old
    ///      rule (`_oldPerfFee` on the pre-carry excess and the carry).
    function testFuzz_quote_reportsExcessOverHurdle(
        uint64 vaultFees,
        uint64 benchFees,
        uint64 carry,
        uint96 vaultValue,
        uint64 amount1,
        uint64 redeemed
    ) public pure {
        PnlSinceEntry memory pnl = _pnl(vaultFees, 0, 0, benchFees, 0);
        // At √P = 1 with no token0, hodlValue = amount1; the LP owns half the vault.
        Redemption memory redemption =
            Redemption(Shares.wrap(bound(redeemed, 1, 1e18)), Shares.wrap(1e18), Shares.wrap(2e18));
        ExitQuote memory q = ExitFee.quote(
            pnl,
            Token1.wrap(carry),
            Principal(0, amount1),
            Valuation(SqrtPriceX96.wrap(1 << 96), Token1.wrap(vaultValue)),
            redemption,
            PERF_BPS
        );

        assertEq(q.excessOverHurdle, ExitFee.excessOverBenchmark(pnl) - int256(uint256(carry)), "reports E'");
        int256 h = int256(uint256(vaultValue) / 2) - int256(uint256(amount1));
        assertEq(q.pnlVsHodl, h, "H");
        uint256 oldFee = _oldPerfFee(
            ExitFee.excessOverBenchmark(pnl),
            h,
            carry,
            PERF_BPS,
            uint128(redemption.redeemed.raw()),
            uint128(redemption.lpSharesBefore.raw()),
            uint256(amount1) / ExitFee.H_DUST_DIVISOR
        );
        assertEq(q.fee.raw(), oldFee, "fee unchanged");
    }

    function test_quote_carryCanZeroTheFee() public pure {
        PnlSinceEntry memory pnl = _pnl(100e18, 0, 0, 0, 0); // excess = 100e18
        Principal memory principal = Principal(0, 100e18);
        Valuation memory at = Valuation(SqrtPriceX96.wrap(1 << 96), Token1.wrap(400e18)); // LP value 200e18, H = 100e18
        Redemption memory redemption = Redemption(Shares.wrap(1e18), Shares.wrap(1e18), Shares.wrap(2e18));

        ExitQuote memory noCarry = ExitFee.quote(pnl, Token1.wrap(0), principal, at, redemption, PERF_BPS);
        assertEq(noCarry.excessOverHurdle, 100e18);
        assertEq(noCarry.fee.raw(), 20e18);

        ExitQuote memory fullCarry = ExitFee.quote(pnl, Token1.wrap(100e18), principal, at, redemption, PERF_BPS);
        assertEq(fullCarry.excessOverHurdle, 0);
        assertEq(fullCarry.fee.raw(), 0);
        assertEq(fullCarry.pnlVsHodl, 100e18);
    }

    // ---------------------------------------------------------------- higherFee

    function test_higherFee_tieKeepsFirst() public pure {
        ExitQuote memory a = ExitQuote(Token1.wrap(5), 1, 2);
        ExitQuote memory b = ExitQuote(Token1.wrap(5), 3, 4);
        assertEq(ExitFee.higherFee(a, b).excessOverHurdle, 1);
        b.fee = Token1.wrap(6);
        assertEq(ExitFee.higherFee(a, b).excessOverHurdle, 3);
        b.fee = Token1.wrap(4);
        assertEq(ExitFee.higherFee(a, b).excessOverHurdle, 1);
    }
}
