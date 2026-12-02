// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "v4-core/src/libraries/SafeCast.sol";

/// @title Units: the core value types of Net's accounting
/// @notice Four user-defined value types, so the compiler keeps units apart and call sites read like the
///         spec. Every scaled value that is not one of these keeps its unit in its name (`...X64`, `...X32`,
///         `...Q8`, `...Seconds`). Glossary: docs/accountant-design.md. Conventions: docs/code-style.md.
///
///         | Type           | Underlying | Meaning                                                           |
///         |----------------|------------|-------------------------------------------------------------------|
///         | `Token1`       | uint256    | an amount in the unit of account (raw token1), e.g. fees, LVR, V  |
///         | `GrowthX128`   | uint256    | token1 per unit (share or liquidity), Q128.128. As an index it     |
///         |                |            | wraps mod 2^256 like v4 `feeGrowthGlobal`; only differences count |
///         | `SqrtPriceX96` | uint160    | √(token1/token0), Q64.96, as v4 `sqrtPriceX96`                    |
///         | `Shares`       | uint256    | NetVault shares (18 decimals, non-transferable)                   |
///
/// @dev Arithmetic rules:
///      - `Token1` and `Shares` `+`/`-` are checked (revert on overflow/underflow).
///      - `GrowthX128` `+`/`-` WRAP mod 2^256 (intended, as v4 fee growth): `now - snapshot` is the growth
///        since the snapshot even if the index wrapped in between.
///      - Every helper that divides names its rounding: `...Down` floors, `...Up` ceils.
///      - Compound assignment (`+=`) is not defined for user-defined operators: write `a = a + b`.

/// @notice An amount in the unit of account: raw token1 (token0 amounts are converted at a stated price).
type Token1 is uint256;

/// @notice Token1 per unit (vault share or v4 liquidity), Q128.128. Indices wrap mod 2^256.
type GrowthX128 is uint256;

/// @notice √(token1/token0) as Q64.96, the v4 `sqrtPriceX96` format.
type SqrtPriceX96 is uint160;

/// @notice NetVault shares.
type Shares is uint256;

using {
    addToken1 as +,
    subToken1 as -,
    eqToken1 as ==,
    neqToken1 as !=,
    ltToken1 as <,
    lteToken1 as <=,
    gtToken1 as >,
    gteToken1 as >=
} for Token1 global;
using Token1Lib for Token1 global;

using {addGrowth as +, subGrowth as -, eqGrowth as ==, neqGrowth as !=} for GrowthX128 global;
using GrowthX128Lib for GrowthX128 global;

using {eqSqrtPrice as ==, neqSqrtPrice as !=} for SqrtPriceX96 global;
using SqrtPriceX96Lib for SqrtPriceX96 global;

using {
    addShares as +,
    subShares as -,
    eqShares as ==,
    neqShares as !=,
    ltShares as <,
    lteShares as <=,
    gtShares as >,
    gteShares as >=
} for Shares global;
using SharesLib for Shares global;

// ====================================================================== Token1 operators (checked)

function addToken1(Token1 a, Token1 b) pure returns (Token1) {
    return Token1.wrap(Token1.unwrap(a) + Token1.unwrap(b));
}

function subToken1(Token1 a, Token1 b) pure returns (Token1) {
    return Token1.wrap(Token1.unwrap(a) - Token1.unwrap(b));
}

function eqToken1(Token1 a, Token1 b) pure returns (bool) {
    return Token1.unwrap(a) == Token1.unwrap(b);
}

function neqToken1(Token1 a, Token1 b) pure returns (bool) {
    return Token1.unwrap(a) != Token1.unwrap(b);
}

function ltToken1(Token1 a, Token1 b) pure returns (bool) {
    return Token1.unwrap(a) < Token1.unwrap(b);
}

function lteToken1(Token1 a, Token1 b) pure returns (bool) {
    return Token1.unwrap(a) <= Token1.unwrap(b);
}

function gtToken1(Token1 a, Token1 b) pure returns (bool) {
    return Token1.unwrap(a) > Token1.unwrap(b);
}

function gteToken1(Token1 a, Token1 b) pure returns (bool) {
    return Token1.unwrap(a) >= Token1.unwrap(b);
}

// ====================================================================== GrowthX128 operators (wrapping)

