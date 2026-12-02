# NetVault: readable rewrite (design)

The readable rewrite of `src/NetVault.sol`, after the accountant (`docs/accountant-design.md`). Style rules:
`docs/code-style.md`, including the **comment ban** (section "Comments"): vault code has no `//` comments and
NatSpec only on public items, so every formula, rounding direction, spec reference and safety reason lives
here, keyed by function name. Spec: `docs/net-v2-spec.md` §2.5 (vault rules: deposit, rebalances, drift guard,
emergency exit, exit fee). Exit flow: `docs/exit-flow.md`.

Status: phase 0 (design gate). The external ABI (`INetVault`), the `VaultMath` signatures and the `NetVault`
skeleton are in place; `VaultMath` bodies are `revert NotImplemented();`. A prototype with the old inline
formulas (kept outside the repo for phase 1) passes all 133 tests, `test_scenario_matchesBase` to the wei.

## Layout

```
src/interfaces/INetVault.sol   INetVaultCore (functions NetVault declares; NetVault inherits it)
                               INetVault is INetVaultCore (+ share token views, errors, events): the type readers use
src/vault/VaultMath.sol        TokenAmounts, VaultHoldings + the vault's pure rules (no state reads)
src/NetVault.sol               storage, pool plumbing, Action dispatch, flows as named steps, access control, events
src/libraries/VaultIdx.sol     VaultIndices + accrue (unchanged; shared with the accountant's preview)
```

Why two interfaces: solmate's `ERC20` declares `balanceOf` and `totalSupply` as public state variables, which
cannot be overridden, so `NetVault is ERC20, INetVault` does not compile when `INetVault` also lists them
(error 6480). `NetVault is INetVaultCore` keeps every function NetVault declares compile-checked; `INetVault`
adds the inherited ERC20 views plus the errors and events, and is the type every reader holds (`NetAccountant`,
tests, scripts). Errors and events are declared on `INetVault` because members inherited from a base are not
reachable as `Derived.Member` (error 9582): tests write `INetVault.Drift.selector`, and NetVault writes
`revert INetVault.Drift()` and `emit INetVault.Deposited(...)`. Simplification 5 below would remove the split.

`NetAccountant` reads the vault through `INetVault` (its local `INetVaultState` is gone); `INetAccountant.vault()`
returns `INetVault`, and `INetVault.accountant()` returns `INetAccountant` (circular import, interfaces only).

Sizes (runtime / initcode, EIP-170 limit 24,576 B) and gas of the fixed scenario
(`test_scenario_matchesBase`: top-up deposit, partial withdraw, rebalance, emergency withdraw):

| | NetVault size | top-up | partial withdraw | rebalance | emergency |
|---|---|---|---|---|---|
| before (accountant rewrite final) | 16,940 / 34,271 | 729,607 | 583,267 | 667,210 | 416,491 |
| phase 0 skeleton + prototype bodies | 17,715 / 35,031 | 731,418 (+0.2%) | 590,676 (+1.3%) | 671,927 (+0.7%) | 424,563 (+1.9%) |

The skeleton's cost comes from memory structs (`TokenAmounts`, `VaultHoldings`) and from `_holdings()` reading
`liquidity()` again per valuation. Phase 1 (agent B) should claw it back (target: within +0.5% of "before").

## Glossary (vault additions)

The accountant glossary (`docs/accountant-design.md`) still applies. Additions:

