# NetAccountant: readable rewrite (design)

Phase 0 of the readability rewrite of `src/NetAccountant.sol`. Style rules: `docs/code-style.md`. Spec:
`docs/net-v2-spec.md` §2.4–2.6. Exit flow: `docs/exit-flow.md` (step names below supersede the
`_checkpointForExit` / `_exitFeeAt` / `_scale` names there; update that doc when phase 1 lands).

Status: types (`src/types/Units.sol`) are complete and tested. The ABI (`src/interfaces/INetAccountant.sol`),
the account layout, the library signatures and the contract wiring (`src/NetAccountant.sol`, call sites in
`src/NetVault.sol`) are final. The bodies of `LpAccount` and `ExitFee` revert `NotImplemented()`.
A throwaway implementation of those bodies (not committed) passed all 95 tests, including
`test_scenario_matchesBase` to the wei, so the wiring and signatures are sufficient as they stand.

## Layout

```
src/types/Units.sol              Token1, GrowthX128, SqrtPriceX96, Shares + operators + ProRata
src/accounting/LpAccount.sol     account structs + named steps on one account (storage)
src/accounting/ExitFee.sol       exit-time structs + the fee rule (pure)
src/interfaces/INetAccountant.sol  external ABI + INetVaultState (vault getters the accountant reads)
src/NetAccountant.sol            storage, onlyVault, vault hooks, views, reads of vault and hook
```

Sizes with the prototype bodies (runtime / initcode, EIP-170 limit 24,576): NetAccountant 14,542 / 15,064 B
(was 13,880 / 14,387), NetVault 16,868 / 34,153 B (was 16,533 / 33,141; +335 B for the struct-typed calls).

Gas of the fixed scenario, prototype vs `main`: top-up deposit 730,256 vs 727,036 (+0.4%), partial withdraw
587,233 vs 580,822 (+1.1%), rebalance 667,523 vs 667,559 (no change), emergency withdraw 419,298 vs 409,440
(+2.4%). Most of the exit cost is the extra account slot (below) and quoting from storage twice. A naive
"checkpoint, then zero" top-up cost +43.7k, hence the write-once rule in `LpAccount`.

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
| idx.fee / lvr / lsec / cost | `VaultIndices.feesPerShare / lvrPerShare / liquiditySecondsPerShareX64 / rebalanceCostPerShare` | `GrowthX128` (lsec: `uint256` X64, wraps) |
| x0Dep, y0Dep | `principal.token0`, `principal.token1` | `uint256` raw tokens |
| hwmCarry | `hurdleCarry` | `Token1` |
| entryTs | `entryTimestamp` | `uint32` seconds |
| net_c | `ExitFee.netVault(pnl)` | `int256` token1 |
| net_f | `ExitFee.netBenchmark(pnl)` | `int256` token1 |
| excess = net_c − max(net_f, 0) | `excessOverBenchmark` | `int256` token1 |
| E' = excess − hwmCarry | `excessOverHurdle` | `int256` token1 |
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
`e` (Exit) → `MeterSnapshot meter`; `x` (Idx) → `VaultIndices vaultNow`; `b` (Bench) → `BenchmarkIndices
benchmarkNow`; `lF` → `benchmark.liquidity`; `sh` → `lpShares`; `ls` → `liquiditySeconds`; `phiFee` →
`feeIndex`; `lvrGlobal` → `lvrIndex`; `s` → `sqrtPriceHat`; `W` → `windowSeconds`; `tau` →
`secondsIntoWindow`; `hold` → `holdSeconds`; `inRange` → `vaultRangeActive`; `dep` → `hodlValue`; `fv` →
`uncollectedFees`; `*Acc` totals → `vault.*` / `benchmark.*`; `snap*` → `*Snapshot`; `hwmCarry` →
`hurdleCarry`; `x0Dep/y0Dep` → `principal.token0/token1`; `id` → `poolId`; `getLp` → `getAccount`.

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
| `open(AccountState storage, VaultIndices, BenchmarkIndices)` | entry = now, snapshots = now, totals 0 | `entryTs == 0` branch of `onDeposit` |
| `accruedSince(AccountState storage, VaultIndices, BenchmarkIndices, Shares lpShares) view → Accruals` | totals incl. the open segment; writes nothing | arithmetic of `_checkpoint` |
| `crystallise(AccountState storage, Accruals, VaultIndices, BenchmarkIndices)` | store totals, move snapshots (one write per slot) | write half of `_checkpoint` |
| `checkpoint(AccountState storage, VaultIndices, BenchmarkIndices, Shares lpShares)` | `crystallise(accruedSince(...))` | `_checkpoint` |
| `mergeTopUp(AccountState storage, VaultIndices, BenchmarkIndices, Shares sharesBeforeTopUp, bool crystalliseHurdle)` | accrue at old shares; past MIN_HOLD move max(net_f, 0) into `hurdleCarry`, zero the benchmark totals; commit once | `_merge` |
| `addPrincipal(AccountState storage, uint256 amount0, uint256 amount1, SqrtPriceX96 sqrtPriceHat) → uint128` | principal += amounts; ℓ_f += ⌈value⌉ at P̂ / (2√P̂) | tail of `onDeposit` |
| `keepFraction(AccountState storage, Accruals accruedAtSharesBefore, VaultIndices, BenchmarkIndices, Shares keptShares, Shares sharesBefore)` | scale accruals in memory, commit once; scale principal, ℓ_f, carry | `_checkpoint` + `_scale` (partial exit) |
| `close(AccountState storage)` | delete the account | `delete lps[lp]` |
| `benchmarkLiquidityUp(Token1 value, SqrtPriceX96) pure → uint128` | ⌈value·2^96/(2√P̂)⌉, saturating | `NetMath.fullRangeLiquidity` (accountant use) |