/// @dev Wraps mod 2^256: indices are two's-complement accumulators, as v4 `feeGrowthGlobal`.
function addGrowth(GrowthX128 a, GrowthX128 b) pure returns (GrowthX128) {
    // Intended wrap: an index is only ever read as a difference of two of its values.
    unchecked {
        return GrowthX128.wrap(GrowthX128.unwrap(a) + GrowthX128.unwrap(b));
    }
}

/// @dev Wraps mod 2^256: `now - snapshot` is the growth since the snapshot, even across a wrap.
function subGrowth(GrowthX128 a, GrowthX128 b) pure returns (GrowthX128) {
    // Intended wrap: the true growth between two reads is < 2^256, so the modular difference is exact.
    unchecked {
        return GrowthX128.wrap(GrowthX128.unwrap(a) - GrowthX128.unwrap(b));
    }
}

function eqGrowth(GrowthX128 a, GrowthX128 b) pure returns (bool) {
    return GrowthX128.unwrap(a) == GrowthX128.unwrap(b);
}

function neqGrowth(GrowthX128 a, GrowthX128 b) pure returns (bool) {
    return GrowthX128.unwrap(a) != GrowthX128.unwrap(b);
}

// ====================================================================== SqrtPriceX96 operators

function eqSqrtPrice(SqrtPriceX96 a, SqrtPriceX96 b) pure returns (bool) {
    return SqrtPriceX96.unwrap(a) == SqrtPriceX96.unwrap(b);
}

function neqSqrtPrice(SqrtPriceX96 a, SqrtPriceX96 b) pure returns (bool) {
    return SqrtPriceX96.unwrap(a) != SqrtPriceX96.unwrap(b);
}

// ====================================================================== Shares operators (checked)

function addShares(Shares a, Shares b) pure returns (Shares) {
    return Shares.wrap(Shares.unwrap(a) + Shares.unwrap(b));
}

function subShares(Shares a, Shares b) pure returns (Shares) {
    return Shares.wrap(Shares.unwrap(a) - Shares.unwrap(b));
}

function eqShares(Shares a, Shares b) pure returns (bool) {
    return Shares.unwrap(a) == Shares.unwrap(b);
}

function neqShares(Shares a, Shares b) pure returns (bool) {
    return Shares.unwrap(a) != Shares.unwrap(b);
}

function ltShares(Shares a, Shares b) pure returns (bool) {
    return Shares.unwrap(a) < Shares.unwrap(b);
}

function lteShares(Shares a, Shares b) pure returns (bool) {
    return Shares.unwrap(a) <= Shares.unwrap(b);
}

function gtShares(Shares a, Shares b) pure returns (bool) {
    return Shares.unwrap(a) > Shares.unwrap(b);
}

function gteShares(Shares a, Shares b) pure returns (bool) {
    return Shares.unwrap(a) >= Shares.unwrap(b);
}

// ====================================================================== helpers

/// @title Token1Lib
/// @notice Conversions and rounding-named scaling of unit-of-account amounts.
library Token1Lib {
    function raw(Token1 a) internal pure returns (uint256) {
        return Token1.unwrap(a);
    }

    function isZero(Token1 a) internal pure returns (bool) {
        return Token1.unwrap(a) == 0;
    }

    /// @notice `a` as a signed amount. Reverts above 2^255 − 1 (never reached by real balances).
    function toInt256(Token1 a) internal pure returns (int256) {
        return SafeCast.toInt256(Token1.unwrap(a));
    }

    /// @notice a − b as a signed amount (P&L can be negative). Reverts if either is above 2^255 − 1.
    function signedSub(Token1 a, Token1 b) internal pure returns (int256) {
        return toInt256(a) - toInt256(b);
    }

    /// @notice ⌊a · numerator / denominator⌋. Reverts if denominator is 0 or the result overflows.
    function mulDivDown(Token1 a, uint256 numerator, uint256 denominator) internal pure returns (Token1) {
        return Token1.wrap(FullMath.mulDiv(Token1.unwrap(a), numerator, denominator));
    }

    /// @notice ⌈a · numerator / denominator⌉. Reverts if denominator is 0 or the result overflows.
    function mulDivUp(Token1 a, uint256 numerator, uint256 denominator) internal pure returns (Token1) {
        return Token1.wrap(FullMath.mulDivRoundingUp(Token1.unwrap(a), numerator, denominator));
    }

    /// @notice ⌊a · part / whole⌋: the part of `a` that `part` of `whole` shares own. Reverts if whole is 0.
    function proRataDown(Token1 a, Shares part, Shares whole) internal pure returns (Token1) {
        return mulDivDown(a, Shares.unwrap(part), Shares.unwrap(whole));
    }

    /// @notice ⌈a · part / whole⌉. Reverts if whole is 0.
    function proRataUp(Token1 a, Shares part, Shares whole) internal pure returns (Token1) {
        return mulDivUp(a, Shares.unwrap(part), Shares.unwrap(whole));
    }
}