| Spec / concept | Code | Type / unit |
|---|---|---|
| P̂, √P̂: last closed window mean, rounded up; the unit of account for every valuation | `sqrtPriceHat`, `_sqrtPriceHat()` (hook `closeState`) | `SqrtPriceX96` |
| p, √p: live pool price (slot0); only for adding liquidity, the drift guard and the emergency quote | `sqrtPriceLive`, `_sqrtPriceLive()` | `SqrtPriceX96` |
| drift \|p/P̂ − 1\| | checked by `VaultMath.requireWithinDrift` | bps |
| MAX_DRIFT_BPS | `maxDriftBps` | `uint16` bps, ≤ 1,000 |
| MAX_REBAL_COST_BPS | `maxRebalanceCostBps` | `uint16` bps, ≤ 1,000 |
| cap ceiling (10%) | `MAX_CAP_BPS` | `uint16` constant |
| idle: tokens the vault holds outside the position (collected fees, leftovers of a liquidity add or swap) | `idleToken0`, `idleToken1`, `VaultHoldings.idle` | raw token amounts |
| holdings: position (range, L) + idle | `VaultHoldings` | struct |
| V(price): value of the holdings at a price, token1 | `VaultMath.vaultValueDown`, `totalValueAtHat()` | `Token1` |
| V before: value at P̂ before a deposit or a rebalance swap | `vaultValueBefore` | `Token1` |
| deposit value (principal at P̂) | `depositValue` | `Token1` |
| principal paid in: −(callerDelta − feesAccrued) | `paidIn`, `VaultMath.amountsPaidIn` | `TokenAmounts` |
| redemption: L and idle owned by `redeemed` of S shares | `VaultMath.redeemedHoldingsDown` | `VaultHoldings` |
| rebalance swap cost at P̂ | `swapCost`, `VaultMath.swapCostAtHatUp` | `Token1` |
| sync: poke, collect fees to idle, accrue the indices | `_syncIndices` | step |
| range snapshot: hook inside LVR / seconds at the last sync | `lvrInsideSnapshot`, `secondsInsideSnapshot` | `GrowthX128`, `uint64` (wraps) |
| idx | `indices` (`VaultIndices`) | see accountant glossary |
| ℓ_f returned at deposit | `benchmarkLiquidity` (event `Deposited`) | `uint128` |
| H | `pnlVsHodl` (event `ExitFee`) | `int256` token1 |
| meter-only registration hookData `0x01` | `METER_ONLY_REGISTRATION` | `bytes` constant |

## ABI renames (old → new)

| Kind | Old | New | Selector / topic |
|---|---|---|---|
| getter | `id()` | `poolId()` | new |
| getter | `idx()` | `indices()` | new (outputs unchanged) |
| getter | `MAX_REBAL_COST_BPS()` | `maxRebalanceCostBps()` | new |
| getter | `MAX_DRIFT_BPS()` | `maxDriftBps()` | new |
| getter | `idle0()`, `idle1()` | `idleToken0()`, `idleToken1()` | new |
| getter | `lvrInsideSnapX128() → uint256` | `lvrInsideSnapshot() → GrowthX128` | new (same ABI type) |
| getter | `secondsInsideSnap()` | `secondsInsideSnapshot()` | new |
| view | `totalValue() → uint256` | `totalValueAtHat() → Token1` | new (same ABI type) |
| getter | `accountant() → NetAccountant` | `accountant() → INetAccountant` | unchanged (address) |
| function | `rebalance(int24 lo, int24 hi, SwapParams swap)` | `rebalance(int24 newTickLower, int24 newTickUpper, SwapParams swapParams)` | unchanged |
| constructor | `_poolManager, _hook, key_, _curator, _perfBps, _tickLower, _tickUpper, _maxRebalCostBps, _maxDriftBps` | `poolManager_, hook_, poolKey_, curator_, perfBps_, tickLower_, tickUpper_, maxRebalanceCostBps_, maxDriftBps_` | n/a (same types) |
| error | `RebalCapTooHigh(uint16 bps)` | `RebalanceCostCapTooHigh(uint16 maxRebalanceCostBps)` | new |
| error | `RebalCostTooHigh(uint256 cost, uint256 value)` | `RebalanceCostTooHigh(uint256 cost, uint256 vaultValueBefore)` | new |
| error | `DriftCapTooHigh()` | `DriftCapTooHigh(uint16 maxDriftBps)` | new (arg added, as the rebalance cap) |
| event arg | `Deposited(..., uint128 lF)` | `Deposited(..., uint128 benchmarkLiquidity)` | topic unchanged |
| event arg | `ExitFee(..., int256 hodlPnl)` | `ExitFee(..., int256 pnlVsHodl)` | topic unchanged |
| declaration site | errors and events on `NetVault` | on `INetVault` (`INetVault.Drift.selector`) | unchanged |

Unchanged: `deposit`, `withdraw`, `emergencyWithdraw`, `unlockCallback`, `positionKey`, `liquidity`,
`tickLower`, `tickUpper`, `poolManager`, `hook`, `curator`, `perfBps`, the ERC20 share functions, events
`Withdrawn`, `Rebalanced`, errors `Drift`, `NotPoolManager`, `NotCurator`, `NonTransferable`,
`NativeUnsupported`, `NotRegistered`, `ZeroLiquidity`, `ZeroShares`, `Slippage`, `InsufficientShares`.
External mutators keep raw `uint256` shares, amounts and cost (they meet ERC20 balances and integrators);
views that report accounting values return Units types (same ABI encoding).

