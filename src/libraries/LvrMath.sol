// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

/// @title LvrMath
/// @notice Fixed-point arithmetic for Net's window-mean LVR meter (fixes/net-v2-spec.md §2.1, §2.3).
/// @dev Units: increments are token1 (raw) per unit of v4 liquidity in X128, the same units as
///      `feeGrowthGlobal1X128`. Every rounding step goes UP, so measured LVR is never below the exact
///      value (LP-favouring).
library LvrMath {
    /// @dev ceil(ln(1.0001)^2 / 4 * 2^128). Used for stub terms (per-tick² LVR rate).
    uint256 internal constant K_X128 = 850620854508044642458543378811;
    /// @dev ceil(1.5 * ln(1.0001)^2 / 4 * 2^128). The 3/2 corrects Var(diff of adjacent window means)
    ///      = 2/3 σ²W for a random walk.
    uint256 internal constant K15_X128 = 1275931281762066963687815068216;
    /// @dev Q96 << 16: dm is in Q8 ticks squared (2^16), sqrt prices in Q96.
    uint256 internal constant Q112 = 1 << 112;

    /// @notice LVR per unit liquidity booked when the window mean moves from `prevQ8` to `newQ8`.
    /// @param prevQ8 previous closed window mean tick, 1/256 tick
    /// @param newQ8 new closed window mean tick, 1/256 tick
    /// @param sPrevX96 sqrt price of the previous mean (rounded up)
    /// @param sNewX96 sqrt price of the new mean (rounded up)
    /// @return inc token1 per unit liquidity, X128, rounded up
    function windowIncrement(int40 prevQ8, int40 newQ8, uint160 sPrevX96, uint160 sNewX96)
        internal
        pure
        returns (uint256 inc)
    {
        int256 d = int256(newQ8) - int256(prevQ8);
        if (d == 0) return 0;
        // |d| <= 2 * 887272 * 256 < 2^29, so dm < 2^58 and dm * K15 < 2^159.
        // casting to 'uint256' is safe because a square is non-negative
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 dm = uint256(d * d);
        // Arithmetic mean of the two sqrt prices, rounded up. Sum < 2^161, fits.
        uint256 sAvg = (uint256(sPrevX96) + uint256(sNewX96) + 1) >> 1;
        // Product < 2^320: needs the 512-bit intermediate of mulDiv. Result < 2^207.
        inc = FullMath.mulDivRoundingUp(dm * K15_X128, sAvg, Q112);
    }

    /// @notice sqrt price used as the unit-of-account for a mean tick: sqrtPriceAtTick(floor(mean) + 1),
    ///         i.e. rounded up to the next tick (LP-favouring), clamped to MAX_TICK.
    function sqrtAtMeanUp(int40 meanQ8) internal pure returns (uint160) {
        int24 t = floorTick(meanQ8);
        if (t < TickMath.MAX_TICK) t += 1;
        return TickMath.getSqrtPriceAtTick(t);
    }

    /// @notice floor(meanQ8 / 256). Arithmetic right shift on a signed int rounds toward -inf.
    function floorTick(int40 meanQ8) internal pure returns (int24) {
        // casting to 'int24' is safe because a mean of ticks is within ±887272·256, so meanQ8 >> 8 fits int24
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(meanQ8 >> 8);
    }

    /// @notice floor(a / b) for b > 0, correct for negative a.
    function floorDiv(int256 a, int256 b) internal pure returns (int256 q) {
        q = a / b;
        if (a % b != 0 && a < 0) q -= 1;
    }
}