### `ExitFee` (pure; replaces `_exitState`, `_pnlSinceEntry`, `_exitFeeAt`, `NetMath.perfFee`)

| Signature | Purpose | Replaces |
|---|---|---|
| `isShortHold(MeterSnapshot) → bool` | hold < MIN_HOLD | inline checks in `_merge`, `_pnlSinceEntry` |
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
| `quote(PnlSinceEntry, Token1 hurdleCarry, Principal, Valuation, Redemption, uint16 perfBps) → ExitQuote` | fee + excess + H at one valuation | `_exitFeeAt` |
| `higherFee(ExitQuote a, ExitQuote b) → ExitQuote` | larger fee, `a` on a tie | emergency comparison |

Structs: `PnlSinceEntry` (unchanged fields, typed `Token1`), `MeterSnapshot` (was `Exit`), `Valuation
{sqrtPrice, vaultValue}`, `Redemption {redeemed, lpSharesBefore, totalSupply}`, `ExitQuote {fee,
excessOverBenchmark, pnlVsHodl}`. In `LpAccount.sol`: `VaultIndices` (was `Idx` in the accountant),
`BenchmarkIndices` (was `Bench`), `Accruals` (new: the totals a checkpoint now would store).

### `NetAccountant` internals (reads only)

`_vaultRange`, `_lpLiquidity`, `_bookedVaultIndices` (vault `idx()`), `_vaultIndicesIfSyncedNow` (was
`_idxNow`; `_uncollectedFees`, `_accrueSinceSync` still call `VaultIdx.accrue`), `_sqrtPriceHat`,
`_benchmarkIndices` (was `_bench`), `_isShortHold`, `_meterSnapshot` (was `_exitState`), `_exitBooking`,
`_quote`, `_closeOrKeepRest` (was `_closeOrShrinkAccount`), `_pendingExit`.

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
| `previewExitFee(address,uint256) → (uint256 fee, int256 excess, int256 h)` | `previewExitFee(address,uint256) → ExitQuote{fee, excessOverBenchmark, pnlVsHodl}`; same selector and bytes (static struct), viem now returns an object |
| `pendingPnlSinceEntry`, `pendingNet` | unchanged (fields typed `Token1`, same ABI) |
| `onDeposit(address,uint256,uint256,uint160,uint256)` | `onDeposit(address,uint256,uint256,uint160,uint256)`, same ABI (UDVTs encode as their base type) |
| `onWithdraw(address,uint256,uint256,uint160,uint256) → (uint256,int256,int256)` | `onWithdraw(address,uint256,uint256,(uint160,uint256)) → (uint256,int256,int256)`: new selector |
| `onEmergencyWithdraw(…7 args)` | `onEmergencyWithdraw(address,uint256,uint256,(uint160,uint256),(uint160,uint256))`: new selector |
| error `NotVault()` | unchanged (declared in `INetAccountant`) |

