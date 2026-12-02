# NetAccountant: readable rewrite (design)

The readable rewrite of `src/NetAccountant.sol` (phases 0–2). Style rules: `docs/code-style.md`. Spec:
`docs/net-v2-spec.md` §2.4–2.6. Exit flow: `docs/exit-flow.md`.

Status: implemented. Types, ABI, account layout, library bodies and wiring are final; the vault's per-share
indices are typed (`VaultIndices`); simplification 1 (report E') is adopted. Acceptance held: `forge test`
all green, `test_scenario_matchesBase` unchanged to the wei except the re-baselined E' values (indices 13,
21, 29, see simplification 1), both contracts under 24,576 B.

## Layout

```
src/types/Units.sol              Token1, GrowthX128, SqrtPriceX96, Shares + operators + ProRata
src/libraries/VaultIdx.sol       VaultIndices (NetVault's per-share indices) + their update rule
src/accounting/LpAccount.sol     account structs + named steps on one account (storage)
src/accounting/ExitFee.sol       exit-time structs + the fee rule (pure)
src/interfaces/INetAccountant.sol  external ABI (reads the vault through INetVault, docs/vault-design.md)
src/NetAccountant.sol            storage, onlyVault, vault hooks, views, reads of vault and hook
```

Sizes (runtime / initcode, EIP-170 limit 24,576 B):

| Contract | `main` | phase 1 | final | after the vault rollout |
|---|---|---|---|---|
| NetAccountant | 13,880 / 14,387 | 14,725 / 15,247 | 14,588 / 15,110 | 14,660 / 15,182 |
| NetVault | 16,533 / 33,141 | 16,868 / 34,336 | 16,940 / 34,271 | 17,632 / 35,013 |

Gas of the fixed scenario (`test_scenario_matchesBase`, `forge test --gas-report`), final vs `main`: top-up
deposit 729,607 vs 726,520 (+0.4%), partial withdraw 583,267 vs 575,759 (+1.3%), rebalance 667,210 vs
666,869 (+0.05%), emergency withdraw 416,491 vs 404,388 (+3.0%). Most of the exit cost is the extra account
slot (below) and quoting from storage twice. Typing the vault indices moved each call by under 400 gas.
The vault rollout's sizes and gas: `docs/vault-design.md`.
A naive "checkpoint, then zero" top-up cost +43.7k, hence the write-once rule in `LpAccount`.

## Glossary