SDK (agent D): `ts/packages/sdk` (generated ABI, `actions/vault.ts`, `actions/writes.ts`, `errors.ts`, tests),
`ts/packages/ui` (`Vault.tsx`, `Swap.tsx`), `ts/packages/cli` (`read.ts`) read `MAX_DRIFT_BPS`, `idle0/1`,
`totalValue`, `idx`; `script/smoke7702.sh` uses only unchanged signatures.

## Dispatch (`unlockCallback`)

```solidity
enum Action { Deposit, Withdraw, EmergencyWithdraw, Rebalance }
struct DepositArgs   { address lp; uint256 amount0Max; uint256 amount1Max; uint256 minShares; }
struct ExitArgs      { address lp; uint256 shares; address to; }            // Withdraw and EmergencyWithdraw
struct RebalanceArgs { int24 newTickLower; int24 newTickUpper; SwapParams swapParams; }
```

Each entry point encodes once: `poolManager.unlock(abi.encode(Action.X, args))`. Every args struct is static
(SwapParams is `bool, int256, uint160`), so the encoding is the action word followed by the struct's words in
place, and the callback decodes `abi.decode(data[:32], (Action))`, then `abi.decode(data[32:], (XArgs))`. A
dynamic field in an args struct would break this layout (it would need `abi.encode(action, abi.encode(args))`).
`abi.decode` reverts on an out-of-range enum value, and only the vault encodes, so the old trailing `revert()`
is gone: the last branch is `Rebalance`. The two exits share `ExitArgs` (identical fields); results return as
`abi.encode(TokenAmounts)`, which is the same bytes as `(uint256, uint256)`.

## Flows (named steps)

Every action first runs **`_syncIndices`** (in `unlockCallback`):
1. `liquidity() == 0` → return (nothing to poke or accrue; see simplification 4).
2. `_modifyLiquidity(0)`: the poke; the hook's `_touch` meters this block, v4 returns the position's fees.
3. `_takeToIdle(collected)` → `fees`; `collectedFees = VaultMath.amountsValueDown(fees, P̂)` (P̂ read after the poke).
4. `hook.lvrGrowthInside(range)` → `lvrInsideNow`, `secondsInsideNow`.
5. `VaultIdx.accrue(indices, collectedFees, lvrInsideNow − lvrInsideSnapshot, VaultMath.secondsInsideGrowth(...), L, S)`.
6. Write `indices`, `lvrInsideSnapshot`, `secondsInsideSnapshot` once.

**`deposit(amount0Max, amount1Max, minShares)`** → `_deposit(DepositArgs)`:
1. `sqrtPriceHat = _sqrtPriceHat()`.
2. `VaultMath.requireWithinDrift(_sqrtPriceLive(), sqrtPriceHat, maxDriftBps)`.
3. `vaultValueBefore = VaultMath.vaultValueDown(_holdings(), sqrtPriceHat)`.
4. `paidIn = _addLiquidity(lp, amountsMax)`: `_liquidityForAmounts` at the live price → `ZeroLiquidity` if 0;
   `_modifyLiquidity(+L)`; `NotRegistered` unless the hook registered the position; `_snapshotRange` if the
   vault was empty; `paidIn = VaultMath.amountsPaidIn(callerDelta, feesAccrued)`; `_pay` from the LP;
   `_takeToIdle(feesAccrued)` (0 right after the poke).
5. `depositValue = VaultMath.amountsValueDown(paidIn, sqrtPriceHat)`.
6. `minted = VaultMath.sharesForDepositDown(depositValue, vaultValueBefore, S)`.
7. `_requireMintable(minted, minShares)`: `ZeroShares`, `Slippage`.
8. `_mint(lp, minted)`.
9. `_bookDeposit`: `accountant.onDeposit(lp, paidIn, sqrtPriceHat, sharesBefore = balance − minted)` → ℓ_f; emit `Deposited`.

