// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LvrMath} from "../src/libraries/LvrMath.sol";

/// @notice Spec §4 item 1: the increment matches an independent Python big-int + 80-digit Decimal oracle,
///         is never below the exact value, and is within 1e-9 relative of it.
contract LvrMathTest is Test {
    int40 constant MAX_Q8 = int40(887272) * 256;

    function _oracle(int40 p, int40 n, uint160 sp, uint160 sn) internal returns (uint256 intRef, uint256 exactFloor) {
        string[] memory cmd = new string[](7);
        cmd[0] = "../.venv/bin/python";
        cmd[1] = "-I";
        cmd[2] = "script/ref/lvr_ref.py";
        cmd[3] = vm.toString(int256(p));
        cmd[4] = vm.toString(int256(n));
        cmd[5] = vm.toString(uint256(sp));
        cmd[6] = vm.toString(uint256(sn));
        (intRef, exactFloor) = abi.decode(vm.ffi(cmd), (uint256, uint256));
    }

    function _check(int40 p, int40 n, uint160 sp, uint160 sn) internal {
        uint256 inc = LvrMath.windowIncrement(p, n, sp, sn);
        (uint256 intRef, uint256 exactFloor) = _oracle(p, n, sp, sn);
        assertEq(inc, intRef, "matches big-int reference");
        assertGe(inc, exactFloor, "never below exact (LP-favouring)");
        assertLe(inc - exactFloor, exactFloor / 1e9 + 2, "within 1e-9 relative");
    }

    function testFuzz_windowIncrement_matchesOracle(int40 p, int40 n, uint160 sp, uint160 sn) public {
        p = int40(bound(p, -MAX_Q8, MAX_Q8));
        n = int40(bound(n, -MAX_Q8, MAX_Q8));
        sp = uint160(bound(sp, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        sn = uint160(bound(sn, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE));
        _check(p, n, sp, sn);
    }

    /// @dev Realistic regime: a window-mean move of up to ±5000 ticks around a random price.
    function testFuzz_windowIncrement_realistic(int24 t, int40 dq) public {
        t = int24(bound(t, -800000, 800000));
        dq = int40(bound(dq, -5000 * 256, 5000 * 256));
        int40 p = int40(t) * 256;
        int40 n = p + dq;
        _check(p, n, LvrMath.sqrtAtMeanUp(p), LvrMath.sqrtAtMeanUp(n));
    }

    function test_extremes_noOverflow() public {
        _check(-MAX_Q8, MAX_Q8, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        _check(MAX_Q8, -MAX_Q8, TickMath.MAX_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
    }

    function test_zeroMove_isZero() public pure {
        assertEq(LvrMath.windowIncrement(1234, 1234, 1 << 96, 1 << 96), 0);
    }

    function testFuzz_floorDiv(int256 a, int256 b) public pure {
        a = bound(a, -1e30, 1e30);
        b = bound(b, 1, 1e12);
        int256 q = LvrMath.floorDiv(a, b);
        assertLe(q * b, a);
        assertGt((q + 1) * b, a);
    }

    function testFuzz_floorTick(int40 q) public pure {
        q = int40(bound(q, -MAX_Q8, MAX_Q8));
        int24 t = LvrMath.floorTick(q);
        assertLe(int256(t) * 256, int256(q));
        assertGt((int256(t) + 1) * 256, int256(q));
    }
}
