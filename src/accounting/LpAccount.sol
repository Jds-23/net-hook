// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Token1, GrowthX128, SqrtPriceX96, Shares} from "../types/Units.sol";

// ====================================================================== account layout (spec §2.5)

/// @notice What the LP paid in, in raw tokens: the HODL basis of H (spec §2.5 `x0Dep`, `y0Dep`).
struct Principal {
    uint256 token0;
    uint256 token1;
}

/// @notice The curator side of one LP account (spec net_c): the LP's part of the vault's own range.
/// @dev Snapshots are the vault's per-share indices at the last checkpoint; totals are crystallised since
///      entry. Linear in shares, so a checkpoint at the LP's shares books it exactly.
struct VaultSide {
    GrowthX128 feesPerShareSnapshot; // NetVault idx.fee: fees collected, valued at P̂ when collected
    GrowthX128 lvrPerShareSnapshot; // idx.lvr: realised LVR on the vault's range
    uint256 liquiditySecondsPerShareX64Snapshot; // idx.lsec: L·seconds inside the range per share, X64, wraps
    GrowthX128 rebalanceCostPerShareSnapshot; // idx.cost: rebalance swap cost at P̂
    Token1 fees; // vault fees since entry (rounded down)
    Token1 lvr; // realised vault LVR since entry (rounded up)
    uint256 liquiditySeconds; // L·seconds inside the range since entry, unscaled (rounded up; §2.6)
    Token1 rebalanceCost; // rebalance cost since entry (rounded up)
}

/// @notice The benchmark side of one LP account (spec net_f): a passive full-range position of liquidity
///         ℓ_f, sized at each deposit to the deposit's value at P̂.
struct BenchmarkSide {
    uint128 liquidity; // ℓ_f
    GrowthX128 feeIndexSnapshot; // Φ_G + Λ_G (fee part of the benchmark index) at the last checkpoint
    GrowthX128 lvrIndexSnapshot; // Λ_G (hook lvrGrowthGlobal) at the last checkpoint
    Token1 fees; // benchmark fees since entry or since the last top-up merge (rounded up)
    Token1 lvr; // benchmark LVR since entry or since the last top-up merge (rounded up)
}

/// @notice One LP's account in a NetVault (spec §2.5: "per LP account, never per position").
/// @dev 17 storage slots: nested structs start a new slot, so `entryTimestamp` no longer packs with ℓ_f
///      (the old `Lp` took 16). `entryTimestamp == 0` means no account.
struct AccountState {
    uint32 entryTimestamp; // first deposit; kept across top-ups; drives the short-hold rule (§2.6)
    Principal principal;
    VaultSide vault;
    BenchmarkSide benchmark;
    Token1 hurdleCarry; // benchmark hurdle max(net_f, 0) crystallised at top-ups, subtracted from E' (was hwmCarry)
}

// ====================================================================== index readings

/// @notice The NetVault per-share indices (`NetVault.idx`), as booked or as a sync now would book them.
struct VaultIndices {
    GrowthX128 feesPerShare;
    GrowthX128 lvrPerShare;
    uint256 liquiditySecondsPerShareX64; // L·seconds per share, X64, wraps mod 2^256
    GrowthX128 rebalanceCostPerShare;
}

/// @notice The hook's benchmark indices now, per unit of full-range liquidity.
struct BenchmarkIndices {
    GrowthX128 feeIndex; // Φ_G + Λ_G = hook.phiGNow + lvrGrowthGlobal: Φ_G is fees − Λ_G, so this is fees only
    GrowthX128 lvrIndex; // Λ_G = hook lvrGrowthGlobal
}

/// @notice An account's totals including the open segment since its last checkpoint (what a checkpoint
///         now would store). Same fields as the totals of `VaultSide` and `BenchmarkSide`.
struct Accruals {
    Token1 vaultFees;
    Token1 vaultLvr;
    uint256 vaultLiquiditySeconds;
    Token1 rebalanceCost;
    Token1 benchmarkFees;
    Token1 benchmarkLvr;
}