**`withdraw(shares, to)`** → `_withdraw(ExitArgs)`:
1. `sharesBefore = _requireRedeemable(lp, shares)` (`InsufficientShares` if 0 or above the balance).
2. `sqrtPriceHat`; `atHat = _valuationAt(sqrtPriceHat)` = `(√P̂, V(P̂))`.
3. `VaultMath.requireWithinDrift(_sqrtPriceLive(), sqrtPriceHat, maxDriftBps)`.
4. `charged = accountant.onWithdraw(lp, shares, sharesBefore, atHat)`.
5. `_settleExit(args, sqrtPriceHat, charged)`.

**`emergencyWithdraw(shares, to)`** → `_emergencyWithdraw(ExitArgs)`: as `withdraw` without step 3; step 4 is
`accountant.onEmergencyWithdraw(lp, shares, sharesBefore, atHat, atLive = _valuationAt(_sqrtPriceLive()))`.

**`_settleExit`** (both exits):
1. `redeemed = _redeem(shares)`: `part = VaultMath.redeemedHoldingsDown(_holdings(), shares, S)`; remove
   `part.liquidity` (`_modifyLiquidity(−ΔL)`, `_takeToIdle`); `redeemed = part.idle + taken`; idle −= redeemed.
2. `_burn(lp, shares)`.
3. `fee = VaultMath.feeInTokensDown(charged.fee, redeemed, sqrtPriceHat)`; `_send(curator, fee)`.
4. `paidOut = redeemed − fee`; `_send(to, paidOut)`.
5. Emit `ExitFee(lp, fee, E', H)` and `Withdrawn(lp, shares, paidOut)`.

**`rebalance(newTickLower, newTickUpper, swapParams)`** (curator only, `NotCurator`) → `_rebalance(RebalanceArgs)`:
1. `vaultValueBefore = VaultMath.vaultValueDown(_holdings(), P̂)` (fees just collected by the sync included).
2. `_removeAllLiquidity()` into idle.
3. `swapCost = amountSpecified == 0 ? 0 : _swapIdle(swapParams)`: `poolManager.swap`;
   `VaultMath.swapCostAtHatUp(swapDelta, P̂)` (P̂ read after the swap; see simplification 2a);
   `_payFromIdle(VaultMath.amountsOwedByVault(swapDelta))`; `_takeToIdle(swapDelta)`.
4. `VaultMath.requireRebalanceCostWithinCap(swapCost, vaultValueBefore, maxRebalanceCostBps)`.
5. Write the new range.
6. `_reinvestIdle()`: `_addLiquidity(address(this), idle)` if any idle.
7. `_chargeRebalanceCost(swapCost)`: `indices.rebalanceCostPerShare += VaultIdx.rebalanceCostPerShareUp(cost, S)`.
8. Emit `Rebalanced`.