/// @title GrowthX128Lib
/// @notice Per-unit growth ↔ amounts. `units` is a count of shares or of v4 liquidity.
library GrowthX128Lib {
    uint256 private constant Q128 = 1 << 128;

    function raw(GrowthX128 g) internal pure returns (uint256) {
        return GrowthX128.unwrap(g);
    }

    /// @notice ⌊units · g / 2^128⌋: the amount `units` earned over growth `g` (a difference of an index).
    function mulDown(GrowthX128 g, uint256 units) internal pure returns (Token1) {
        return Token1.wrap(FullMath.mulDiv(units, GrowthX128.unwrap(g), Q128));
    }

    /// @notice ⌈units · g / 2^128⌉.
    function mulUp(GrowthX128 g, uint256 units) internal pure returns (Token1) {
        return Token1.wrap(FullMath.mulDivRoundingUp(units, GrowthX128.unwrap(g), Q128));
    }

    /// @notice ⌊amount · 2^128 / units⌋: growth per unit when `amount` is spread over `units`.
    ///         Reverts if units is 0.
    function perUnitDown(Token1 amount, uint256 units) internal pure returns (GrowthX128) {
        return GrowthX128.wrap(FullMath.mulDiv(Token1.unwrap(amount), Q128, units));
    }

    /// @notice ⌈amount · 2^128 / units⌉. Reverts if units is 0.
    function perUnitUp(Token1 amount, uint256 units) internal pure returns (GrowthX128) {
        return GrowthX128.wrap(FullMath.mulDivRoundingUp(Token1.unwrap(amount), Q128, units));
    }
}

/// @title SqrtPriceX96Lib
/// @notice Token0 → token1 valuation at a sqrt price: value = amount0 · s² / 2^192, in two mulDivs of s/2^96
///         so the intermediate never exceeds 512 bits.
library SqrtPriceX96Lib {
    uint256 private constant Q96 = 1 << 96;

    function raw(SqrtPriceX96 s) internal pure returns (uint160) {
        return SqrtPriceX96.unwrap(s);
    }

    /// @notice ⌊⌊amount0 · s / 2^96⌋ · s / 2^96⌋: token1 value of `amount0` token0 at P = s²/2^192.
    /// @dev Same steps as `NetMath.value0(x, s, false)`, so results match it to the wei.
    function valueToken0Down(SqrtPriceX96 s, uint256 amount0) internal pure returns (Token1) {
        uint256 sqrtPrice = SqrtPriceX96.unwrap(s);
        return Token1.wrap(FullMath.mulDiv(FullMath.mulDiv(amount0, sqrtPrice, Q96), sqrtPrice, Q96));
    }

    /// @notice ⌈⌈amount0 · s / 2^96⌉ · s / 2^96⌉. Same steps as `NetMath.value0(x, s, true)`.
    function valueToken0Up(SqrtPriceX96 s, uint256 amount0) internal pure returns (Token1) {
        uint256 sqrtPrice = SqrtPriceX96.unwrap(s);
        return
            Token1.wrap(FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(amount0, sqrtPrice, Q96), sqrtPrice, Q96));
    }
}

/// @title SharesLib
library SharesLib {
    function raw(Shares s) internal pure returns (uint256) {
        return Shares.unwrap(s);
    }

    function isZero(Shares s) internal pure returns (bool) {
        return Shares.unwrap(s) == 0;
    }
}

/// @title ProRata
/// @notice Scale a plain quantity (token amount, liquidity, L·seconds) by a share fraction part/whole.
///         For `Token1`, use `Token1.proRataDown/Up`.
library ProRata {
    /// @notice ⌊amount · part / whole⌋. Reverts if whole is 0.
    function down(uint256 amount, Shares part, Shares whole) internal pure returns (uint256) {
        return FullMath.mulDiv(amount, Shares.unwrap(part), Shares.unwrap(whole));
    }

    /// @notice ⌈amount · part / whole⌉. Reverts if whole is 0.
    function up(uint256 amount, Shares part, Shares whole) internal pure returns (uint256) {
        return FullMath.mulDivRoundingUp(amount, Shares.unwrap(part), Shares.unwrap(whole));
    }
}