| Spec | Code | Type / unit |
|---|---|---|
| P̂, √P̂ (last closed window mean, rounded up) | `sqrtPriceHat` | `SqrtPriceX96` |
| p (live slot0) | `sqrtPriceLive` (vault), `atLive.sqrtPrice` | `SqrtPriceX96` |
| V (vault value at a price) | `Valuation.vaultValue` | `Token1` |
| L (vault position liquidity) | `VaultRange.liquidity` | `uint128` |
| L_c = L·sh/supply (LP's part) | `lpLiquidity` | `uint256` (liquidity) |
| ℓ_f | `benchmark.liquidity`, `benchmarkLiquidity` | `uint128` (liquidity) |
| Φ_G | `hook.phiGNow` | X128, wraps |
| Λ_G (lvrGrowthGlobal) | `BenchmarkIndices.lvrIndex`, `benchmark.lvrIndexSnapshot` | `GrowthX128` |
| Φ_G + Λ_G (benchmark fee index) | `BenchmarkIndices.feeIndex`, `benchmark.feeIndexSnapshot` | `GrowthX128` |
| accruedF | `benchmark.fees − benchmark.lvr` | `Token1` each |
| idx.fee / lvr / lsec / cost | `VaultIndices.feesPerShare / lvrPerShare / liquiditySecondsPerShareX64 / rebalanceCostPerShare` (`NetVault.indices`) | `GrowthX128` (lsec: `uint256` X64, wraps) |
| x0Dep, y0Dep | `principal.token0`, `principal.token1` | `uint256` raw tokens |
| hwmCarry | `hurdleCarry` | `Token1` |
| entryTs | `entryTimestamp` | `uint32` seconds |
| net_c | `ExitFee.netVault(pnl)` | `int256` token1 |
| net_f | `ExitFee.netBenchmark(pnl)` | `int256` token1 |
| excess = net_c − max(net_f, 0) | `ExitFee.excessOverBenchmark(pnl)` (not reported) | `int256` token1 |
| E' = excess − hwmCarry | `ExitFee.excessOverHurdle(pnl, carry)`, `ExitQuote.excessOverHurdle`, event `ExitFee.excessOverHurdle` | `int256` token1 |
| H (P&L vs HODL) | `pnlVsHodl` | `int256` token1 |
| HODL basis x0·P + y0 | `hodlValueUp` | `Token1` |
| H_DUST | `hodlValue / ExitFee.H_DUST_DIVISOR` | `Token1` |
| PERF | `perfBps` | `uint16` bps |
| φ (fraction withdrawn) | `redeemed / lpSharesBefore` | `Shares` |
| 1 − φ | `keptShares / sharesBefore` | `Shares` |
| sh, shOld | `lpShares`, `sharesBefore`, `sharesBeforeTopUp` | `Shares` |
| W | `windowSeconds` | `uint256` s |
| τ | `secondsIntoWindow` | `uint256` s |
| ts − entryTs | `holdSeconds` | `uint256` s |
| MIN_HOLD | `minHoldSeconds` | `uint256` s |
| in_c (mean tick in range) | `vaultRangeActive` | `bool` |
| lastTick, lastMeanQ8 | `lastTick`, `lastMeanTickQ8` | `int24`, `int40` (Q8 ticks) |
| rateX32 | `lvrRateX32` | `uint96` (ticks²/s, X32) |
| stubPerL | `NetMath.stubPerL` (inside `pnlWithExitStub`) | X128 token1 per L |
| L·seconds (short hold) | `vault.liquiditySeconds`, `Accruals.vaultLiquiditySeconds` | `uint256` L·s, unscaled |

Old name → new name: `Lp` → `AccountState`; `p` → `account`; `c` (Ctx) → `VaultRange range`; `t` → `pnl`;
`e` (Exit) → `MeterSnapshot meter`; `x` / `Idx` → `VaultIndices vaultNow` (`Idx.fee/lvr/lsec/cost` →
`feesPerShare/lvrPerShare/liquiditySecondsPerShareX64/rebalanceCostPerShare`); `b` (Bench) → `BenchmarkIndices
benchmarkNow`; `lF` → `benchmark.liquidity`; `sh` → `lpShares`; `ls` → `liquiditySeconds`; `phiFee` →
`feeIndex`; `lvrGlobal` → `lvrIndex`; `s` → `sqrtPriceHat`; `W` → `windowSeconds`; `tau` →
`secondsIntoWindow`; `hold` → `holdSeconds`; `inRange` → `vaultRangeActive`; `dep` → `hodlValue`; `fv` →
`uncollectedFees`; `*Acc` totals → `vault.*` / `benchmark.*`; `snap*` → `*Snapshot`; `hwmCarry` →
`hurdleCarry`; `x0Dep/y0Dep` → `principal.token0/token1`; `id` → `poolId`; `getLp` → `getAccount`;
`NetMath.perfFee` → `ExitFee.performanceFee` (takes E', not excess and carry).

## Account layout (`AccountState`)

```solidity
struct AccountState {
    uint32 entryTimestamp;            // first deposit; 0 = no account
    Principal principal;              // token0, token1 (raw): HODL basis
    VaultSide vault;                  // net_c side: 4 per-share snapshots + fees, lvr, liquiditySeconds, rebalanceCost
    BenchmarkSide benchmark;          // net_f side: liquidity ℓ_f, feeIndexSnapshot (Φ_G+Λ_G), lvrIndexSnapshot (Λ_G), fees, lvr
    Token1 hurdleCarry;               // was hwmCarry
}
```

17 slots (the old `Lp` took 16: `entryTs` packed with `lF`). Nested structs start a new slot, so
`entryTimestamp` sits alone. Cost: one more cold SLOAD/SSTORE per account touch. See open question 2.

Named `AccountState`, not `Account`: forge-std's `Test` declares `struct Account`, which shadows an
imported `Account` inside every test contract.

## Library functions

### `LpAccount` (storage steps; replaces `_checkpoint`, `_merge`, `_scale` and the body of `onDeposit`)

| Signature | Purpose | Replaces |
|---|---|---|
| `isOpen(AccountState storage) view → bool` | entryTimestamp ≠ 0 | `p.entryTs == 0` checks |
| `open(AccountState storage, VaultIndices, BenchmarkIndices)` | precondition: account closed (all fields 0); writes entry = now, snapshots = now | `entryTs == 0` branch of `onDeposit` |
| `accruedSince(AccountState storage, VaultIndices, BenchmarkIndices, Shares lpShares) view → Accruals` | totals incl. the open segment; writes nothing | arithmetic of `_checkpoint` |
| `crystallise(AccountState storage, Accruals, VaultIndices, BenchmarkIndices)` | store totals, move snapshots (one write per slot) | write half of `_checkpoint` |
| `mergeTopUp(AccountState storage, VaultIndices, BenchmarkIndices, Shares sharesBeforeTopUp, bool crystalliseHurdle)` | accrue at old shares; past MIN_HOLD move max(net_f, 0) into `hurdleCarry`, zero the benchmark totals; commit once | `_merge` |
| `addPrincipal(AccountState storage, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat) → uint128` | principal += amounts; ℓ_f += ⌈value⌉ at P̂ / (2√P̂) | tail of `onDeposit` |
| `keepFraction(AccountState storage, Accruals accruedAtSharesBefore, VaultIndices, BenchmarkIndices, Shares keptShares, Shares sharesBefore)` | scale accruals in memory, commit once; scale principal, ℓ_f, carry | `_checkpoint` + `_scale` (partial exit) |
| `close(AccountState storage)` | delete the account | `delete lps[lp]` |
| `benchmarkLiquidityUp(Token1 value, SqrtPriceX96) pure → uint128` | ⌈value·2^96/(2√P̂)⌉, saturating | `NetMath.fullRangeLiquidity` (deleted; `test/LpAccount.t.sol` and `NetRef` keep copies) |

### `ExitFee` (pure; replaces `_exitState`, `_pnlSinceEntry`, `_exitFeeAt`, `NetMath.perfFee`)

| Signature | Purpose | Replaces |
|---|---|---|
| `isShortHold(uint256 holdSeconds, uint256 minHoldSeconds) → bool` | hold < MIN_HOLD; the one rule, also used by `NetAccountant._isShortHold` (top-up merge) | inline checks in `_merge`, `_pnlSinceEntry` |
| `pnlSinceEntry(Accruals, uint128 benchmarkLiquidity, uint256 lpLiquidity, MeterSnapshot) → PnlSinceEntry` | dispatch on `isShortHold` | `_pnlSinceEntry` |
| `pnlShortHold(...same...) → PnlSinceEntry` | §2.6 expected LVR (L·s capped at L·hold; benchmark over whole hold) | short-hold branch |
| `pnlWithExitStub(...same...) → PnlSinceEntry` | §2.4 realised + stub (vault only if in range) | stub branch |
| `netVault(PnlSinceEntry) → int256` | net_c | `pendingNet` arithmetic |
| `netBenchmark(PnlSinceEntry) → int256` | net_f | `pendingNet` arithmetic |
| `excessOverBenchmark(PnlSinceEntry) → int256` | net_c − max(net_f, 0) | first block of `_exitFeeAt` |
| `excessOverHurdle(PnlSinceEntry, Token1 hurdleCarry) → int256` | E' | `excess − carry` in `perfFee` |
| `hodlValueUp(Principal, SqrtPriceX96) → Token1` | ⌈x0·P⌉ + y0 | `dep` in `_exitFeeAt` |
| `lpValueDown(Valuation, Redemption) → Token1` | ⌊V·sharesBefore/supply⌋ | inline in `_exitFeeAt` |
| `pnlVsHodl(Token1 lpValue, Token1 hodlValue) → int256` | H | inline in `_exitFeeAt` |
| `performanceFee(int256 E', int256 H, Token1 dust, uint16 perfBps, Shares redeemed, Shares lpSharesBefore) → Token1` | (E' > 0 ∧ H > dust) ? ⌊⌊min(E', H)·redeemed/before⌋·bps/10⁴⌋ : 0 | `NetMath.perfFee` |
| `quote(PnlSinceEntry, Token1 hurdleCarry, Principal, Valuation, Redemption, uint16 perfBps) → ExitQuote` | fee + E' + H at one valuation | `_exitFeeAt` |
| `higherFee(ExitQuote atHatQuote, ExitQuote atLiveQuote) → ExitQuote` | larger fee, `atHatQuote` on a tie | emergency comparison |

Structs: `PnlSinceEntry` (unchanged fields, typed `Token1`), `MeterSnapshot` (was `Exit`), `Valuation
{sqrtPrice, vaultValue}`, `Redemption {redeemed, lpSharesBefore, totalSupply}`, `ExitQuote {fee,
excessOverHurdle, pnlVsHodl}` (E', after the carry). In `LpAccount.sol`: `BenchmarkIndices` (was `Bench`),
`Accruals` (new: the totals a checkpoint now would store). `VaultIndices` lives in `VaultIdx.sol`.

### `VaultIdx` (pure; the vault's per-share indices, shared by `NetVault._syncIndices` and the accountant's preview)

`VaultIndices {GrowthX128 feesPerShare, GrowthX128 lvrPerShare, uint256 liquiditySecondsPerShareX64,
GrowthX128 rebalanceCostPerShare}` replaces the untyped `Idx {fee, lvr, lsec, cost}`. `NetVault.idx` is
stored as this struct; its getter keeps the selector and `uint256` outputs, only the output names change.

| Signature | Purpose | Replaces |
|---|---|---|
| `accrue(VaultIndices memory, Token1 collectedFees, GrowthX128 lvrInsideGrowth, uint64 secondsInside, uint128 liquidity, Shares totalSupply)` | fees ⌊·2^128/S⌋, LVR ⌈⌈L·Δ/2^128⌉·2^128/S⌉, L·s ⌈L·Δs·2^64/S⌉; wraps; no-op at S = 0 | untyped `VaultIdx.accrue(Idx, …)` |
| `rebalanceCostPerShareUp(Token1 cost, Shares totalSupply) → GrowthX128` | ⌈cost·2^128/S⌉ | inline `idx.cost +=` in `NetVault._rebalance` |

Bit-identical to the untyped code: `test/VaultIdx.t.sol` fuzzes both against verbatim copies of the old
formulas.

### `NetAccountant` internals (reads only)

`_vaultRange`, `_lpLiquidity`, `_bookedVaultIndices` (vault `indices()`, typed), `_vaultIndicesIfSyncedNow`
(was `_idxNow`; `_uncollectedFees`, then `_accrueSinceSync`), `_sqrtPriceHat`, `_benchmarkIndices` (was
`_bench`), `_isShortHold`, `_meterSnapshot` (was `_exitState`), `_exitBooking`, `_quote`, `_closeOrKeepRest`
(was `_closeOrShrinkAccount`), `_pendingExit`.

- `_accrueSinceSync(range, collectedFees) → VaultIndices`: the booked indices plus what
  `NetVault._syncIndices` would book now (the fees it would collect, and the range's LVR and seconds inside
  since the vault's range snapshots). It reads the booked indices itself and returns the result, so no
  caller's struct is changed behind its back (`VaultIdx.accrue` updates the memory struct it is given, here
  one this function owns). The seconds difference is `VaultMath.secondsInsideGrowth`, the vault's own
  wrapping rule.
- `_uncollectedFees(range)`: ⌊L·ΔfeeGrowthInside0/2^128⌋ valued at P̂ (down) + ⌊L·ΔfeeGrowthInside1/2^128⌋.
  Only the two growth subtractions are `unchecked` (intended wrap: v4 fee growth is mod 2^256); the
  `mulDiv`s run checked, outside the block.
- `keepFraction` precondition: `keptShares ≤ sharesBefore` (its `uint128` cast of ℓ_f relies on it). No
  external entry point takes `keptShares`: `_closeOrKeepRest` computes it as `sharesBefore − redeemed` in
  checked arithmetic, which reverts if `redeemed > sharesBefore`, and the vault calls `onWithdraw` /
  `onEmergencyWithdraw` only after `_requireRedeemable` (0 < redeemed ≤ balance = sharesBefore).

## Flows

**`onDeposit(lp, amount0, amount1, sqrtPriceHat, sharesBefore) → benchmarkLiquidity`** (after the mint)
1. `vaultNow = _bookedVaultIndices()`, `benchmarkNow = _benchmarkIndices()`.
2. No account: `account.open(vaultNow, benchmarkNow)`.
3. Else: `account.mergeTopUp(vaultNow, benchmarkNow, sharesBefore, !_isShortHold(entryTimestamp))`.
4. `return account.addPrincipal(amount0, amount1, sqrtPriceHat)`.

**`onWithdraw(lp, redeemed, sharesBefore, atHat) → ExitQuote`** (after sync and drift check, before redeem/burn)
1. `_exitBooking`: `range = _vaultRange()`; `vaultNow`, `benchmarkNow`;
   `accrued = account.accruedSince(vaultNow, benchmarkNow, sharesBefore)`;
   `pnl = ExitFee.pnlSinceEntry(accrued, ℓ_f, _lpLiquidity(range, sharesBefore), _meterSnapshot(...))`;
   `redemption = (redeemed, sharesBefore, supply)`.
2. `charged = ExitFee.quote(pnl, hurdleCarry, principal, atHat, redemption, perfBps)`.
3. `_closeOrKeepRest`: all shares → `account.close()`; else
   `account.keepFraction(accrued, vaultNow, benchmarkNow, sharesBefore − redeemed, sharesBefore)`.

**`onEmergencyWithdraw(lp, redeemed, sharesBefore, atHat, atLive) → ExitQuote`**
1. As above.
2. `charged = ExitFee.higherFee(quote(.., atHat, ..), quote(.., atLive, ..))` (one `pnl`, two valuations).
3. As above.

**Views.** `getAccount(lp)` returns the stored `AccountState`. `pendingPnlSinceEntry(lp)` →
`_pendingExit(account, balanceOf(lp))`: indices a sync now would book (`_vaultIndicesIfSyncedNow`), then
`accruedSince` + `pnlSinceEntry` (no write). `pendingNet(lp)` = `(netVault, netBenchmark)` of it.
`previewExitFee(lp, redeemed)` = `_pendingExit` + `quote` at `(√P̂, totalValue + uncollectedFees)`;
zero quote if no account, `redeemed == 0` or above the LP's shares.

## ABI changes (for the SDK)

| Old | New |
|---|---|
| `getLp(address) → Lp` (16 flat fields) | `getAccount(address) → AccountState` (nested: `entryTimestamp, principal{token0,token1}, vault{8}, benchmark{5}, hurdleCarry`) |
| `id()` | `poolId()` |
| `previewExitFee(address,uint256) → (uint256 fee, int256 excess, int256 h)` | `previewExitFee(address,uint256) → ExitQuote{fee, excessOverHurdle, pnlVsHodl}`; same selector and bytes (static struct), viem now returns an object. The middle value is now E' (after the carry) |
| `pendingPnlSinceEntry`, `pendingNet` | unchanged (fields typed `Token1`, same ABI) |
| `onDeposit(address,uint256,uint256,uint160,uint256)` | `onDeposit(address,uint256,uint256,uint160,uint256)`, same ABI (UDVTs encode as their base type) |
| `onWithdraw(address,uint256,uint256,uint160,uint256) → (uint256,int256,int256)` | `onWithdraw(address,uint256,uint256,(uint160,uint256)) → (uint256,int256,int256)`: new selector |
| `onEmergencyWithdraw(…7 args)` | `onEmergencyWithdraw(address,uint256,uint256,(uint160,uint256),(uint160,uint256))`: new selector |
| error `NotVault()` | unchanged (declared in `INetAccountant`) |

NetVault: selectors, event topics and types are unchanged. JSON names changed: `idx()` outputs
(`fee, lvr, lsec, cost` → `feesPerShare, lvrPerShare, liquiditySecondsPerShareX64, rebalanceCostPerShare`)
and the `ExitFee` event's fourth argument (`excess` → `excessOverHurdle`). The meaning of that argument
changed: it is E' (after the carry), not the pre-carry excess (simplification 1). The SDK keeps
`previewExitFee` → `{fee, excess, pnlVsHodl}`, with `excess` read from `excessOverHurdle`.

## Proposed model simplifications

The model is already close to minimal; most candidates either change fees in ways that open a gaming
path or save little. #1 is adopted (user-approved, implemented); #2–#6 are not adopted.

1. **Report E' instead of the pre-carry excess.** Adopted.
   - Current: `ExitFee` event, `onWithdraw` and `previewExitFee` report `excess = net_c − max(net_f, 0)`. The fee uses E' = excess − hurdleCarry, so readers (tests' `_ePrime`, UI) subtract `getLp().hwmCarry` themselves.
   - Proposed: report `excessOverHurdle` (E') in `ExitQuote` and the event.
   - Why simpler: the reported number is the one the fee is the min of; the `_ePrime` helpers go away.
   - Impact: no fee changes. Reported excess drops by the carry (scenario values at indices 13, 21, 29 change wherever the carry is nonzero).
   - Risk: low. Event semantics change, so off-chain readers must update (SDK regen covers the ABI, not the meaning).
   - Done: `ExitQuote.excessOverHurdle` and the event argument of the same name hold E'; the tests' `_ePrime`
     reads the quote directly; scenario indices 13, 21, 29 are re-baselined (`test/NetAccountant.t.sol`).
2. **Short-hold vault LVR from lpLiquidity · hold instead of the L·seconds index.** Not adopted.
   - Current: §2.6 books expected LVR over the LP's L·seconds inside the range (`idx.lsec` per share, plus the open span, capped at L·hold).
   - Proposed: `vaultLvr = lpLiquidity · e(hold)`, the same formula as the benchmark.
   - Why simpler: drops `Idx.lsec`, the vault's `secondsInsideSnapshot` use for it, 2 account slots, and the cap logic.
   - Impact: over-books vault LVR when the vault was out of range during a short hold (lower fee). It also uses L at exit instead of L over the hold.
   - Risk: a curator can lower L just before short-hold exits (rebalance to a wide range) and lower the booked LVR. The integral is robust to that.
3. **Normalise the account per share, so a partial exit is a no-op.** Not adopted.
   - Proposed: store totals per share and drop `keepFraction`.
   - Impact: rounding moves to every read and to merges, so scenario values change by a few wei; principal and ℓ_f are per-account, not per-share, so a merge would need re-normalising.
   - Risk: medium. It removes one simple step and adds subtle rounding everywhere.
4. **One mulDiv in the performance fee: ⌊min(E', H)·redeemed·bps / (before·10⁴)⌋.** Not adopted (low value).
   - Impact: the fee can rise by 1 wei (one floor instead of two), so the curator gains 1 wei and exact-match scenario values may shift.
   - Risk: none material. Readability gain is marginal.
5. **Always crystallise the hurdle at a top-up (drop the MIN_HOLD exception).** Not adopted (rejected).
   - The short-hold branch ignores `benchmark.lvr` and books expected LVR over the whole hold, but keeps `benchmark.fees`. Zeroing fees at a short-hold merge would drop the old lot's benchmark fees while still charging its LVR. The exception is required, not incidental.
6. **Emergency exit: re-evaluate only H at the live price.** Not adopted (rejected).
   - E' is price-independent and `pnl` is already computed once. `quote` twice is already the simple form. A max-over-H shortcut needs extra dust-edge handling.

No-behaviour code simplification (implementer's choice, agent A): `open` equals "set entryTimestamp, then
checkpoint at 0 shares with ℓ_f = 0". `onDeposit` could always call one step, but keeping `open` explicit
reads better.

## History

- Phase 0: types, ABI, layout, signatures, wiring; library bodies stubbed.
- Phase 1 (four disjoint agents): `LpAccount` and `ExitFee` bodies with unit tests, tests and `NetRef`
  ported to the typed API, TS SDK regenerated. `quote` reports E' (simplification 1, approved mid-phase).
- Phase 2 (integration): `ExitQuote` field and event argument renamed to `excessOverHurdle`;
  `NetMath.perfFee` deleted (`test/ExitFee.t.sol` keeps a verbatim copy as its oracle); `Idx` typed as
  `VaultIndices`; safe casts annotated for forge-lint; this doc and `docs/exit-flow.md` brought up to date.
- Vault rollout, phase 2 (`docs/vault-design.md`): review nits. History notes ("was X", "replaces the old Y")
  removed from NatSpec (this doc keeps the old names); single-letter locals named (`redemption`, `exitQuote`,
  `atHatQuote` / `atLiveQuote`); `unchecked` blocks narrowed to the wrapping subtractions (`_uncollectedFees`,
  `NetRef._accrueOpenSegment`); `_accrueSinceSync` returns its indices; `LpAccount.checkpoint` deleted (only a
  test harness used it; it now calls `accruedSince` then `crystallise`); `NetMath.fullRangeLiquidity` deleted;
  `NetRef` names the mean tick `meanTick`.

## Open questions

1. Approve simplification 1? Resolved: adopted.
2. Accept the 17-slot account (+1 slot, `entryTimestamp` alone)? The alternative packs `entryTimestamp` into
   `BenchmarkSide` next to `uint128 liquidity` (16 slots, gas as `main`) at the cost of an entry time living
   under "benchmark". Still open; the gas numbers above are with 17 slots.
3. Retype `Idx` as `VaultIndices`? Resolved: done in phase 2. The rest of NetVault and NetHook (names,
   NatSpec, casts, lint) is the later rollout.
4. Update `docs/exit-flow.md` and spec §2 to the new names? Resolved: both done (`docs/net-v2-spec.md` now
   names `getAccount`, `AccountState`, `hurdleCarry` and says the event carries E').
