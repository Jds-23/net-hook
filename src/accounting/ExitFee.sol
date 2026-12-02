// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Token1, GrowthX128, SqrtPriceX96, Shares} from "../types/Units.sol";
import {Accruals, Principal} from "./LpAccount.sol";
import {NetMath} from "../libraries/NetMath.sol";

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

/// @notice The hook's meter as the exit reads it (never live slot0), plus the LP's hold.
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

/// @notice An exit fee and the two quantities it is the min of (whole account, before the fraction redeemed).
///         `excessOverHurdle` is E', after the carry: the value the fee uses and the vault's `ExitFee` event
///         emits.
struct ExitQuote {
    Token1 fee; // PERF · min(E', H) · redeemed / lpSharesBefore, or 0
    int256 excessOverHurdle; // E' = net_c − max(net_f, 0) − hurdleCarry, whole account (spec "E'")
    int256 pnlVsHodl; // H at the quote's price, whole account
}

/// @title ExitFee
/// @notice The exit fee rule (spec §2.4–2.6) as pure functions of an account's accruals, the meter and a
///         valuation. Nothing here reads state, so one set of accruals can be priced at P̂ and at the live
///         price (emergency exit) and compared. Names: glossary in docs/accountant-design.md.
/// @dev Rounding: the fee rounds DOWN; LVR, stubs and the HODL basis round UP (LP-favouring); the LP's
///      value rounds DOWN. Two deliberate exceptions, kept from main, round DOWN in the curator's favour (less
///      vault LVR, so a slightly higher fee): the LP's liquidity ⌊L · lpShares / totalSupply⌋ (< 1 L, computed
///      by the caller) and the short-hold open span τ + ⌊W/2⌋ (< 1 s).
library ExitFee {
    /// @dev H at or below hodlValue / H_DUST_DIVISOR pays no fee (spec §2.1 H_DUST = 1e-6 of deposits).
    uint256 internal constant H_DUST_DIVISOR = 1_000_000;
    uint256 internal constant BPS = 10_000;

    // ------------------------------------------------------------------ P&L since entry

    /// @notice Whether the short-hold rule applies: hold < MIN_HOLD (spec §2.6). The one rule for both the
    ///         exit (`pnlSinceEntry`) and the top-up merge (`NetAccountant._isShortHold`).
    function isShortHold(uint256 holdSeconds, uint256 minHoldSeconds) internal pure returns (bool) {
        return holdSeconds < minHoldSeconds;
    }

    /// @notice P&L since entry for an account with totals `accrued`, if it exited now. Dispatches to the
    ///         short-hold rule or to realised + exit stub.
    /// @param accrued the account's totals at the exit shares (`LpAccount.accruedSince`)
    /// @param benchmarkLiquidity ℓ_f
    /// @param lpLiquidity the LP's part of the vault's range, ⌊L · lpShares / totalSupply⌋ (rounded down:
    ///        curator-favouring by < 1 L, kept from main)
    function pnlSinceEntry(
        Accruals memory accrued,
        uint128 benchmarkLiquidity,
        uint256 lpLiquidity,
        MeterSnapshot memory meter
    ) internal pure returns (PnlSinceEntry memory pnl) {
        return isShortHold(meter.holdSeconds, meter.minHoldSeconds)
            ? pnlShortHold(accrued, benchmarkLiquidity, lpLiquidity, meter)
            : pnlWithExitStub(accrued, benchmarkLiquidity, lpLiquidity, meter);
    }

    /// @notice Short hold (spec §2.6): book the EXPECTED LVR at the EWMA rate instead of realised + stub.
    /// @dev Fees and rebalance cost as accrued. With e(t) = NetMath.expectedPerL(rate, t, √P̂) (X128):
    ///          liquiditySeconds = accrued.vaultLiquiditySeconds
    ///                             + (vaultRangeActive ? lpLiquidity · (τ + ⌊W/2⌋) : 0)    (open span)
    ///          liquiditySeconds = min(liquiditySeconds, lpLiquidity · hold)
    ///          vaultLvr     = ⌈liquiditySeconds · e(1) / 2^128⌉
    ///          benchmarkLvr = ⌈ℓ_f · e(hold) / 2^128⌉          (whole hold; ignores accrued.benchmarkLvr)
    ///      The open span τ + ⌊W/2⌋ is rounded down: curator-favouring by < 1 s, kept from main.
    function pnlShortHold(
        Accruals memory accrued,
        uint128 benchmarkLiquidity,
        uint256 lpLiquidity,
        MeterSnapshot memory meter
    ) internal pure returns (PnlSinceEntry memory pnl) {
        pnl.vaultFees = accrued.vaultFees;
        pnl.rebalanceCost = accrued.rebalanceCost;
        pnl.benchmarkFees = accrued.benchmarkFees;

        // Vault: L·seconds inside the range, plus the unbooked open span if the range is active now. The
        // open span is an estimate, so cap the total at what the LP's part could have spent in the hold.
        uint256 liquiditySeconds = accrued.vaultLiquiditySeconds;
        if (meter.vaultRangeActive) {
            // τ + ⌊W/2⌋, rounded down: curator-favouring by < 1 s (less vault LVR), kept from main.
            uint256 openSpanSeconds = meter.secondsIntoWindow + meter.windowSeconds / 2;
            liquiditySeconds = liquiditySeconds + lpLiquidity * openSpanSeconds;
        }
        uint256 maxLiquiditySeconds = lpLiquidity * meter.holdSeconds;
        if (liquiditySeconds > maxLiquiditySeconds) liquiditySeconds = maxLiquiditySeconds;
        pnl.vaultLvr = expectedLvrPerL(meter, 1).mulUp(liquiditySeconds); // up: more LVR, lower fee

        // Benchmark: full range, so in range for the whole hold.
        pnl.benchmarkLvr = expectedLvrPerL(meter, meter.holdSeconds).mulUp(benchmarkLiquidity); // up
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
        pnl.vaultFees = accrued.vaultFees;
        pnl.rebalanceCost = accrued.rebalanceCost;
        pnl.benchmarkFees = accrued.benchmarkFees;

        GrowthX128 stubPerL = GrowthX128.wrap(
            NetMath.stubPerL(
                meter.lastTick,
                meter.lastMeanTickQ8,
                meter.secondsIntoWindow,
                meter.windowSeconds,
                meter.lvrRateX32,
                meter.sqrtPriceHat.raw()
            )
        );
        // The vault books no LVR while the mean tick is outside its range; the benchmark never leaves its range.
        Token1 vaultStub = meter.vaultRangeActive ? stubPerL.mulUp(lpLiquidity) : Token1.wrap(0); // up
        pnl.vaultLvr = accrued.vaultLvr + vaultStub;
        pnl.benchmarkLvr = accrued.benchmarkLvr + stubPerL.mulUp(benchmarkLiquidity); // up
    }

    /// @dev e(t): expected LVR per unit liquidity over `secondsHeld` at the meter's EWMA rate, priced at √P̂
    ///      (NetMath.expectedPerL, X128, rounded up). Spec §2.6.
    function expectedLvrPerL(MeterSnapshot memory meter, uint256 secondsHeld) private pure returns (GrowthX128) {
        return GrowthX128.wrap(NetMath.expectedPerL(meter.lvrRateX32, secondsHeld, meter.sqrtPriceHat.raw()));
    }

    // ------------------------------------------------------------------ net, excess, H

    /// @notice net_c = vaultFees − vaultLvr − rebalanceCost (spec §2.5), token1, signed.
    function netVault(PnlSinceEntry memory pnl) internal pure returns (int256) {
        return pnl.vaultFees.signedSub(pnl.vaultLvr) - pnl.rebalanceCost.toInt256();
    }

    /// @notice net_f = benchmarkFees − benchmarkLvr (spec §2.5), token1, signed.
    function netBenchmark(PnlSinceEntry memory pnl) internal pure returns (int256) {
        return pnl.benchmarkFees.signedSub(pnl.benchmarkLvr);
    }

    /// @notice excess = net_c − max(net_f, 0): the vault's P&L over the benchmark hurdle (doing nothing
    ///         never beats it). Spec §2.5 "excess".
    function excessOverBenchmark(PnlSinceEntry memory pnl) internal pure returns (int256) {
        int256 hurdle = netBenchmark(pnl);
        if (hurdle < 0) hurdle = 0; // max(net_f, 0): a losing benchmark sets no hurdle
        return netVault(pnl) - hurdle;
    }

    /// @notice E' = excess − hurdleCarry: the excess over the current hurdle AND the hurdles crystallised
    ///         at earlier top-ups. The fee base, and what `quote` reports. Spec §2.5 "E'".
    function excessOverHurdle(PnlSinceEntry memory pnl, Token1 hurdleCarry) internal pure returns (int256) {
        return excessOverBenchmark(pnl) - hurdleCarry.toInt256();
    }

    /// @notice HODL value of the principal at `sqrtPrice`: ⌈amount0 · P⌉ + amount1. Rounded up (a higher
    ///         basis lowers H: LP-favouring).
    function hodlValueUp(Principal memory principal, SqrtPriceX96 sqrtPrice) internal pure returns (Token1) {
        return sqrtPrice.valueToken0Up(principal.token0) + Token1.wrap(principal.token1);
    }

    /// @notice The LP's part of the vault at a valuation: ⌊vaultValue · lpSharesBefore / totalSupply⌋.
    function lpValueDown(Valuation memory at, Redemption memory redemption) internal pure returns (Token1) {
        return at.vaultValue.proRataDown(redemption.lpSharesBefore, redemption.totalSupply);
    }

    /// @notice H = lpValue − hodlValue: P&L vs HODL for the whole account (spec §2.5), signed.
    function pnlVsHodl(Token1 lpValue, Token1 hodlValue) internal pure returns (int256) {
        return lpValue.signedSub(hodlValue);
    }

    // ------------------------------------------------------------------ the fee

    /// @notice Performance fee for redeeming `redeemed` of `lpSharesBefore` (spec §2.5), token1:
    ///             fee = (E' > 0 && H > dust) ? ⌊⌊min(E', H) · redeemed / lpSharesBefore⌋ · perfBps / 10⁴⌋ : 0
    ///         Both divisions round DOWN (LP-favouring). The caller passes E' = `excessOverHurdle`.
    /// @param signedExcessOverHurdle E', signed (`excessOverHurdle`)
    /// @param signedPnlVsHodl H, signed (`pnlVsHodl`)
    /// @param dust H at or below this pays 0 (hodlValue / H_DUST_DIVISOR)
    function performanceFee(
        int256 signedExcessOverHurdle,
        int256 signedPnlVsHodl,
        Token1 dust,
        uint16 perfBps,
        Shares redeemed,
        Shares lpSharesBefore
    ) internal pure returns (Token1 fee) {
        if (signedExcessOverHurdle <= 0 || signedPnlVsHodl <= 0) return Token1.wrap(0);
        // casting to 'uint256' is safe because both are positive here (checked above)
        // forge-lint: disable-next-line(unsafe-typecast)
        Token1 positiveExcessOverHurdle = Token1.wrap(uint256(signedExcessOverHurdle)); // E'
        // casting to 'uint256' is safe because both are positive here (checked above)
        // forge-lint: disable-next-line(unsafe-typecast)
        Token1 positivePnlVsHodl = Token1.wrap(uint256(signedPnlVsHodl)); // H
        if (positivePnlVsHodl <= dust) return Token1.wrap(0);
        // min(E', H), whole account
        Token1 feeBase = positiveExcessOverHurdle < positivePnlVsHodl ? positiveExcessOverHurdle : positivePnlVsHodl;
        Token1 feeBaseRedeemed = feeBase.proRataDown(redeemed, lpSharesBefore); // down
        fee = feeBaseRedeemed.mulDivDown(perfBps, BPS); // down
    }

    /// @notice The exit fee at one valuation:
    ///             hodlValue = hodlValueUp(principal, at.sqrtPrice)
    ///             H         = lpValueDown(at, redemption) − hodlValue
    ///             E'        = excessOverHurdle(pnl, hurdleCarry)
    ///             fee       = performanceFee(E', H, ⌊hodlValue / 1e6⌋, ...)
    ///         Returns the fee, E' (after the carry) and H. The quote reports E', not the pre-carry excess:
    ///         the reported number is the one the fee is the min of.
    function quote(
        PnlSinceEntry memory pnl,
        Token1 hurdleCarry,
        Principal memory principal,
        Valuation memory at,
        Redemption memory redemption,
        uint16 perfBps
    ) internal pure returns (ExitQuote memory exitQuote) {
        Token1 hodlValue = hodlValueUp(principal, at.sqrtPrice);
        Token1 dust = Token1.wrap(hodlValue.raw() / H_DUST_DIVISOR); // ⌊hodlValue / 1e6⌋
        exitQuote.pnlVsHodl = pnlVsHodl(lpValueDown(at, redemption), hodlValue);
        exitQuote.excessOverHurdle = excessOverHurdle(pnl, hurdleCarry);
        exitQuote.fee = performanceFee(
            exitQuote.excessOverHurdle,
            exitQuote.pnlVsHodl,
            dust,
            perfBps,
            redemption.redeemed,
            redemption.lpSharesBefore
        );
    }

    /// @notice The quote with the larger fee; `atHatQuote` on a tie. The emergency exit charges
    ///         higherFee(quote at P̂, quote at live price), so it is never cheaper than the guarded exit and
    ///         equals it at p = P̂.
    function higherFee(ExitQuote memory atHatQuote, ExitQuote memory atLiveQuote)
        internal
        pure
        returns (ExitQuote memory)
    {
        return atLiveQuote.fee > atHatQuote.fee ? atLiveQuote : atHatQuote;
    }
}