**Views.** `totalValueAtHat()` = `VaultMath.vaultValueDown(_holdings(), P̂)` (no uncollected fees; the
accountant's `previewExitFee` adds them). `positionKey()`, `liquidity()` as before.

## `VaultMath`: formulas, rounding, safety

Notation: s = √p or √P̂ as Q64.96, S = `totalSupply`, L = position liquidity, `P·x` = ⌊⌊x·s/2^96⌋·s/2^96⌋
(`valueToken0Down`) or the ⌈⌉ twin (`valueToken0Up`). Default (code-style): round in the LP's favour; among
LPs, round against the one acting (depositor, withdrawer) and for the ones staying.

| Function | Computes | Rounding, who it favours | Spec | Replaces |
|---|---|---|---|---|
| `requireWithinDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps)` | gap = \|s − ŝ\|; revert `Drift` if gap > ŝ or ⌈gap·(s + ŝ)/ŝ⌉·10⁴ > maxDriftBps·ŝ. Equivalent to \|p/P̂ − 1\| = gap·(s+ŝ)/ŝ² ≤ bps/10⁴ | ⌈⌉ toward reverting: protects the other LPs from a deposit or withdrawal priced at a stale P̂ | §2.5 Drift guard (#24) | `_requireNoDrift` |
| `requireRebalanceCostWithinCap(cost, vaultValueBefore, maxRebalanceCostBps)` | revert `RebalanceCostTooHigh(cost, V)` if cost·10⁴ > V·bps | inputs already round against the curator (cost ⌈⌉, V ⌊⌋); equality passes (cap 0 allows a 0-cost roll) | §2.5 Rebalances (#23) | inline check in `_rebalance` |
| `amountsValueDown(amounts, s)` | P·amount0 (⌊⌋) + amount1 | ⌊⌋: a deposit is worth less (fewer shares, favours existing LPs); collected fees book lower (curator fees down) | §2.5 unit of account | `NetMath.value0(x, s, false) + y` |
| `vaultValueDown(holdings, s)` | `NetMath.positionValue(L, lo, hi, s)` (v4 amount deltas ⌊⌋, token0 ⌊⌋) + `amountsValueDown(idle, s)` | ⌊⌋. As the rebalance cap's V: stricter cap (against the curator). As exit V: lower H, lower fee (LP). As the deposit's V before: slightly more shares for the depositor (≤ 1 wei of value per rounding, the one depositor-favouring direction; see simplification 3) | §2.5 H, #23 V | `_vaultValue` |
| `sharesForDepositDown(depositValue, vaultValueBefore, S)` | S = 0: shares = depositValue (1 share = 1 wei of token1 at P̂); else ⌊depositValue·S/V⌋ | ⌊⌋: favours existing LPs. S > 0 with V = 0 reverts (mulDiv by 0); unreachable while L = 0 ⇔ S = 0 | §2.5 shares at P̂ | inline in `_deposit` |
| `redeemedHoldingsDown(holdings, redeemed, S)` | ⌊L·redeemed/S⌋, ⌊idle_i·redeemed/S⌋; range copied | ⌊⌋: favours the LPs who stay; the last exit (redeemed = S) takes everything exactly | §2.5 Emergency exit (in-kind, pro rata) | first half of `_redeem` |
| `feeInTokensDown(fee, redeemed, ŝ)` | v = ⌈P̂·r0⌉ + r1; fee' = min(fee, v); fee_i = ⌊r_i·fee'/v⌋ | v ⌈⌉ and fee_i ⌊⌋: the split never exceeds the fee or the amounts (LP) | §2.5 "takes the fee in tokens ... caps it" | `NetMath.splitFee` |
| `swapCostAtHatUp(swapDelta, ŝ)` | paid = ⌈P̂·paid0⌉ + paid1; received = ⌊P̂·recv0⌋ + recv1; max(paid − received, 0) | cost ⌈⌉: more cost booked to the curator side and a stricter cap (LP) | §2.5 Rebalances | `_swap` valuation |
| `amountsPaidIn(callerDelta, feesAccrued)` | per token −(callerDelta − feesAccrued) | exact | v4 `modifyLiquidity` deltas | inline in `_addLiquidity` |
| `amountsOwedToVault(delta)` | per token max(delta, 0) | exact | v4 sign convention (+ = owed to caller) | `_takeToIdle` conditions |
| `amountsOwedByVault(delta)` | per token max(−delta, 0) | exact | v4 sign convention | `_swap` paid side |
| `secondsInsideGrowth(now, snapshot)` | now − snapshot mod 2^64 | exact | §2.4 inside values | `unchecked` in `_sync` |

Safety reasons (each `unchecked` block and each cast; in code they carry only the bare forge-lint line):

| Where | What | Why it is safe |
|---|---|---|
| `secondsInsideGrowth` | `unchecked { now − snapshot }` on `uint64` | Intended wrap: the hook's seconds-inside is a wrapping accumulator (like v4 fee growth); the true growth between two syncs is < 2^64 s, so the modular difference is exact. |
| `redeemedHoldingsDown` | `uint128(⌊L·redeemed/S⌋)` | redeemed ≤ S (checked by `_requireRedeemable` before), so the result ≤ L < 2^128. |
| `amountsPaidIn` | `uint256(−int256(principalDelta.amountN()))` ×2 | `callerDelta − feesAccrued` is checked int128 arithmetic (BalanceDelta `-`); adding liquidity makes each principal delta ≤ 0, so the negation (in int256, no overflow even at int128.min) is ≥ 0. |
| `amountsOwedToVault` | `uint256(int256(delta.amountN()))` ×2 | cast only inside `if (amountN > 0)`. |
| `amountsOwedByVault` | `uint256(−int256(delta.amountN()))` ×2 | cast only inside `if (amountN < 0)`; negation in int256 cannot overflow for an int128. |
| `requireWithinDrift` | checked `mulDivRoundingUp(gap, s + ŝ, ŝ) · 10⁴` | the early `gap > ŝ` revert bounds the quotient by ≈ 3ŝ < 2^162, ×10⁴ < 2^176; s + ŝ < 2^161. Valid for any cap < 300% (the cap is ≤ 10%). |
| `requireRebalanceCostWithinCap` | checked `cost·10⁴`, `V·bps` | real values are far below 2^242; an overflow would revert (the safe direction). |
| `NetVault._toLiquidityDelta` | `int256(uint256(uint128))`, then negated by callers | lossless widening; −(< 2^128) fits int256. Not flagged by forge-lint. |
| `NetVault._settleExit` | checked `redeemed − fee` | `feeInTokensDown` caps each fee_i at r_i. |
| `NetVault` idle `-=` | checked | `_payFromIdle` pays only what a liquidity add or swap took from idle; `_redeem` takes ⌊idle·r/S⌋ + what it just added. An underflow would be a bug and reverts. |

No first-depositor inflation: idle is tracked in `idleToken0/1`, not read from `balanceOf(this)`, so a direct
token donation does not move V; shares are non-transferable.

## Proposed model simplifications (for the gate; none implemented)

1. **Drift check form: compare ticks instead of prices.** Not recommended.
   - Current: `⌈|s − ŝ|·(s + ŝ)/ŝ⌉·10⁴ ≤ maxDriftBps·ŝ` with an early `gap > ŝ` revert.
   - Proposed: `|liveTick − hatTick| ≤ maxDriftTicks` (1 tick ≈ 1 bp).
   - Why simpler: no mulDiv, no early-out reasoning, one comparison.
   - Impact: P̂ is not a tick (rounded-up sqrt of a Q8 mean); flooring both to ticks moves the boundary by up
     to ~1 bp either way, so the guard can pass at cap + 1 bp. `NetInvariant`'s exact `driftBypass` check needs
     a tolerance; caps become tick counts, not bps.
   - Risk: low-medium; the current form is exact, already documented and fuzzed. Keep it.
2. **Rebalance cost measurement.**
   - 2a. **Read P̂ once per rebalance** (for V before and for the swap cost). Recommended.
     - Current: V uses P̂ read before the swap; the cost reads P̂ again after the swap.
     - Why simpler: one price for both sides of the cap; one hook call fewer.
     - Impact: none when L > 0 (the sync's poke already ran the hook's `_touch` this block, and `_touch`
       runs once per block, so the swap cannot close a window). With L = 0 the swap's touch can close a
       window; then S = 0 (L = 0 ⇔ S = 0), a nonzero cost already reverts in `rebalanceCostPerShareUp`, so no
       fee or cap outcome changes.
     - Risk: none found.
   - 2b. **Cost as V(P̂) before − V(P̂) after the whole rebalance.** Not recommended.
     - Why simpler on paper: drops `swapCostAtHatUp` and the delta sign split.
     - Impact: the new position is valued at P̂ while its tokens went in at the live price, so V after
       moves with the range shape and p vs P̂, not only with the swap: an honest roll can show a "cost", and a
       curator can shape ranges to show a gain that offsets a bad swap.
     - Risk: high (gameable). Keep the per-swap measurement.
3. **Deposit share math.** None worthwhile.
   - Current: S = 0 → shares = value; else ⌊value·S/V_before⌋, both at P̂ after the sync collected fees.
   - Candidates looked at: virtual shares/offset (ERC-4626 style) is not needed (no donation path, see
     above); valuing V_before up (⌈⌉) would remove the one depositor-favouring rounding, but it changes the
     scenario by ≤ 1 share-wei and adds a second valuation function; L-based shares would misprice idle.
   - Optional: `vaultValueUp` for the deposit's V_before (≤ 1 wei per deposit toward existing LPs). Low value.
4. **The sync guard (`liquidity() == 0 → return`).** None worthwhile.
   - It is required: v4 reverts a zero-delta poke on an empty position, and there is nothing to accrue.
     `VaultIdx.accrue`'s own `S = 0` guard is unreachable from the vault (L > 0 ⇒ S > 0) but the accountant's
     preview shares it; keep both.
5. **Drop the ERC20 base for the non-transferable share.** For decision.
   - Current: `NetVault is ERC20` (solmate); `transfer`/`transferFrom` revert, but `approve`, `allowance`,
     `permit`, `nonces`, `DOMAIN_SEPARATOR` stay in the ABI with no use.
   - Proposed: own `balanceOf`/`totalSupply` and `_mint`/`_burn`, keep `name`/`symbol`/`decimals` and the
     `Transfer` event for wallets and indexers.
   - Why simpler: one interface (`NetVault is INetVault`, no `INetVaultCore`), errors and events back on the
     contract, smaller bytecode, no dead approval/permit surface.
   - Impact: no accounting change; integrators that call `approve`/`permit` (none known) break.
   - Risk: low; a minimal share token is ~30 lines that must emit `Transfer` correctly.

## Work split (phase 1)

Frozen for phase 1: `src/interfaces/INetVault.sol` and the `VaultMath` signatures, structs and NatSpec. Any
change goes through the coordinator. All agents follow the comment ban in the files they create or rewrite.
Prototype bodies (old formulas, passes 133/133):
`/private/tmp/claude-504/-Users-devaf-woerk-hookathon-research-net-hook/64792218-4bc2-4037-a94b-5f9ea0462a73/scratchpad/VaultMath.proto.sol`.

- **A: `src/vault/VaultMath.sol` + `test/VaultMath.t.sol`.** Fill the bodies (the prototype is the reference;
  write them readably), delete `NotImplemented`. Tests fuzz every function against verbatim copies of the old
  inline formulas (as `test/VaultIdx.t.sol` does) and pin the edges: drift at exactly the cap, gap > ŝ,
  cost equal to the cap, cap 0, S = 0 shares, redeeming all shares returns all holdings, fee capped at the
  amounts, delta sign splits incl. int128.min/max. Decide with the coordinator whether `NetMath.splitFee`
  is deleted (then `feeInTokensDown` holds the body).
- **B: `src/NetVault.sol`.** Final rewrite against the frozen `INetVault` and `VaultMath`: flows as the named
  steps above, no comments, Units internally. Recover the gas and size of the table above (read `liquidity()`
  once per action, avoid re-building `VaultHoldings`). Behaviour must stay wei-exact
  (`test_scenario_matchesBase`), incl. the read order of P̂ (unless simplification 2a is approved).
- **C: tests** (`test/NetVault.t.sol`, `test/NetInvariant.t.sol`, `test/NetAccountant.t.sol`,
  `test/BatchExecutor.t.sol`, `test/utils/*`). Phase 0 added only shims (renamed getters,
  `INetVault.X.selector`, `NetAccountant(address(vault.accountant()))`, `.totalValueAtHat().raw()`). Port to
  the new names properly: hold the vault as `INetVault` where only the ABI is used, type reads with Units,
  rename test helpers that mirror the old names (`REBAL_BPS`, `_sHat`), add tests for the new error args
  (`DriftCapTooHigh(uint16)`). New tests and helpers follow the comment ban.
- **D: `ts/**` and `script/**`.** Regenerate the SDK ABI; apply the renames above in `sdk`, `ui`, `cli` and
  their tests; scripts already compile (only `accountant()`'s type changed); check `script/smoke7702.sh`.

Phase 2 (integration): `docs/exit-flow.md` and spec §2.5 to the new names (`_syncIndices`,
`requireWithinDrift`, `maxDriftBps`, `maxRebalanceCostBps`), final sizes and gas in this doc,
`docs/accountant-design.md` cross-references.

Acceptance: `forge build` and `forge test` green; `test_scenario_matchesBase` unchanged to the wei; NetVault
under 24,576 B; the comment check in `docs/code-style.md` prints nothing.

## Open questions

1. Approve the renames beyond the requested ones: `totalValue → totalValueAtHat` (typed `Token1`),
   `lvrInsideSnapX128 → lvrInsideSnapshot` (typed), `secondsInsideSnap → secondsInsideSnapshot`, the three
   error renames (new selectors) and the `DriftCapTooHigh(uint16)` argument?
2. Keep the `INetVaultCore` / `INetVault` split, or adopt simplification 5 (drop the ERC20 base)?
3. The ban as written removes contract, library, interface and struct headers (NatSpec only on public
   functions, events, errors, public state variables). Confirm, or allow a one-line `@title` header.
4. Adopt simplification 2a (read P̂ once per rebalance)?
5. Should agent C strip comments from the existing test files it ports, or only keep new tests comment-free?
6. Gas/size budget for phase 1 (proposed: within +0.5% of the pre-rollout scenario gas).
