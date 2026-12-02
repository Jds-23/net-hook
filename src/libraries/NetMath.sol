// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {LvrMath} from "./LvrMath.sol";

/// @title NetMath
/// @notice Fixed-point arithmetic for Net's benchmark index and exit fee (docs/net-v2-spec.md §2.4–2.6).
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
        // Each step multiplies by s/2^96; when s > 2^96 that grows the value, so an input at or above
        // ⌊max · 2^96 / s⌋ could overflow the step: saturate instead.
        uint256 maxStepInput = sX96 > Q96 ? FullMath.mulDiv(type(uint256).max, Q96, sX96) : type(uint256).max;
        uint256 fee0InToken1X128; // ⌈⌈ΔFG0 · s / 2^96⌉ · s / 2^96⌉ = ΔFG0·P̂ rounded up, or max
        if (dFG0X128 >= maxStepInput) {
            fee0InToken1X128 = type(uint256).max;
        } else {
            uint256 afterFirstStep = FullMath.mulDivRoundingUp(dFG0X128, sX96, Q96); // up
            fee0InToken1X128 = afterFirstStep >= maxStepInput
                ? type(uint256).max
                : FullMath.mulDivRoundingUp(afterFirstStep, sX96, Q96); // up
        }
        // Intended wrap: the increment is added to a mod-2^256 index, so wrapping here is the same wrap.
        unchecked {
            inc = fee0InToken1X128 + dFG1X128;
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

    /// @notice Exit stub per unit liquidity (spec §2.4): LVR over the unbooked span from the centre of the
    ///         last closed window to the exit block, duration W/2 + τ. Token1 X128, rounded up.
    /// @dev Both terms are in ticks² over that span, X64 (enough fraction bits that a 1-unit rounding
    ///      is < 1e-12 relative even for sub-tick displacements):
    ///        partial = d²/2^16 · (τ + W/2)/(τ + W/3)    (d = lastTick·256 − lastMeanQ8; E[(x_t − m)²] = σ²(τ + W/3))
    ///        rate    = rateX32 · (τ + W/2) / 2^32
    ///      max(partial, rate) removes the exit-timing bias. The price is the arithmetic mean of √P̂ and
    ///      √P at lastTick + 1 (rounded up).
    /// @param lastTick block-start tick of the exit block (never live slot0)
    /// @param tau seconds since the current window started, < W
    function stubPerL(int24 lastTick, int40 lastMeanQ8, uint256 tau, uint256 W, uint96 rateX32, uint160 sMeanX96)
        internal
        pure
        returns (uint256)
    {
        int256 displacementQ8 = int256(lastTick) * 256 - int256(lastMeanQ8); // d, 1/256 tick
        uint256 displacementSqQ16 = uint256(displacementQ8 * displacementQ8); // d², < 2^58
        // (τ + W/2)/(τ + W/3) = 3(2τ + W) / (2(3τ + W)); the 2^32/2^16 scale folds into the numerator.
        // d²·3(2τ+W) < 2^58·2^15; × 2^48 inside mulDiv's 512-bit product. Rounded up (more LVR).
        uint256 partialX64 =
            FullMath.mulDivRoundingUp(displacementSqQ16 * 3 * (2 * tau + W), 1 << 48, 2 * (3 * tau + W));
        uint256 rateSpanX64 = uint256(rateX32) * (2 * tau + W) << 31; // rateX32 · (τ + W/2) · 2^32, exact
        uint256 ticksSqX64 = partialX64 > rateSpanX64 ? partialX64 : rateSpanX64; // max(partial, rate)
        if (ticksSqX64 == 0) return 0;
        int24 tickAbove = lastTick < TickMath.MAX_TICK ? lastTick + 1 : lastTick;
        // Mean of √P̂ and √P(lastTick + 1), rounded up.
        uint256 sqrtPriceAvgX96 = (uint256(sMeanX96) + uint256(TickMath.getSqrtPriceAtTick(tickAbove)) + 1) >> 1;
        // ticks² → token1 per L: · K / 2^64, then · √P / 2^96, both rounded up (more LVR).
        return
            FullMath.mulDivRoundingUp(
                FullMath.mulDivRoundingUp(ticksSqX64, LvrMath.K_X128, 1 << 64), sqrtPriceAvgX96, Q96
            );
    }

    /// @notice Expected LVR per unit liquidity over `secs` at the EWMA rate (spec §2.6), token1 X128, up.
    function expectedPerL(uint96 rateX32, uint256 secs, uint160 sX96) internal pure returns (uint256) {
        uint256 x = uint256(rateX32) * secs; // < 2^96 · 2^32
        if (x == 0) return 0;
        return FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(x, LvrMath.K_X128, 1 << 32), sX96, Q96);
    }

    /// @notice Token1 value at √P̂ of liquidity `l` on [lo, hi), rounded down (H rounds LP-favouring).
    function positionValue(uint128 l, int24 lo, int24 hi, uint160 sX96) internal pure returns (uint256) {
        uint160 sLo = TickMath.getSqrtPriceAtTick(lo);
        uint160 sHi = TickMath.getSqrtPriceAtTick(hi);
        uint256 a0;
        uint256 a1;
        if (sX96 <= sLo) {
            a0 = SqrtPriceMath.getAmount0Delta(sLo, sHi, l, false);
        } else if (sX96 < sHi) {
            a0 = SqrtPriceMath.getAmount0Delta(sX96, sHi, l, false);
            a1 = SqrtPriceMath.getAmount1Delta(sLo, sX96, l, false);
        } else {
            a1 = SqrtPriceMath.getAmount1Delta(sLo, sHi, l, false);
        }
        return value0(a0, sX96, false) + a1;
    }

    /// @notice Performance fee for withdrawing `lRem` of `lBefore` (spec §2.5), token1, rounded down.
    /// @dev DEPRECATED: use `ExitFee.performanceFee` (with `ExitFee.excessOverHurdle` for `excess − carry`).
    ///      Kept for `test/utils/NetRef.sol` until integration removes it.
    /// @param excess net_c − max(net_f, 0) for the whole account
    /// @param h P&L vs HODL for the whole account
    /// @param carry negative excess carried forward (≥ 0)
    /// @param dust H at or below this pays 0
    /// @return fee PERF · min(φ·E', φ·H) if H > dust and E' > 0, else 0
    function perfFee(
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

    /// @notice Split a token1-valued fee pro rata over withdrawn amounts (w0, w1), rounded down and capped
    ///         at them.
    function splitFee(uint256 fee, uint256 w0, uint256 w1, uint160 sX96)
        internal
        pure
        returns (uint256 t0, uint256 t1)
    {
        if (fee == 0) return (0, 0);
        uint256 v = value0(w0, sX96, true) + w1; // rounded up: the split never exceeds `fee`
        if (v == 0) return (0, 0);
        if (fee > v) fee = v;
        t0 = FullMath.mulDiv(w0, fee, v);
        t1 = FullMath.mulDiv(w1, fee, v);
    }
}
