// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "v4-core/src/libraries/FullMath.sol";

import {Token1, GrowthX128, SqrtPriceX96, Shares, ProRata} from "../types/Units.sol";
import {VaultIndices} from "../libraries/VaultIdx.sol";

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
// (`VaultIndices`, the vault's per-share indices, is declared with its update rule in `VaultIdx`.)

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
/// @dev Rounding in every step here favours the LP (a lower exit fee): curator fees round DOWN; curator LVR,
///      L·seconds, rebalance cost, benchmark fees and LVR, ℓ_f, principal and the carry round UP. The two
///      exceptions, both curator-favouring by < 1 unit and kept from main, are at exit: the LP's liquidity
///      ⌊L · lpShares / totalSupply⌋ (`NetAccountant._lpLiquidity`) and the short-hold open span τ + ⌊W/2⌋
///      (`ExitFee.pnlShortHold`).
///      Gas rule: each step writes every slot AT MOST ONCE. Intermediate values (accruals, the zeroed
///      benchmark after a merge, the scaled totals of a partial exit) are computed in an `Accruals` memory
///      struct and committed by one `crystallise`. Writing a total and then overwriting it (e.g. 0 → x → 0)
///      costs a 20k SSTORE for nothing: a naive "checkpoint, then zero" top-up measured +43.7k gas.
library LpAccount {
    uint256 internal constant Q64 = 1 << 64;
    uint256 internal constant Q96 = 1 << 96;

    /// @notice Whether the account is open (has an entry timestamp).
    function isOpen(AccountState storage account) internal view returns (bool) {
        return account.entryTimestamp != 0;
    }

    /// @notice Open an account now: writes entryTimestamp = block.timestamp and the snapshots = the indices
    ///         now. Replaces the `entryTs == 0` branch of the old `onDeposit`.
    /// @dev Precondition: the account is closed or never existed (`!isOpen`), so every field is zero (`close`
    ///      deletes the whole struct). Totals, principal, ℓ_f and the carry are not written: they stay zero.
    ///      Equivalent to a checkpoint at 0 shares and ℓ_f = 0 (books nothing, moves the snapshots).
    function open(AccountState storage account, VaultIndices memory vaultNow, BenchmarkIndices memory benchmarkNow)
        internal
    {
        // casting to 'uint32' is safe because block.timestamp < 2^32 until the year 2106
        // forge-lint: disable-next-line(unsafe-typecast)
        account.entryTimestamp = uint32(block.timestamp);
        _moveSnapshots(account, vaultNow, benchmarkNow);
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
        VaultSide storage vault = account.vault;
        BenchmarkSide storage benchmark = account.benchmark;
        uint256 shares = lpShares.raw();
        uint128 benchmarkLiquidity = benchmark.liquidity; // ℓ_f

        accrued.vaultFees = vault.fees + (vaultNow.feesPerShare - vault.feesPerShareSnapshot).mulDown(shares);
        accrued.vaultLvr = vault.lvr + (vaultNow.lvrPerShare - vault.lvrPerShareSnapshot).mulUp(shares);
        accrued.vaultLiquiditySeconds = vault.liquiditySeconds
            + _liquiditySecondsUp(
                vaultNow.liquiditySecondsPerShareX64, vault.liquiditySecondsPerShareX64Snapshot, shares
            );
        accrued.rebalanceCost =
            vault.rebalanceCost + (vaultNow.rebalanceCostPerShare - vault.rebalanceCostPerShareSnapshot).mulUp(shares);

        accrued.benchmarkFees =
            benchmark.fees + (benchmarkNow.feeIndex - benchmark.feeIndexSnapshot).mulUp(benchmarkLiquidity);
        accrued.benchmarkLvr =
            benchmark.lvr + (benchmarkNow.lvrIndex - benchmark.lvrIndexSnapshot).mulUp(benchmarkLiquidity);
    }

    /// @notice Store `accrued` as the account's totals and move its snapshots to the indices it was
    ///         computed at. `accrued` must come from `accruedSince` with the same indices.
    function crystallise(
        AccountState storage account,
        Accruals memory accrued,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow
    ) internal {
        account.vault.fees = accrued.vaultFees;
        account.vault.lvr = accrued.vaultLvr;
        account.vault.liquiditySeconds = accrued.vaultLiquiditySeconds;
        account.vault.rebalanceCost = accrued.rebalanceCost;
        account.benchmark.fees = accrued.benchmarkFees;
        account.benchmark.lvr = accrued.benchmarkLvr;
        _moveSnapshots(account, vaultNow, benchmarkNow);
    }

    /// @notice Checkpoint at `lpShares`: `crystallise(accruedSince(...))`. Replaces the old `_checkpoint`.
    function checkpoint(
        AccountState storage account,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow,
        Shares lpShares
    ) internal {
        Accruals memory accrued = accruedSince(account, vaultNow, benchmarkNow, lpShares);
        crystallise(account, accrued, vaultNow, benchmarkNow);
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
        Accruals memory accrued = accruedSince(account, vaultNow, benchmarkNow, sharesBeforeTopUp);
        if (crystalliseHurdle) {
            // max(net_f, 0) of the old lot becomes a fixed hurdle; the benchmark restarts from zero.
            if (accrued.benchmarkFees > accrued.benchmarkLvr) {
                account.hurdleCarry = account.hurdleCarry + (accrued.benchmarkFees - accrued.benchmarkLvr);
            }
            accrued.benchmarkFees = Token1.wrap(0);
            accrued.benchmarkLvr = Token1.wrap(0);
        }
        crystallise(account, accrued, vaultNow, benchmarkNow);
    }

    /// @notice Add a deposit's principal and grow the benchmark by its value at P̂ (spec §2.5 "Deposit"):
    ///             principal += (amount0, amount1)
    ///             ℓ_f       += benchmarkLiquidityUp(⌈amount0 · P̂⌉ + amount1, √P̂)
    ///         Returns the account's new ℓ_f. Replaces the tail of the old `onDeposit`.
    function addPrincipal(AccountState storage account, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat)
        internal
        returns (uint128 benchmarkLiquidity)
    {
        account.principal.token0 += amount0;
        account.principal.token1 += amount1;
        // Value rounded up: a bigger benchmark is a higher hurdle (LP-favouring).
        Token1 depositValue = sqrtPriceHat.valueToken0Up(amount0) + Token1.wrap(amount1);
        benchmarkLiquidity = account.benchmark.liquidity + benchmarkLiquidityUp(depositValue, sqrtPriceHat);
        account.benchmark.liquidity = benchmarkLiquidity;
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
        Accruals memory kept = _keptPart(accruedAtSharesBefore, keptShares, sharesBefore);
        crystallise(account, kept, vaultNow, benchmarkNow);

        account.hurdleCarry = account.hurdleCarry.proRataUp(keptShares, sharesBefore);
        account.principal.token0 = ProRata.up(account.principal.token0, keptShares, sharesBefore);
        account.principal.token1 = ProRata.up(account.principal.token1, keptShares, sharesBefore);
        // casting to 'uint128' is safe because keptShares ≤ sharesBefore, so the result is at most the old ℓ_f
        // forge-lint: disable-next-line(unsafe-typecast)
        account.benchmark.liquidity = uint128(ProRata.up(account.benchmark.liquidity, keptShares, sharesBefore));
    }

    /// @notice Delete the account (full exit). A later deposit opens a fresh one.
    /// @dev `delete` does not apply to a user-defined value type: zero `hurdleCarry` (and any other UDVT
    ///      field outside a nested struct) with `Token1.wrap(0)`. Nested structs can be deleted whole.
    function close(AccountState storage account) internal {
        delete account.entryTimestamp;
        delete account.principal;
        delete account.vault;
        delete account.benchmark;
        account.hurdleCarry = Token1.wrap(0);
    }

    /// @notice Full-range liquidity worth `value` at √P̂: ℓ = ⌈value · 2^96 / (2·√P̂)⌉, saturating at
    ///         type(uint128).max. Rounded up: a bigger benchmark is a higher hurdle (LP-favouring).
    ///         Replaces `NetMath.fullRangeLiquidity` for the accountant (same formula, same result).
    function benchmarkLiquidityUp(Token1 value, SqrtPriceX96 sqrtPriceHat)
        internal
        pure
        returns (uint128 benchmarkLiquidity)
    {
        uint256 liquidityUp = FullMath.mulDivRoundingUp(value.raw(), Q96, 2 * uint256(sqrtPriceHat.raw()));
        if (liquidityUp > type(uint128).max) return type(uint128).max;
        // casting to 'uint128' is safe because the saturating branch above handles larger values
        // forge-lint: disable-next-line(unsafe-typecast)
        benchmarkLiquidity = uint128(liquidityUp);
    }

    // ------------------------------------------------------------------ private

    /// @dev ⌈lpShares · (now − snapshot) / 2^64⌉: L·seconds since the snapshot, unscaled, rounded up (spec §2.6).
    function _liquiditySecondsUp(uint256 perShareNowX64, uint256 perShareSnapshotX64, uint256 lpShares)
        private
        pure
        returns (uint256)
    {
        uint256 growthX64;
        // Intended wrap: the L·seconds index wraps mod 2^256 like a v4 growth index; only differences count.
        unchecked {
            growthX64 = perShareNowX64 - perShareSnapshotX64;
        }
        return FullMath.mulDivRoundingUp(lpShares, growthX64, Q64);
    }

    /// @dev kept/before of each total, into a new struct (the caller's `accrued` is left as it was).
    ///      Vault fees ⌊ ⌋, everything else ⌈ ⌉: the remaining shares keep the LP-favouring side of the dust.
    function _keptPart(Accruals memory accrued, Shares keptShares, Shares sharesBefore)
        private
        pure
        returns (Accruals memory kept)
    {
        kept.vaultFees = accrued.vaultFees.proRataDown(keptShares, sharesBefore);
        kept.vaultLvr = accrued.vaultLvr.proRataUp(keptShares, sharesBefore);
        kept.vaultLiquiditySeconds = ProRata.up(accrued.vaultLiquiditySeconds, keptShares, sharesBefore);
        kept.rebalanceCost = accrued.rebalanceCost.proRataUp(keptShares, sharesBefore);
        kept.benchmarkFees = accrued.benchmarkFees.proRataUp(keptShares, sharesBefore);
        kept.benchmarkLvr = accrued.benchmarkLvr.proRataUp(keptShares, sharesBefore);
    }

    /// @dev Snapshots := the indices now, so the next accrual starts here.
    function _moveSnapshots(
        AccountState storage account,
        VaultIndices memory vaultNow,
        BenchmarkIndices memory benchmarkNow
    ) private {
        account.vault.feesPerShareSnapshot = vaultNow.feesPerShare;
        account.vault.lvrPerShareSnapshot = vaultNow.lvrPerShare;
        account.vault.liquiditySecondsPerShareX64Snapshot = vaultNow.liquiditySecondsPerShareX64;
        account.vault.rebalanceCostPerShareSnapshot = vaultNow.rebalanceCostPerShare;
        account.benchmark.feeIndexSnapshot = benchmarkNow.feeIndex;
        account.benchmark.lvrIndexSnapshot = benchmarkNow.lvrIndex;
    }
}
