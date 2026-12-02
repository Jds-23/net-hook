// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Token1, SqrtPriceX96, Shares} from "../types/Units.sol";
import {Accruals, Principal} from "./LpAccount.sol";

// ====================================================================== exit-time inputs and outputs

/// @notice P&L since entry as booked if the LP exited now (spec §2.4–2.6), token1:
///             net_c = vaultFees − vaultLvr − rebalanceCost        net_f = benchmarkFees − benchmarkLvr
struct PnlSinceEntry {
    Token1 vaultFees;
    Token1 vaultLvr; // realised + exit stub, or expected LVR (short hold)
    Token1 rebalanceCost;
    Token1 benchmarkFees;
    Token1 benchmarkLvr; // realised + exit stub, or expected LVR over the whole hold (short hold)
}

/// @notice The hook's meter as the exit reads it (never live slot0), plus the LP's hold. Was `Exit`.
struct MeterSnapshot {
    uint256 windowSeconds; // W
    uint256 secondsIntoWindow; // τ = meter.lastTs − windowId·W, < W
    uint256 holdSeconds; // meter.lastTs − account.entryTimestamp
    uint256 minHoldSeconds; // MIN_HOLD = max(3600, 2W)
    bool vaultRangeActive; // vault holds liquidity and tickLower ≤ ⌊mean tick⌋ < tickUpper
    int24 lastTick; // block-start tick of the exit block
    int40 lastMeanTickQ8; // last closed window mean, 1/256 tick
    uint96 lvrRateX32; // EWMA LVR rate, ticks² per second, X32
    SqrtPriceX96 sqrtPriceHat; // √P̂, the unit-of-account price
}

/// @notice The whole vault valued at one price: the price the exit fee is evaluated at.
struct Valuation {
    SqrtPriceX96 sqrtPrice; // √P̂ for a guarded exit; √P̂ or live √p for an emergency exit
    Token1 vaultValue; // position + idle at that price, fees just collected included
}

/// @notice Which shares an exit redeems.
struct Redemption {
    Shares redeemed;
    Shares lpSharesBefore; // the LP's shares before the burn
    Shares totalSupply; // vault supply before the burn
}

/// @notice An exit fee and the two quantities it is the min of (before the carry and the fraction).
struct ExitQuote {
    Token1 fee; // PERF · min(E', H) · redeemed / lpSharesBefore, or 0
    int256 excessOverBenchmark; // net_c − max(net_f, 0), whole account, before hurdleCarry (spec "excess")
    int256 pnlVsHodl; // H at the quote's price, whole account
}

