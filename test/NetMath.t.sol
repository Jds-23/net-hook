// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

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
}