/// @title LpAccount
/// @notice Named steps on one LP account in storage: open, checkpoint, top-up merge, add principal, keep a
///         fraction (partial exit), close. Pure bookkeeping: callers read the indices (vault and hook) and
///         pass them in, so every step is testable without a pool. Spec §2.5; rules unchanged from the old
///         `NetAccountant._checkpoint/_merge/_scale`.
/// @dev Rounding everywhere favours the LP (a lower exit fee): curator fees round DOWN; curator LVR,
///      L·seconds, rebalance cost, benchmark fees and LVR, ℓ_f, principal and the carry round UP.
///      Gas rule: each step writes every slot AT MOST ONCE. Intermediate values (accruals, the zeroed
///      benchmark after a merge, the scaled totals of a partial exit) are computed in an `Accruals` memory
///      struct and committed by one `crystallise`. Writing a total and then overwriting it (e.g. 0 → x → 0)
///      costs a 20k SSTORE for nothing: a naive "checkpoint, then zero" top-up measured +43.7k gas.
library LpAccount {
    error NotImplemented();

    uint256 internal constant Q64 = 1 << 64;

    /// @notice Whether the account is open (has an entry timestamp).
    function isOpen(AccountState storage account) internal view returns (bool) {
        return account.entryTimestamp != 0;
    }

    /// @notice Open an empty account now: entryTimestamp = block.timestamp, snapshots = the indices now,
    ///         every total zero. Replaces the `entryTs == 0` branch of the old `onDeposit`.
    /// @dev Equivalent to a checkpoint at 0 shares and ℓ_f = 0 (books nothing, moves the snapshots).
    function open(AccountState storage account, VaultIndices memory vaultNow, BenchmarkIndices memory benchmarkNow)
        internal
    {
        account;
        vaultNow;
        benchmarkNow;
        revert NotImplemented();
    }

    /// @notice The account's totals if it were checkpointed now at `lpShares` shares; writes nothing.
    /// @dev Spec §2.5 per-LP accrual. With Δ = index now − snapshot (wrapping):
    ///          vaultFees             += ⌊lpShares · ΔfeesPerShare / 2^128⌋
    ///          vaultLvr              += ⌈lpShares · ΔlvrPerShare / 2^128⌉
    ///          vaultLiquiditySeconds += ⌈lpShares · ΔliquiditySecondsPerShareX64 / 2^64⌉
    ///          rebalanceCost         += ⌈lpShares · ΔrebalanceCostPerShare / 2^128⌉
    ///          benchmarkFees         += ⌈ℓ_f · ΔfeeIndex / 2^128⌉        (Φ_G + Λ_G)
    ///          benchmarkLvr          += ⌈ℓ_f · ΔlvrIndex / 2^128⌉        (Λ_G)
    ///      Replaces the arithmetic of the old `_checkpoint`. Used by the views (previews) and by the exit,
    ///      which prices the fee (once or twice) before it writes.
    function accruedSince(
        AccountState storage account,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares lpShares
    ) internal view returns (Accruals memory accrued) {
        account;
        vaultNow;
        benchmarkNow;
        lpShares;
        accrued;
        revert NotImplemented();
    }

    /// @notice Store `accrued` as the account's totals and move its snapshots to the indices it was
    ///         computed at. `accrued` must come from `accruedSince` with the same indices.
    function crystallise(
        AccountState storage account,
        Accruals memory accrued,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow
    ) internal {
        account;
        accrued;
        vaultNow;
        benchmarkNow;
        revert NotImplemented();
    }

    /// @notice Checkpoint at `lpShares`: `crystallise(accruedSince(...))`. Replaces the old `_checkpoint`.
    function checkpoint(
        AccountState storage account,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares lpShares
    ) internal {
        account;
        vaultNow;
        benchmarkNow;
        lpShares;
        revert NotImplemented();
    }

    /// @notice Merge a top-up into an open account (spec §2.5 "Top-up", #22), before the new lot's
    ///         principal and ℓ_f are added. Replaces the old `_merge`.
    /// @dev 1. accrued = accruedSince(.., sharesBeforeTopUp) (checkpointing at the old shares and moving every
    ///         snapshot to now IS the share-weighted mean entry, Σ sᵢ·snapᵢ / Σ sᵢ, without blend rounding);
    ///      2. if `crystalliseHurdle` (hold ≥ MIN_HOLD, decided by the caller from the meter), in memory:
    ///             hurdleCarry += max(accrued.benchmarkFees − accrued.benchmarkLvr, 0)
    ///             accrued.benchmarkFees = accrued.benchmarkLvr = 0
    ///         Exact: both benchmark totals are already rounded up. Inside the minimum hold the short-hold
    ///         rule books the benchmark over the whole hold, so it stays one segment (no crystallisation);
    ///      3. crystallise(accrued) — one write per slot.
    ///      Keeps E' = excess − hurdleCarry additive across the merge. entryTimestamp is kept.
    function mergeTopUp(
        AccountState storage account,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares sharesBeforeTopUp,
        bool crystalliseHurdle
    ) internal {
        account;
        vaultNow;
        benchmarkNow;
        sharesBeforeTopUp;
        crystalliseHurdle;
        revert NotImplemented();
    }

    /// @notice Add a deposit's principal and grow the benchmark by its value at P̂ (spec §2.5 "Deposit"):
    ///             principal += (amount0, amount1)
    ///             ℓ_f       += benchmarkLiquidityUp(⌈amount0 · P̂⌉ + amount1, √P̂)
    ///         Returns the account's new ℓ_f. Replaces the tail of the old `onDeposit`.
    function addPrincipal(AccountState storage account, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat)
        internal
        returns (uint128 benchmarkLiquidity)
    {
        account;
        amount0;
        amount1;
        sqrtPriceHat;
        benchmarkLiquidity;
        revert NotImplemented();
    }

    /// @notice Partial exit (spec §2.5 "HWM carry across partial withdrawals"): crystallise the account at
    ///         `sharesBefore` and keep `keptShares` / `sharesBefore` of every amount, so the remaining shares
    ///         keep their part of any deficit. Replaces the old `_checkpoint` + `_scale` of a partial exit.
    /// @param accruedAtSharesBefore `accruedSince(account, vaultNow, benchmarkNow, sharesBefore)`, already
    ///        computed by the exit to price the fee
    /// @dev x' = x · kept / before, rounded: vault fees DOWN; vault LVR, L·seconds, rebalance cost,
    ///      benchmark fees and LVR, hurdleCarry, principal.token0/1 and ℓ_f UP. The accruals are scaled in
    ///      memory and committed by one `crystallise` (snapshots move to now); entryTimestamp is unchanged.
    function keepFraction(
        AccountState storage account,
        Accruals memory accruedAtSharesBefore,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares keptShares,
        Shares sharesBefore
    ) internal {
        account;
        accruedAtSharesBefore;
        vaultNow;
        benchmarkNow;
        keptShares;
        sharesBefore;
        revert NotImplemented();
    }

    /// @notice Delete the account (full exit). A later deposit opens a fresh one.
    /// @dev `delete` does not apply to a user-defined value type: zero `hurdleCarry` (and any other UDVT
    ///      field outside a nested struct) with `Token1.wrap(0)`. Nested structs can be deleted whole.
    function close(AccountState storage account) internal {
        account;
        revert NotImplemented();
    }

    /// @notice Full-range liquidity worth `value` at √P̂: ℓ = ⌈value · 2^96 / (2·√P̂)⌉, saturating at
    ///         type(uint128).max. Rounded up: a bigger benchmark is a higher hurdle (LP-favouring).
    ///         Replaces `NetMath.fullRangeLiquidity` for the accountant (same formula, same result).
    function benchmarkLiquidityUp(Token1 value, SqrtPriceX96 sqrtPriceHat)
        internal
        pure
        returns (uint128 benchmarkLiquidity)
    {
        value;
        sqrtPriceHat;
        benchmarkLiquidity;
        revert NotImplemented();
    }
}
