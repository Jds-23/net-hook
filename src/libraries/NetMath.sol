// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @title NetMath
/// @notice Fixed-point arithmetic for Net's benchmark index and exit fee (fixes/net-v2-spec.md §2.4–2.6).
/// @dev Units follow v4: per-unit-liquidity growth values are X128, sqrt prices are Q96, and every
///      value is expressed in token1 (the unit of account) using P̂ = s²/2^192, where s is the rounded-up
///      sqrt price of the last closed window mean.
library NetMath {
    uint256 internal constant Q96 = 1 << 96;

    /// @notice Fee part of the benchmark index increment: ΔFG0·P̂ + ΔFG1, per unit full-range liquidity.
    /// @dev ΔFG0·P̂ rounds UP (benchmark fees round up, spec §2.5). The sum wraps mod 2^256, like the
    ///      index itself. Saturates instead of reverting if ΔFG0·P̂ ≥ 2^256 (only reachable with more than
    ///      2^128 token0 of fees per unit liquidity), so the meter can never revert a swap.
    function phiFeeIncrement(uint256 dFG0X128, uint256 dFG1X128, uint160 sX96) internal pure returns (uint256 inc) {
        // Each step multiplies by s/Q96; above 1 it can grow, so check against max·Q96/s first.
        uint256 lim = sX96 > Q96 ? FullMath.mulDiv(type(uint256).max, Q96, sX96) : type(uint256).max;
        uint256 b;
        if (dFG0X128 >= lim) {
            b = type(uint256).max;
        } else {
            uint256 a = FullMath.mulDivRoundingUp(dFG0X128, sX96, Q96);
            b = a >= lim ? type(uint256).max : FullMath.mulDivRoundingUp(a, sX96, Q96);
        }
        unchecked {
            inc = b + dFG1X128;
        }
    }

    /// @notice Token1 value of `x` token0 at P̂ = s²/2^192.
    function value0(uint256 x, uint160 sX96, bool roundUp) internal pure returns (uint256) {
        if (roundUp) return FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(x, sX96, Q96), sX96, Q96);
        return FullMath.mulDiv(FullMath.mulDiv(x, sX96, Q96), sX96, Q96);
    }

    /// @notice Full-range liquidity worth `v` token1 at √P̂ = s/2^96: ℓ = v/(2√P̂), rounded up
    ///         (a bigger benchmark is the LP-favouring direction for the hurdle).
    function fullRangeLiquidity(uint256 v, uint160 sX96) internal pure returns (uint128) {
        uint256 l = FullMath.mulDivRoundingUp(v, Q96, 2 * uint256(sX96));
        return l > type(uint128).max ? type(uint128).max : uint128(l);
    }
}
