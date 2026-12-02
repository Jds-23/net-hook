// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "v4-core/src/libraries/FixedPoint128.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";

import {NetHook} from "../../src/NetHook.sol";
import {LvrMath} from "../../src/libraries/LvrMath.sol";
import {NetMath} from "../../src/libraries/NetMath.sol";

/// @title NetRef: test-only reference model of one LP's account (spec §2.4–2.6)
/// @notice Computes net_c, net_f, H and the exit fee for an LP holding liquidity `l` on [lo, hi) from the
///         pool's public state and the hook's public meter views only: v4 `feeGrowthInside`, hook
///         `lvrGrowthInside`, benchmark index (`phiGNow` + Λ_G), P̂ and the EWMA rate (`closeState`), the
///         meter (`getMeter`) and `minHold`. It never reads NetVault, so NetVault can be tested against it.
/// @dev Same booking rules as the vault and phase-2 hook: the account is crystallised into segments at
///      every `checkpoint`, each segment valued at the P̂ of its checkpoint. Callers checkpoint whenever the
///      system under test collects fees (a vault sync), so both value the same fees at the same P̂.
///      Top-ups and partial exits (#22): liquidity, principal, ℓ_f and the short-hold L·seconds are
///      accumulators. A second `deposit` merges the new lot into the account (`_merge`: weighted-average
///      entry, benchmark hurdle crystallised into hwmCarry) and `scale` keeps a fraction (partial exit).
///      The merge is per unit of liquidity here, independent of NetVault's per-share indices.
library NetRef {
    using StateLibrary for IPoolManager;

    struct Ctx {
        IPoolManager manager;
        NetHook hook;
        PoolId id;
        uint16 perfBps;
    }

    struct Lp {
        int24 lo;
        int24 hi;
        uint32 entryTs; // 0 = no account
        uint128 l; // the LP's liquidity on [lo, hi)
        uint128 lF; // benchmark full-range liquidity ℓ_f
        uint256 x0Dep; // principal, for the HODL cap
        uint256 y0Dep;
        uint256 hwmCarry;
        // snapshots at the last checkpoint
        uint256 fee0InSnap;
        uint256 fee1InSnap;
        uint256 lvrInSnap;
        uint64 secInSnap;
        uint256 phiFeeSnap; // Φ_G + Λ_G
        uint256 lvrGlobalSnap; // Λ_G
        // crystallised since entry (token1)
        uint256 vaultFeesAcc;
        uint256 vaultLvrAcc;
        uint256 vaultLsecAcc; // Σ l·seconds inside (short-hold rule)
        uint256 benchmarkFeesAcc;
        uint256 benchmarkLvrAcc;
    }

    /// @dev Spec net_c = vaultFees − vaultLvr; net_f = benchmarkFees − benchmarkLvr.
    struct PnlSinceEntry {
        uint256 vaultFees;
        uint256 vaultLvr; // realised + stub, or expected (short hold)
        uint256 benchmarkFees;
        uint256 benchmarkLvr;
    }

    /// @dev Growth values now, read from v4 and the hook.
    struct Obs {
        uint256 fee0In;
        uint256 fee1In;
        uint256 lvrIn;
        uint64 secIn;
        uint256 phiFee;
        uint256 lvrGlobal;
        uint160 s;
    }

    function observe(Ctx memory c, int24 lo, int24 hi) internal view returns (Obs memory o) {
        (o.fee0In, o.fee1In) = c.manager.getFeeGrowthInside(c.id, lo, hi);
        (o.lvrIn, o.secIn) = c.hook.lvrGrowthInside(c.id, lo, hi);
        (o.lvrGlobal,) = c.hook.growth(c.id);
        unchecked {
            o.phiFee = c.hook.phiGNow(c.id) + o.lvrGlobal;
        }
        (o.s,) = c.hook.closeState(c.id);
    }

    // ---------------------------------------------------------------- mutations

    /// @notice Add `dl` liquidity on [lo, hi) bought with principal (x0, y0); grows ℓ_f by V/(2√P̂).
    function deposit(Lp storage p, Ctx memory c, int24 lo, int24 hi, uint128 dl, uint256 x0, uint256 y0) internal {
        if (p.entryTs == 0) {
            p.entryTs = uint32(block.timestamp);
            p.lo = lo;
            p.hi = hi;
            _snap(p, observe(c, lo, hi));
        } else {
            require(p.lo == lo && p.hi == hi, "NetRef: one range");
            _merge(p, c);
        }
        uint160 s = _s(c);
        p.l += dl;
        p.x0Dep += x0;
        p.y0Dep += y0;
        p.lF += NetMath.fullRangeLiquidity(NetMath.value0(x0, s, true) + y0, s);
    }

    /// @notice Merge a top-up into the account, before the new lot's liquidity, principal and ℓ_f are added.
    /// @dev Weighted-average entry: the merged snapshots are the liquidity-weighted mean
    ///      (l·snap_old + dl·now)/(l + dl). Crystallising the old lot's open segment at its own l first makes
    ///      snap_old = now, so that mean is exactly `now` (no blend rounding). The benchmark hurdle
    ///      max(net_f, 0) is nonlinear, so it is crystallised into the carry, unless the account is still
    ///      inside the minimum hold (the short-hold rule books the benchmark over the whole hold):
    ///          hwmCarry += max(benchmarkFeesAcc − benchmarkLvrAcc, 0);  benchmarkFeesAcc = benchmarkLvrAcc = 0
    ///      Then E' = excess − hwmCarry is additive across the merge.
    function _merge(Lp storage p, Ctx memory c) private {
        checkpoint(p, c);
        NetHook.Meter memory mt = c.hook.getMeter(c.id);
        if (mt.lastTs - uint256(p.entryTs) < c.hook.minHold(mt.window)) return;
        if (p.benchmarkFeesAcc > p.benchmarkLvrAcc) p.hwmCarry += p.benchmarkFeesAcc - p.benchmarkLvrAcc;
        p.benchmarkFeesAcc = 0;
        p.benchmarkLvrAcc = 0;
    }

    /// @notice Partial exit of `keep` of `all`: crystallise, then keep that fraction (see `scale`).
    function exitPart(Lp storage p, Ctx memory c, uint256 keep, uint256 all) internal {
        checkpoint(p, c);
        scale(p, keep, all);
        if (keep == 0) p.entryTs = 0; // closed: a later deposit opens a fresh account
    }

    /// @notice Crystallise the open segment at the current liquidity, at the current P̂.
    function checkpoint(Lp storage p, Ctx memory c) internal {
        Lp memory m = p;
        Obs memory o = observe(c, m.lo, m.hi);
        _accrue(m, o);
        p.vaultFeesAcc = m.vaultFeesAcc;
        p.vaultLvrAcc = m.vaultLvrAcc;
        p.vaultLsecAcc = m.vaultLsecAcc;
        p.benchmarkFeesAcc = m.benchmarkFeesAcc;
        p.benchmarkLvrAcc = m.benchmarkLvrAcc;
        _snap(p, o);
    }

    /// @notice Keep fraction keep/all of the (checkpointed) account, LP-favouring rounding. Partial exit.
    function scale(Lp storage p, uint256 keep, uint256 all) internal {
        p.l = uint128(FullMath.mulDiv(p.l, keep, all));
        p.vaultFeesAcc = FullMath.mulDiv(p.vaultFeesAcc, keep, all);
        p.vaultLvrAcc = FullMath.mulDivRoundingUp(p.vaultLvrAcc, keep, all);
        p.vaultLsecAcc = FullMath.mulDivRoundingUp(p.vaultLsecAcc, keep, all);
        p.benchmarkFeesAcc = FullMath.mulDivRoundingUp(p.benchmarkFeesAcc, keep, all);
        p.benchmarkLvrAcc = FullMath.mulDivRoundingUp(p.benchmarkLvrAcc, keep, all);
        p.hwmCarry = FullMath.mulDivRoundingUp(p.hwmCarry, keep, all);
        p.x0Dep = FullMath.mulDivRoundingUp(p.x0Dep, keep, all);
        p.y0Dep = FullMath.mulDivRoundingUp(p.y0Dep, keep, all);
        p.lF = uint128(FullMath.mulDivRoundingUp(p.lF, keep, all));
    }

    // ---------------------------------------------------------------- views

    /// @notice P&L since entry if the LP exited now, at the meter's last touch. The open segment is
    ///         valued at the current P̂ (what a checkpoint now would book).
    function pnlSinceEntry(Lp storage p, Ctx memory c) internal view returns (PnlSinceEntry memory t) {
        Lp memory m = p;
        if (m.entryTs == 0) return t;
        Obs memory o = observe(c, m.lo, m.hi);
        _accrue(m, o);
        t.vaultFees = m.vaultFeesAcc;
        t.benchmarkFees = m.benchmarkFeesAcc;

        NetHook.Meter memory mt = c.hook.getMeter(c.id);
        (, uint96 rate) = c.hook.closeState(c.id);
        uint256 W = mt.window;
        uint256 tau = mt.lastTs - uint256(mt.windowId) * W;
        uint256 hold = mt.lastTs - uint256(m.entryTs);
        int24 cur = LvrMath.floorTick(mt.lastMeanQ8);
        bool inRange = m.l > 0 && m.lo <= cur && cur < m.hi;

        if (hold < c.hook.minHold(W)) {
            // spec §2.6 short hold: expected LVR over the L·seconds inside (closed windows since entry,
            // plus the open span W/2 + τ if in range), capped at L·hold; benchmark over the whole hold.
            uint256 ls = m.vaultLsecAcc;
            if (inRange) ls += uint256(m.l) * (tau + W / 2);
            if (ls > uint256(m.l) * hold) ls = uint256(m.l) * hold;
            t.vaultLvr = FullMath.mulDivRoundingUp(ls, NetMath.expectedPerL(rate, 1, o.s), FixedPoint128.Q128);
            t.benchmarkLvr = FullMath.mulDivRoundingUp(m.lF, NetMath.expectedPerL(rate, hold, o.s), FixedPoint128.Q128);
        } else {
            uint256 stub = NetMath.stubPerL(mt.lastTick, mt.lastMeanQ8, tau, W, rate, o.s);
            t.vaultLvr = m.vaultLvrAcc + (inRange ? FullMath.mulDivRoundingUp(m.l, stub, FixedPoint128.Q128) : 0);
            t.benchmarkLvr = m.benchmarkLvrAcc + FullMath.mulDivRoundingUp(m.lF, stub, FixedPoint128.Q128);
        }
    }

    /// @notice net_c = fees − LVR, net_f = benchmark fees − LVR (token1).
    function net(Lp storage p, Ctx memory c) internal view returns (int256 netVault, int256 netBenchmark) {
        PnlSinceEntry memory t = pnlSinceEntry(p, c);
        netVault = int256(t.vaultFees) - int256(t.vaultLvr);
        netBenchmark = int256(t.benchmarkFees) - int256(t.benchmarkLvr);
    }

    /// @notice H = value of the LP's position at P̂ + fees earned − principal at P̂ (P&L vs HODL).
    function hodlPnl(Lp storage p, Ctx memory c) internal view returns (int256 h) {
        PnlSinceEntry memory t = pnlSinceEntry(p, c);
        h = _h(p, t, _s(c));
    }

    /// @notice Exit fee for withdrawing `lRem` of the LP's liquidity now: PERF·min(φ·E', φ·H), token1,
    ///         before the split over withdrawn tokens.
    function exitFee(Lp storage p, Ctx memory c, uint128 lRem)
        internal
        view
        returns (uint256 fee, int256 excess, int256 h)
    {
        PnlSinceEntry memory t = pnlSinceEntry(p, c);
        int256 netBenchmark = int256(t.benchmarkFees) - int256(t.benchmarkLvr);
        excess = int256(t.vaultFees) - int256(t.vaultLvr) - (netBenchmark > 0 ? netBenchmark : int256(0)); // hurdle
        uint160 s = _s(c);
        h = _h(p, t, s);
        uint256 dep = NetMath.value0(p.x0Dep, s, true) + p.y0Dep;
        fee = NetMath.perfFee(excess, h, p.hwmCarry, c.perfBps, lRem, p.l, dep / c.hook.H_DUST_DIV());
    }

    // ---------------------------------------------------------------- internals

    function _s(Ctx memory c) private view returns (uint160 s) {
        (s,) = c.hook.closeState(c.id);
    }

    function _h(Lp storage p, PnlSinceEntry memory t, uint160 s) private view returns (int256) {
        uint256 dep = NetMath.value0(p.x0Dep, s, true) + p.y0Dep;
        return int256(NetMath.positionValue(p.l, p.lo, p.hi, s) + t.vaultFees) - int256(dep);
    }

    /// @dev Add the open segment (snapshots → o) at liquidity m.l and ℓ_f to m's accumulators.
    function _accrue(Lp memory m, Obs memory o) private pure {
        unchecked {
            uint256 f0 = FullMath.mulDiv(o.fee0In - m.fee0InSnap, m.l, FixedPoint128.Q128);
            uint256 f1 = FullMath.mulDiv(o.fee1In - m.fee1InSnap, m.l, FixedPoint128.Q128);
            m.vaultFeesAcc += NetMath.value0(f0, o.s, false) + f1;
            m.vaultLvrAcc += FullMath.mulDivRoundingUp(m.l, o.lvrIn - m.lvrInSnap, FixedPoint128.Q128);
            m.vaultLsecAcc += uint256(m.l) * uint64(o.secIn - m.secInSnap);
            m.benchmarkFeesAcc += FullMath.mulDivRoundingUp(m.lF, o.phiFee - m.phiFeeSnap, FixedPoint128.Q128);
            m.benchmarkLvrAcc += FullMath.mulDivRoundingUp(m.lF, o.lvrGlobal - m.lvrGlobalSnap, FixedPoint128.Q128);
        }
    }

    function _snap(Lp storage p, Obs memory o) private {
        p.fee0InSnap = o.fee0In;
        p.fee1InSnap = o.fee1In;
        p.lvrInSnap = o.lvrIn;
        p.secInSnap = o.secIn;
        p.phiFeeSnap = o.phiFee;
        p.lvrGlobalSnap = o.lvrGlobal;
    }
}