/// @title ExitFee
/// @notice The exit fee rule (spec §2.4–2.6) as pure functions of an account's accruals, the meter and a
///         valuation. Nothing here reads state, so one set of accruals can be priced at P̂ and at the live
///         price (emergency exit) and compared.
/// @dev Rounding: the fee rounds DOWN; LVR, stubs and the HODL basis round UP (LP-favouring); the LP's
///      value rounds DOWN.
library ExitFee {
    error NotImplemented();

    /// @dev H at or below hodlValue / H_DUST_DIVISOR pays no fee (spec §2.1 H_DUST = 1e-6 of deposits).
    uint256 internal constant H_DUST_DIVISOR = 1_000_000;
    uint256 internal constant BPS = 10_000;

    // ------------------------------------------------------------------ P&L since entry

    /// @notice Whether the short-hold rule applies: hold < MIN_HOLD (spec §2.6).
    function isShortHold(MeterSnapshot memory meter) internal pure returns (bool) {
        return meter.holdSeconds < meter.minHoldSeconds;
    }

    /// @notice P&L since entry for an account with totals `accrued`, if it exited now. Dispatches to the
    ///         short-hold rule or to realised + exit stub. Replaces the old `_pnlSinceEntry`.
    /// @param accrued the account's totals at the exit shares (`LpAccount.accruedSince`)
    /// @param benchmarkLiquidity ℓ_f
    /// @param lpLiquidity the LP's part of the vault's range, ⌊L · lpShares / totalSupply⌋
    function pnlSinceEntry(
        Accruals memory accrued,
        uint128 benchmarkLiquidity,
        uint256 lpLiquidity,
        MeterSnapshot memory meter
    ) internal pure returns (PnlSinceEntry memory pnl) {
        accrued;
        benchmarkLiquidity;
        lpLiquidity;
        meter;
        pnl;
        revert NotImplemented();
    }

    /// @notice Short hold (spec §2.6): book the EXPECTED LVR at the EWMA rate instead of realised + stub.
    /// @dev Fees and rebalance cost as accrued. With e(t) = NetMath.expectedPerL(rate, t, √P̂) (X128):
    ///          liquiditySeconds = accrued.vaultLiquiditySeconds
    ///                             + (vaultRangeActive ? lpLiquidity · (τ + W/2) : 0)      (open span)
    ///          liquiditySeconds = min(liquiditySeconds, lpLiquidity · hold)
    ///          vaultLvr     = ⌈liquiditySeconds · e(1) / 2^128⌉
    ///          benchmarkLvr = ⌈ℓ_f · e(hold) / 2^128⌉          (whole hold; ignores accrued.benchmarkLvr)
    function pnlShortHold(
        Accruals memory accrued,
        uint128 benchmarkLiquidity,
        uint256 lpLiquidity,
        MeterSnapshot memory meter
    ) internal pure returns (PnlSinceEntry memory pnl) {
        accrued;
        benchmarkLiquidity;
        lpLiquidity;
        meter;
        pnl;
        revert NotImplemented();
    }

    /// @notice Hold ≥ MIN_HOLD: realised LVR plus the exit stub over the unbooked span W/2 + τ (spec §2.4).
    /// @dev With stub = NetMath.stubPerL(lastTick, lastMeanTickQ8, τ, W, rate, √P̂) (X128, rounded up):
    ///          vaultLvr     = accrued.vaultLvr + (vaultRangeActive ? ⌈lpLiquidity · stub / 2^128⌉ : 0)
    ///          benchmarkLvr = accrued.benchmarkLvr + ⌈ℓ_f · stub / 2^128⌉     (full range: always in range)
    function pnlWithExitStub(
        Accruals memory accrued,
        uint128 benchmarkLiquidity,
        uint256 lpLiquidity,
        MeterSnapshot memory meter
    ) internal pure returns (PnlSinceEntry memory pnl) {
        accrued;
        benchmarkLiquidity;
        lpLiquidity;
        meter;
        pnl;
        revert NotImplemented();
    }

    // ------------------------------------------------------------------ net, excess, H

    /// @notice net_c = vaultFees − vaultLvr − rebalanceCost (spec §2.5), token1, signed.
    function netVault(PnlSinceEntry memory pnl) internal pure returns (int256) {
        pnl;
        revert NotImplemented();
    }

    /// @notice net_f = benchmarkFees − benchmarkLvr (spec §2.5), token1, signed.
    function netBenchmark(PnlSinceEntry memory pnl) internal pure returns (int256) {
        pnl;
        revert NotImplemented();
    }

    /// @notice excess = net_c − max(net_f, 0): the vault's P&L over the benchmark hurdle (doing nothing
    ///         never beats it). Spec §2.5 "excess".
    function excessOverBenchmark(PnlSinceEntry memory pnl) internal pure returns (int256) {
        pnl;
        revert NotImplemented();
    }

    /// @notice E' = excess − hurdleCarry: the excess over the current hurdle AND the hurdles crystallised
    ///         at earlier top-ups. The fee base. Spec §2.5 "E'".
    function excessOverHurdle(PnlSinceEntry memory pnl, Token1 hurdleCarry) internal pure returns (int256) {
        pnl;
        hurdleCarry;
        revert NotImplemented();
    }

    /// @notice HODL value of the principal at `sqrtPrice`: ⌈amount0 · P⌉ + amount1. Rounded up (a higher
    ///         basis lowers H: LP-favouring).
    function hodlValueUp(Principal memory principal, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        principal;
        sqrtPrice;
        revert NotImplemented();
    }

    /// @notice The LP's part of the vault at a valuation: ⌊vaultValue · lpSharesBefore / totalSupply⌋.
    function lpValueDown(Valuation memory at, Redemption memory redemption) internal pure returns (Token1) {
        at;
        redemption;
        revert NotImplemented();
    }

    /// @notice H = lpValue − hodlValue: P&L vs HODL for the whole account (spec §2.5), signed.
    function pnlVsHodl(Token1 lpValue, Token1 hodlValue) internal pure returns (int256) {
        lpValue;
        hodlValue;
        revert NotImplemented();
    }

    // ------------------------------------------------------------------ the fee

    /// @notice Performance fee for redeeming `redeemed` of `lpSharesBefore` (spec §2.5), token1:
    ///             fee = (E' > 0 && H > dust) ? ⌊⌊min(E', H) · redeemed / lpSharesBefore⌋ · perfBps / 10⁴⌋ : 0
    ///         Both divisions round DOWN (LP-favouring). Moved from `NetMath.perfFee`, whose `excess − carry`
    ///         is now the caller's `excessOverHurdle`.
    /// @param dust H at or below this pays 0 (hodlValue / H_DUST_DIVISOR)
    function performanceFee(
        int256 excessOverHurdle_,
        int256 pnlVsHodl_,
        Token1 dust,
        uint16 perfBps,
        Shares redeemed,
        Shares lpSharesBefore
    ) internal pure returns (Token1 fee) {
        excessOverHurdle_;
        pnlVsHodl_;
        dust;
        perfBps;
        redeemed;
        lpSharesBefore;
        fee;
        revert NotImplemented();
    }

    /// @notice The exit fee at one valuation. Replaces the old `_exitFeeAt`:
    ///             hodlValue = hodlValueUp(principal, at.sqrtPrice)
    ///             H         = lpValueDown(at, redemption) − hodlValue
    ///             fee       = performanceFee(excessOverHurdle(pnl, hurdleCarry), H, hodlValue / 1e6, ...)
    ///         Returns the fee with `excessOverBenchmark(pnl)` (pre-carry, as the `ExitFee` event emits) and H.
    function quote(
        PnlSinceEntry memory pnl,
        Token1 hurdleCarry,
        Principal memory principal,
        Valuation memory at,
        Redemption memory redemption,
        uint16 perfBps
    ) internal pure returns (ExitQuote memory q) {
        pnl;
        hurdleCarry;
        principal;
        at;
        redemption;
        perfBps;
        q;
        revert NotImplemented();
    }

    /// @notice The quote with the larger fee; `a` on a tie. The emergency exit charges
    ///         higherFee(quote at P̂, quote at live price), so it is never cheaper than the guarded exit and
    ///         equals it at p = P̂.
    function higherFee(ExitQuote memory a, ExitQuote memory b) internal pure returns (ExitQuote memory) {
        a;
        b;
        revert NotImplemented();
    }
}
