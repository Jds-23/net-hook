// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {NetMath} from "../src/libraries/NetMath.sol";
import {LvrMath} from "../src/libraries/LvrMath.sol";

contract NetMathTest is Test {
    uint256 constant Q96 = 1 << 96;

    /// @dev ΔFG0·P̂ rounds up: never below floor(ΔFG0·s²/2^192), at most 2 above it.
    function testFuzz_phiFee_roundsUp(uint128 dFG0, uint128 dFG1, int24 tick) public pure {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        uint160 s = TickMath.getSqrtPriceAtTick(tick);
        uint256 exactFloor = FullMath.mulDiv(FullMath.mulDiv(dFG0, s, Q96), s, Q96);
        uint256 inc = NetMath.phiFeeIncrement(dFG0, dFG1, s);
        uint256 feePart = inc - dFG1;
        assertGe(feePart, exactFloor);
        // floor(floor(x·s/Q)·s/Q) can sit below the true value by < s/Q + 1; rounding up adds ≤ 1 per step.
        assertLe(feePart, exactFloor + s / Q96 + 3);
    }

    function test_phiFee_saturatesInsteadOfReverting() public pure {
        uint160 s = TickMath.MAX_SQRT_PRICE - 1;
        assertEq(NetMath.phiFeeIncrement(type(uint256).max / 2, 0, s), type(uint256).max);
        assertEq(NetMath.phiFeeIncrement(type(uint256).max, 0, s), type(uint256).max);
    }

    function test_phiFee_token1Only_exact() public pure {
        assertEq(NetMath.phiFeeIncrement(0, 12345, TickMath.getSqrtPriceAtTick(777)), 12345);
    }

    // ---------------------------------------------------------------- exit stub (spec §2.4, §4 item 4)

    function _stubRef(int24 lt, int40 mq8, uint256 tau, uint256 w, uint96 rate, uint160 sm) internal returns (uint256) {
        int24 t = lt < TickMath.MAX_TICK ? lt + 1 : lt;
        string[] memory cmd = new string[](10);
        cmd[0] = "../.venv/bin/python";
        cmd[1] = "-I";
        cmd[2] = "script/ref/stub_ref.py";
        cmd[3] = vm.toString(int256(lt));
        cmd[4] = vm.toString(int256(mq8));
        cmd[5] = vm.toString(tau);
        cmd[6] = vm.toString(w);
        cmd[7] = vm.toString(uint256(rate));
        cmd[8] = vm.toString(uint256(sm));
        cmd[9] = vm.toString(uint256(TickMath.getSqrtPriceAtTick(t)));
        return abi.decode(vm.ffi(cmd), (uint256));
    }

    function _checkStub(int24 lt, int40 mq8, uint256 tau, uint256 w, uint96 rate) internal {
        uint160 sm = LvrMath.sqrtAtMeanUp(mq8);
        uint256 got = NetMath.stubPerL(lt, mq8, tau, w, rate, sm);
        uint256 exact = _stubRef(lt, mq8, tau, w, rate, sm);
        assertGe(got, exact, "stub never below exact");
        // Rounding the √P average up costs up to 1/sAvg relative (2.3e-10 at MIN_TICK); the rest is < 1e-12.
        assertLe(got, exact + exact / 1e12 + (2 * exact) / sm + 4, "stub within 1e-12 + sqrt rounding");
    }

    function testFuzz_stub_matchesOracle(int24 lt, int24 dTicks, uint256 tau, bool high, uint64 rate) public {
        lt = int24(bound(lt, TickMath.MIN_TICK, TickMath.MAX_TICK - 1));
        int256 mq = int256(lt) * 256 + int256(bound(dTicks, -5000, 5000)) * 256 + int256(uint256(tau % 256));
        mq = bound(mq, int256(TickMath.MIN_TICK) * 256, int256(TickMath.MAX_TICK) * 256);
        uint256 w = high ? 3600 : 600;
        _checkStub(lt, int40(mq), bound(tau, 0, w - 1), w, uint96(rate));
    }

    function test_stub_tauEdges_andBranches() public {
        // partial branch (rate 0), τ = 0 and τ = W − 1
        _checkStub(1000, 990 * 256, 0, 600, 0);
        _checkStub(1000, 990 * 256, 599, 600, 0);
        // rate branch (no displacement)
        _checkStub(-50, -50 * 256, 0, 600, uint96(5 << 32));
        _checkStub(-50, -50 * 256, 599, 3600, uint96(5 << 32));
        // zero: no displacement, no rate
        assertEq(NetMath.stubPerL(7, 7 * 256, 123, 600, 0, TickMath.getSqrtPriceAtTick(8)), 0);
    }

    function test_stub_maxPicksLarger() public pure {
        uint160 sm = TickMath.getSqrtPriceAtTick(1);
        uint256 p = NetMath.stubPerL(10, 0, 100, 600, 0, sm);
        uint256 r = NetMath.stubPerL(0, 0, 100, 600, uint96(1 << 40), sm);
        uint256 both = NetMath.stubPerL(10, 0, 100, 600, uint96(1 << 40), sm);
        assertGt(p, 0);
        assertGt(r, 0);
        // max of the two terms, priced at slightly different √P (lastTick differs), so compare loosely
        assertGe(both, p > r ? p : r);
    }

    function testFuzz_expected_atUnitPrice(uint96 rate, uint32 secs) public pure {
        // At √P = 1 the price step is exact: result = ceil(rate·secs·K / 2^32).
        uint256 x = uint256(rate) * secs;
        uint256 want = x == 0 ? 0 : FullMath.mulDivRoundingUp(x, LvrMath.K_X128, 1 << 32);
        assertEq(NetMath.expectedPerL(rate, secs, uint160(Q96)), want);
    }
}