NetVault's ABI and events are unchanged. `ExitFee.excess` still emits the pre-carry excess (see simplification 1).

## Proposed model simplifications

The model is already close to minimal; most candidates either change fees in ways that open a gaming
path or save little. Only #1 is recommended. Nothing below is implemented.

1. **Report E' instead of the pre-carry excess.** Recommended.
   - Current: `ExitFee` event, `onWithdraw` and `previewExitFee` report `excess = net_c − max(net_f, 0)`. The fee uses E' = excess − hurdleCarry, so readers (tests' `_ePrime`, UI) subtract `getLp().hwmCarry` themselves.
   - Proposed: report `excessOverHurdle` (E') in `ExitQuote` and the event.
   - Why simpler: the reported number is the one the fee is the min of; the `_ePrime` helpers go away.
   - Impact: no fee changes. Reported excess drops by the carry (scenario values at indices 13, 21, 29 change wherever the carry is nonzero).
   - Risk: low. Event semantics change, so off-chain readers must update (SDK regen covers the ABI, not the meaning).
2. **Short-hold vault LVR from lpLiquidity · hold instead of the L·seconds index.** Not recommended.
   - Current: §2.6 books expected LVR over the LP's L·seconds inside the range (`idx.lsec` per share, plus the open span, capped at L·hold).
   - Proposed: `vaultLvr = lpLiquidity · e(hold)`, the same formula as the benchmark.
   - Why simpler: drops `Idx.lsec`, the vault's `secondsInsideSnap` use for it, 2 account slots, and the cap logic.
   - Impact: over-books vault LVR when the vault was out of range during a short hold (lower fee). It also uses L at exit instead of L over the hold.
   - Risk: a curator can lower L just before short-hold exits (rebalance to a wide range) and lower the booked LVR. The integral is robust to that.
3. **Normalise the account per share, so a partial exit is a no-op.** Not recommended.
   - Proposed: store totals per share and drop `keepFraction`.
   - Impact: rounding moves to every read and to merges, so scenario values change by a few wei; principal and ℓ_f are per-account, not per-share, so a merge would need re-normalising.
   - Risk: medium. It removes one simple step and adds subtle rounding everywhere.
4. **One mulDiv in the performance fee: ⌊min(E', H)·redeemed·bps / (before·10⁴)⌋.** Optional, low value.
   - Impact: the fee can rise by 1 wei (one floor instead of two), so the curator gains 1 wei and exact-match scenario values may shift.
   - Risk: none material. Readability gain is marginal.
5. **Always crystallise the hurdle at a top-up (drop the MIN_HOLD exception).** Rejected.
   - The short-hold branch ignores `benchmark.lvr` and books expected LVR over the whole hold, but keeps `benchmark.fees`. Zeroing fees at a short-hold merge would drop the old lot's benchmark fees while still charging its LVR. The exception is required, not incidental.
6. **Emergency exit: re-evaluate only H at the live price.** Rejected.
   - E' is price-independent and `pnl` is already computed once. `quote` twice is already the simple form. A max-over-H shortcut needs extra dust-edge handling.

No-behaviour code simplification (implementer's choice, agent A): `open` equals "set entryTimestamp, then
checkpoint at 0 shares with ℓ_f = 0". `onDeposit` could always call one step, but keeping `open` explicit
reads better.

## Work split (phase 1)

The four sets of files are disjoint, and each agent works against the frozen signatures above. Acceptance
for the integrated result: `forge test` all green, `test_scenario_matchesBase` unchanged to the wei, and
both NetVault and NetAccountant under 24,576 B.

Frozen in phase 1 (coordinate with the lead to change): `src/types/Units.sol`, every struct and function
signature in `LpAccount.sol`, `ExitFee.sol` and `INetAccountant.sol`, `src/NetAccountant.sol`,
`src/NetVault.sol`, `src/libraries/VaultIdx.sol`.

- **A: `src/accounting/LpAccount.sol` + `test/LpAccount.t.sol`.** Implement the bodies.
  - Depends only on `Units` and `FullMath`. Do not import `NetMath`: `benchmarkLiquidityUp` re-implements `fullRangeLiquidity` so A and B stay independent.
  - Write each slot once: build `Accruals` in memory and commit with `crystallise`. `mergeTopUp` and `keepFraction` must not write a total and then rewrite it.
  - `delete` does not work on UDVTs: zero `hurdleCarry` with `Token1.wrap(0)`. Nested structs can be deleted whole.
  - Rounding per field: see the NatSpec. Must match old `_checkpoint`, `_merge` and `_scale` exactly: vault fees down, all else up; `keepFraction` scales ℓ_f with `ProRata.up` then casts to `uint128`.
  - Tests: drive the library through a small harness contract with a `mapping(address => AccountState)`. Cover wrap across snapshots, rounding direction, merge with and without hurdle crystallisation, partial-then-rest equals whole, and close then reopen.
- **B: `src/accounting/ExitFee.sol` + `src/libraries/NetMath.sol` + `test/ExitFee.t.sol` + `test/NetMath.t.sol`.**
  - Implement the bodies. `performanceFee` moves from `NetMath.perfFee`.
  - Keep every existing `NetMath` signature compiling in phase 1. NetHook uses `phiFeeIncrement`; NetVault uses `value0`, `positionValue` and `splitFee`; NetRef (C) uses `value0`, `fullRangeLiquidity`, `stubPerL`, `expectedPerL` and `perfFee`. Typed variants may be added alongside, and `perfFee` is deleted at integration.
  - Signed math: use `Token1.toInt256` / `signedSub`. The old code cast `int256(uint)` unchecked; the result only differs above 2^255.
  - `quote` must emit the pre-carry `excessOverBenchmark` (simplification 1 is not approved yet).
  - Tests: short-hold vs stub at the MIN_HOLD boundary, the L·s cap, out-of-range stub = 0 for the vault only, dust boundary, E' ≤ 0 → 0, `higherFee` tie → first.
- **C: `test/utils/NetRef.sol` + `test/NetAccountant.t.sol` + `test/NetVault.t.sol` + `test/NetInvariant.t.sol`.**
  - Port the tests to the new API. Phase 0 kept them compiling with shims: `_account(who)` and `_previewExitFee(who, shares)` in NetVault.t and NetInvariant.t, `.raw()` on `Token1` fields, `Shares.wrap` and `Valuation` in NetAccountant.t. Replace those with direct typed use.
  - Keep `_base()` values unchanged; they are the acceptance oracle.
  - NetRef is the independent reference model: it may use `Units` and `NetMath` but must not import `LpAccount` or `ExitFee`. Rename its fields to the glossary names.
  - The tests fail until A and B land: they revert `NotImplemented()`.
- **D: TypeScript SDK under `ts/`.**
  - Regenerate (`pnpm gen` in `ts/packages/sdk`) after `forge build` on this branch. The wagmi include path `NetAccountant.sol/NetAccountant.json` is unchanged, and the ABI is final now.
  - Update `actions/vault.ts`: `getLp` reads `getAccount` and flattens or exposes the nested account. `previewExitFee` returns an object now (`fee`, `excessOverBenchmark`, `pnlVsHodl`); keep the SDK's `{fee, excess, h}` shape or rename it, and say which. `id` is now `poolId`.
  - Then update the CLI (`read.ts`, `write.ts`), UI routes and SDK tests.
  - `script/smoke7702.sh`'s `cast call previewExitFee(address,uint256)(uint256,int256,int256)` still decodes (static struct).

## Open questions

1. Approve simplification 1 (report E')? If yes, it lands after phase 1, and scenario indices 13, 21, 29 are re-baselined.
2. Accept the 17-slot account (+1 slot, `entryTimestamp` alone)? The alternative packs `entryTimestamp` into `BenchmarkSide` next to `uint128 liquidity` (16 slots, gas as before) at the cost of an entry time living under "benchmark".
3. `VaultIdx`/`Idx` and NetVault's `idx` getter stay untyped `uint256` until the NetVault rollout. The accountant converts with `_toVaultIndices`. Retype `Idx` as `VaultIndices` then?
4. `docs/exit-flow.md` and spec §2 name the old internals (`_checkpointForExit`, `_exitFeeAt`, `getLp`). Update them in phase 1 (C) or at integration?
