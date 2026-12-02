// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import {Token1, GrowthX128, SqrtPriceX96, Shares, GrowthX128Lib, ProRata} from "../src/types/Units.sol";
import {NetMath} from "../src/libraries/NetMath.sol";

/// @notice Units: operators, wrap behaviour of GrowthX128 and the rounding direction of every helper.
contract UnitsTest is Test {
    uint256 constant Q128 = 1 << 128;
    uint256 constant MAX = type(uint256).max;

    // External wrappers so `expectRevert` sees the revert one call deep.
    function addToken1(uint256 a, uint256 b) external pure returns (uint256) {
        return (Token1.wrap(a) + Token1.wrap(b)).raw();
    }

    function subToken1(uint256 a, uint256 b) external pure returns (uint256) {
        return (Token1.wrap(a) - Token1.wrap(b)).raw();
    }

    function subShares(uint256 a, uint256 b) external pure returns (uint256) {
        return (Shares.wrap(a) - Shares.wrap(b)).raw();
    }

    function toInt256(uint256 a) external pure returns (int256) {
        return Token1.wrap(a).toInt256();
    }

    function proRataDown(uint256 a, uint256 part, uint256 whole) external pure returns (uint256) {
        return Token1.wrap(a).proRataDown(Shares.wrap(part), Shares.wrap(whole)).raw();
    }

    // ------------------------------------------------------------------ Token1

    function testFuzz_token1_addSub(uint128 a, uint128 b) public pure {
        Token1 x = Token1.wrap(a);
        Token1 y = Token1.wrap(b);
        assertEq((x + y).raw(), uint256(a) + b);
        assertEq((x + y - y).raw(), a);
        assertEq(x == y, a == b);
        assertEq(x != y, a != b);
        assertEq(x < y, a < b);
        assertEq(x <= y, a <= b);
        assertEq(x > y, a > b);
        assertEq(x >= y, a >= b);
    }

    function test_token1_checkedOverflow() public {
        vm.expectRevert();
        this.addToken1(MAX, 1);
        vm.expectRevert();
        this.subToken1(0, 1);
    }

    function test_token1_toInt256() public {
        assertEq(this.toInt256(uint256(type(int256).max)), type(int256).max);
        vm.expectRevert();
        this.toInt256(uint256(type(int256).max) + 1);
    }

    function testFuzz_token1_signedSub(uint128 a, uint128 b) public pure {
        assertEq(Token1.wrap(a).signedSub(Token1.wrap(b)), int256(uint256(a)) - int256(uint256(b)));
    }

    /// @dev down = ⌊a·n/d⌋ and up = ⌈a·n/d⌉, checked exactly in 256 bits (a, n < 2^120).
    function testFuzz_token1_mulDivRounding(uint120 a, uint120 n, uint120 d) public pure {
        vm.assume(d > 0);
        uint256 exact = uint256(a) * n;
        Token1 down = Token1.wrap(a).mulDivDown(n, d);
        Token1 up = Token1.wrap(a).mulDivUp(n, d);
        assertEq(down.raw(), exact / d, "down floors");
        assertEq(up.raw(), (exact + d - 1) / d, "up ceils");
        assertTrue(down <= up);
        assertEq(up.raw() - down.raw(), exact % d == 0 ? 0 : 1, "differ by 1 iff inexact");
    }

    function testFuzz_token1_proRata(uint128 a, uint128 part, uint128 whole) public pure {
        vm.assume(whole > 0);
        uint256 exact = uint256(a) * part;
        assertEq(Token1.wrap(a).proRataDown(Shares.wrap(part), Shares.wrap(whole)).raw(), exact / whole);
        assertEq(Token1.wrap(a).proRataUp(Shares.wrap(part), Shares.wrap(whole)).raw(), (exact + whole - 1) / whole);
    }

    function test_token1_proRataZeroWholeReverts() public {
        vm.expectRevert();
        this.proRataDown(1, 1, 0);
    }

    function test_token1_isZero() public pure {
        assertTrue(Token1.wrap(0).isZero());
        assertFalse(Token1.wrap(1).isZero());
    }

    // ------------------------------------------------------------------ GrowthX128

    /// @dev (snapshot + growth) − snapshot == growth for ANY snapshot, i.e. across a wrap of the index.
    function testFuzz_growth_wrapRoundTrip(uint256 snapshot, uint256 growth) public pure {
        GrowthX128 snap = GrowthX128.wrap(snapshot);
        GrowthX128 now_ = snap + GrowthX128.wrap(growth);
        assertEq((now_ - snap).raw(), growth);
    }

    function test_growth_wrapsAtMax() public pure {
        GrowthX128 snap = GrowthX128.wrap(MAX - 4); // 5 below the wrap
        GrowthX128 now_ = GrowthX128.wrap(10); // index wrapped past 0
        assertEq((now_ - snap).raw(), 15, "growth across the wrap");
        assertEq((snap + GrowthX128.wrap(5)).raw(), 0, "add wraps, no revert");
        assertTrue(snap + GrowthX128.wrap(15) == now_);
        assertTrue(snap != now_);
    }

    /// @dev mulDown = ⌊units·g/2^128⌋, mulUp = ⌈…⌉; g < 2^128 keeps the exact product in 256 bits.
    function testFuzz_growth_mulRounding(uint128 g, uint128 units) public pure {
        uint256 exact = uint256(g) * units;
        Token1 down = GrowthX128.wrap(g).mulDown(units);
        Token1 up = GrowthX128.wrap(g).mulUp(units);
        assertEq(down.raw(), exact >> 128);
        assertEq(up.raw() - down.raw(), exact % Q128 == 0 ? 0 : 1);
    }

    function test_growth_mulWholeUnit() public pure {
        // 1.5 token1 per unit × 3 units = 4.5 → 4 down, 5 up.
        GrowthX128 g = GrowthX128.wrap(Q128 + Q128 / 2);
        assertEq(g.mulDown(3).raw(), 4);
        assertEq(g.mulUp(3).raw(), 5);
    }

    /// @dev perUnit is the inverse of mul: spreading then collecting never returns more than spread (down)
    ///      and never less (up).
    function testFuzz_growth_perUnitInverse(uint128 amount, uint64 units) public pure {
        vm.assume(units > 0);
        GrowthX128 down = GrowthX128Lib.perUnitDown(Token1.wrap(amount), units);
        GrowthX128 up = GrowthX128Lib.perUnitUp(Token1.wrap(amount), units);
        assertLe(down.mulDown(units).raw(), amount, "spread down, collect down: never more");
        assertGe(up.mulUp(units).raw(), amount, "spread up, collect up: never less");
        assertLe(up.raw() - down.raw(), 1);
    }

    // ------------------------------------------------------------------ SqrtPriceX96

    function testFuzz_sqrtPrice_matchesNetMathValue0(uint128 amount0, int24 tick) public pure {
        tick = int24(bound(tick, TickMath.MIN_TICK, TickMath.MAX_TICK));
        uint160 s = TickMath.getSqrtPriceAtTick(tick);
        SqrtPriceX96 price = SqrtPriceX96.wrap(s);
        Token1 down = price.valueToken0Down(amount0);
        Token1 up = price.valueToken0Up(amount0);
        assertEq(down.raw(), NetMath.value0(amount0, s, false), "down == NetMath.value0(.., false)");
        assertEq(up.raw(), NetMath.value0(amount0, s, true), "up == NetMath.value0(.., true)");
        assertTrue(down <= up);
        // The first step's ≤ 1 rounding is scaled by s/2^96 in the second, plus the second's own ≤ 1.
        assertLe(up.raw() - down.raw(), uint256(s) / (1 << 96) + 2, "two roundings apart by at most sqrtP + 2");
    }

    function test_sqrtPrice_atOne() public pure {
        SqrtPriceX96 one = SqrtPriceX96.wrap(uint160(1 << 96));
        assertEq(one.valueToken0Down(12345).raw(), 12345);
        assertEq(one.valueToken0Up(12345).raw(), 12345);
        assertEq(one.raw(), uint160(1 << 96));
        assertTrue(one == SqrtPriceX96.wrap(uint160(1 << 96)));
        assertTrue(one != SqrtPriceX96.wrap(uint160(1 << 95)));
    }

    function test_sqrtPrice_roundingDirection() public pure {
        // P = 1/4 (√P = 1/2): 3 token0 = 0.75 token1 → 0 down, 1 up.
        SqrtPriceX96 half = SqrtPriceX96.wrap(uint160(1 << 95));
        assertEq(half.valueToken0Down(3).raw(), 0);
        assertEq(half.valueToken0Up(3).raw(), 1);
    }

    // ------------------------------------------------------------------ Shares

    function testFuzz_shares_ops(uint128 a, uint128 b) public pure {
        Shares x = Shares.wrap(a);
        Shares y = Shares.wrap(b);
        assertEq((x + y).raw(), uint256(a) + b);
        assertEq(x < y, a < b);
        assertEq(x <= y, a <= b);
        assertEq(x > y, a > b);
        assertEq(x >= y, a >= b);
        assertEq(x == y, a == b);
        assertEq(x != y, a != b);
        assertEq(x.isZero(), a == 0);
    }

    function test_shares_checkedUnderflow() public {
        vm.expectRevert();
        this.subShares(1, 2);
    }

    function testFuzz_proRata(uint128 amount, uint128 part, uint128 whole) public pure {
        vm.assume(whole > 0);
        uint256 exact = uint256(amount) * part;
        assertEq(ProRata.down(amount, Shares.wrap(part), Shares.wrap(whole)), exact / whole);
        assertEq(ProRata.up(amount, Shares.wrap(part), Shares.wrap(whole)), (exact + whole - 1) / whole);
    }
}
