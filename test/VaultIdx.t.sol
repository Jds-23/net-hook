// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";

import {Token1, GrowthX128, Shares} from "../src/types/Units.sol";
import {VaultIdx, VaultIndices} from "../src/libraries/VaultIdx.sol";

/// @notice The typed `VaultIdx` books exactly what the untyped pre-rewrite `Idx` update booked.
contract VaultIdxTest is Test {
    /// @dev The pre-rewrite `VaultIdx.accrue` on `Idx {fee, lvr, lsec, cost}`, verbatim.
    function _oldAccrue(uint256[4] memory x, uint256 feeValue, uint256 dLvr, uint64 dSec, uint128 l, uint256 supply)
        internal
        pure
    {
        if (supply == 0) return;
        unchecked {
            x[0] += FullMath.mulDiv(feeValue, FixedPoint128.Q128, supply);
            uint256 lvr = FullMath.mulDivRoundingUp(l, dLvr, FixedPoint128.Q128);
            x[1] += FullMath.mulDivRoundingUp(lvr, FixedPoint128.Q128, supply);
            uint256 ls = uint256(l) * dSec;
            x[2] += FullMath.mulDivRoundingUp(ls, 1 << 64, supply);
        }
    }

    function testFuzz_accrue_matchesUntyped(
        uint256[4] memory start,
        uint128 feeValue,
        uint256 dLvr,
        uint64 dSec,
        uint128 l,
        uint256 supply
    ) public pure {
        supply = bound(supply, 0, type(uint128).max);
        // Keep ⌈l·dLvr/2^128⌉·2^128/supply representable (the old code reverts there too).
        if (supply > 0) dLvr = bound(dLvr, 0, type(uint128).max);
        VaultIndices memory typed =
            VaultIndices(GrowthX128.wrap(start[0]), GrowthX128.wrap(start[1]), start[2], GrowthX128.wrap(start[3]));
        VaultIdx.accrue(typed, Token1.wrap(feeValue), GrowthX128.wrap(dLvr), dSec, l, Shares.wrap(supply));
        _oldAccrue(start, feeValue, dLvr, dSec, l, supply);

        assertEq(typed.feesPerShare.raw(), start[0], "fee");
        assertEq(typed.lvrPerShare.raw(), start[1], "lvr");
        assertEq(typed.liquiditySecondsPerShareX64, start[2], "lsec");
        assertEq(typed.rebalanceCostPerShare.raw(), start[3], "cost untouched");
    }

    function testFuzz_rebalanceCostPerShare_matchesUntyped(uint128 cost, uint256 supply) public pure {
        supply = bound(supply, 1, type(uint256).max);
        assertEq(
            VaultIdx.rebalanceCostPerShareUp(Token1.wrap(cost), Shares.wrap(supply)).raw(),
            FullMath.mulDivRoundingUp(cost, FixedPoint128.Q128, supply)
        );
    }
}
