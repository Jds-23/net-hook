# NetVault: readable rewrite (design)

The readable rewrite of `src/NetVault.sol`, after the accountant (`docs/accountant-design.md`). Style rules:
`docs/code-style.md`, including the **comment ban** (section "Comments"): vault code has no `//` comments and
NatSpec only on public items, so every formula, rounding direction, spec reference and safety reason lives
here, keyed by function name. Spec: `docs/net-v2-spec.md` §2.5 (vault rules: deposit, rebalances, drift guard,
emergency exit, exit fee). Exit flow: `docs/exit-flow.md`.

Status: implemented (phases 0–2). `INetVault`, `VaultMath` and `NetVault` are final; `forge test` is green,
`test_scenario_matchesBase` is unchanged to the wei, and both contracts are under 24,576 B.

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
The accountant's preview also uses `VaultMath.secondsInsideGrowth`, so both contracts take the same wrapping
difference of the seconds-inside snapshot.

## Storage layout

After the ERC20 slots (0–5):

| Slot | Variables | Written by |
|---|---|---|
| 6 | `tickLower` (int24), `tickUpper` (int24), `secondsInsideSnapshot` (uint64) | constructor, `_rebalance`, `_syncIndices`, `_snapshotRange` |
| 7, 8 | `idleToken0`, `idleToken1` | `_takeToIdle`, `_payFromIdle`, `_redeem` |
| 9–12 | `indices` (`VaultIndices`) | `_syncIndices`, `_chargeRebalanceCost` |
| 13 | `lvrInsideSnapshot` | `_syncIndices`, `_snapshotRange` |

Why `secondsInsideSnapshot` sits with the ticks: every action reads the tick slot before the sync writes the
snapshot (`positionKey()`), so the write finds the slot warm. Before packing it had a slot of its own, cold at
each sync. Measured on the fixed scenario: about 2.0k gas less per sync (no cold access), and about 19.1k less
when the sync writes a nonzero snapshot over zero (the slot is never zero now, because the ticks share it; the
scenario's top-up and partial withdraw show this saving). A rebalance also writes the new ticks and the snapshot
into one slot (−4.8k). The getter, its selector and the ABI are unchanged; only the slot moved. Nothing reads
the vault's storage by slot (`vm.load`, scripts).

## Sizes and gas

Sizes (runtime / initcode, EIP-170 limit 24,576 B; NetVault's initcode includes NetAccountant's) and gas of the
fixed scenario (`test_scenario_matchesBase`: top-up deposit, partial withdraw, rebalance, emergency withdraw):

| | NetVault | NetAccountant | top-up | partial withdraw | rebalance | emergency |
|---|---|---|---|---|---|---|
| before the rollout | 16,940 / 34,271 | 14,588 / 15,110 | 730,135 | 588,330 | 667,900 | 421,543 |
| phase 1 | 17,663 / 34,972 | 14,588 / 15,110 | 725,607 | 585,581 | 664,349 | 416,950 |
| phase 2 (final) | 17,632 / 35,013 | 14,660 / 15,182 | 706,741 | 566,313 | 660,015 | 414,903 |
| final vs before | +692 / +742 | +72 / +72 | −3.2% | −3.7% | −1.2% | −1.6% |

Gas moves by a few hundred between builds with no logic change: the metadata hash changes the deployed
addresses, and with them calldata and storage keys (phase 1 measured 725,819 / 585,635 / 664,779 / 417,125 on
its final commit). Phase 2's own changes: the slot packing (above) and `redeemedHoldingsDown` returning
`(liquidity, idle)` instead of a `VaultHoldings` (−84 B, −244 gas per exit: no range copy, one allocation
less). NetAccountant's +72 B: `_accrueSinceSync` reads the booked indices itself and returns them, the
`unchecked` block in `_uncollectedFees` is narrowed, and locals are named.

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
| redemption: L and idle owned by `redeemed` of S shares | `VaultMath.redeemedHoldingsDown` → `(redeemedLiquidity, redeemed)` | `uint128`, `TokenAmounts` |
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

SDK: `ts/packages/sdk` (generated ABI, `actions/vault.ts`, `actions/writes.ts`, `errors.ts`, tests),
`ts/packages/ui` (`Vault.tsx`, `Swap.tsx`), `ts/packages/cli` (`read.ts`) use the new names;
`script/smoke7702.sh` uses only unchanged signatures. The bindings are generated from the final build.

## Dispatch (`unlockCallback`)

```solidity
enum Action { Deposit, Withdraw, EmergencyWithdraw, Rebalance }
struct DepositArgs   { address lp; uint256 amount0Max; uint256 amount1Max; Shares minShares; }
struct ExitArgs      { address lp; Shares shares; address to; }            // Withdraw and EmergencyWithdraw
struct RebalanceArgs { int24 newTickLower; int24 newTickUpper; SwapParams swapParams; }
```

Each entry point encodes once: `poolManager.unlock(abi.encode(Action.X, args))`. Every args struct is static
(SwapParams is `bool, int256, uint160`), so the encoding is the action word followed by the struct's words in
place, and the callback decodes `abi.decode(data[:32], (Action))`, then `abi.decode(data[32:], (XArgs))`. A
dynamic field in an args struct would break this layout (it would need `abi.encode(action, abi.encode(args))`).
`abi.decode` reverts on an out-of-range enum value, and only the vault encodes, so the old trailing `revert()`
is gone: the last branch is `EmergencyWithdraw`. The two exits share `ExitArgs` (identical fields) and
`_unlockExit`; results return as `abi.encode(TokenAmounts)`, which is the same bytes as `(uint256, uint256)`.

Before dispatching, the callback reads the position's liquidity once, runs the sync and builds the holdings:

```solidity
uint128 positionLiquidity = liquidity();
SqrtPriceX96 sqrtPriceHat = _syncIndices(positionLiquidity);
VaultHoldings memory holdings = _holdings(positionLiquidity);
```

Every flow takes `holdings` and `sqrtPriceHat` from here as arguments; none reads `liquidity()` or P̂ again.

- **One P̂ per action.** `_syncIndices` reads P̂ once (after the poke when L > 0) and returns it. The value is
  the one every later step of the action would read: with L > 0 the poke has run the hook's `_touch` for this
  block, and `_touch` meters once per block (`lastBlock == block.number` returns), so no later pool call in
  the same unlock (liquidity add or removal, swap, pay, take) can close a window and move P̂. With L = 0 the
  read happens before any pool call of the unlock: a deposit values at that P̂, as the old code, which read
  P̂ before its liquidity add; a rebalance is simplification 2a (below); an exit cannot run (L = 0 ⇔ S = 0).
- **Holdings stay valid until the flow changes them.** `holdings` is built after the sync, so it includes the
  fees the sync just took to idle; the poke does not change L. Each flow values and splits `holdings` before
  its first `_redeem`, `_removeAllLiquidity` or `_addLiquidity`, the only steps that change L or idle (apart
  from the sync). After those steps no flow reads `holdings` again, except `_rebalance`, which reads only
  `holdings.liquidity` to remove all of it.

## Flows (named steps)

**`_syncIndices(positionLiquidity)`** (every action, in `unlockCallback`):
1. L = 0 → return `_sqrtPriceHat()` (nothing to poke or accrue; see simplification 4).
2. `_modifyLiquidity(0)`: the poke; the hook's `_touch` meters this block, v4 returns the position's fees.
3. `_takeToIdle(collected)` → `fees`; `sqrtPriceHat = _sqrtPriceHat()` (read after the poke);
   `collectedFees = VaultMath.amountsValueDown(fees, P̂)`.
4. `hook.lvrGrowthInside(range)` → `lvrInsideNow`, `secondsInsideNow`.
5. `VaultIdx.accrue(updated, collectedFees, lvrInsideNow − lvrInsideSnapshot, VaultMath.secondsInsideGrowth(...), L, S)`
   on a memory copy of `indices`.
6. Write `indices`, `lvrInsideSnapshot`, `secondsInsideSnapshot` once each; return P̂.

**`deposit(amount0Max, amount1Max, minShares)`** → `_deposit(DepositArgs, holdings, sqrtPriceHat)`:
1. `sqrtPriceLive = _sqrtPriceLive()`; `VaultMath.requireWithinDrift(sqrtPriceLive, sqrtPriceHat, maxDriftBps)`.
2. `vaultValueBefore = VaultMath.vaultValueDown(holdings, sqrtPriceHat)`.
3. `paidIn = _addLiquidity(lp, amountsMax, sqrtPriceLive)`: `_liquidityForAmounts` at the live price →
   `ZeroLiquidity` if 0; `_modifyLiquidity(+L)`; `NotRegistered` unless the hook registered the position;
   `paidIn = VaultMath.amountsPaidIn(callerDelta, feesAccrued)`; `_pay` from the LP; `_takeToIdle(feesAccrued)`
   (0 right after the poke).
4. `holdings.liquidity == 0` (the vault was empty) → `_snapshotRange()`.
5. `depositValue = VaultMath.amountsValueDown(paidIn, sqrtPriceHat)`.
6. `minted = VaultMath.sharesForDepositDown(depositValue, vaultValueBefore, S)`.
7. `_requireMintable(minted, minShares)`: `ZeroShares`, `Slippage`.
8. `_mint(lp, minted)`.
9. `_bookDeposit`: `accountant.onDeposit(lp, paidIn, sqrtPriceHat, sharesBefore = balance − minted)` → ℓ_f;
   emit `Deposited`.

Why the live price is read once (step 1) and reused for the liquidity add (step 3): nothing between the two
reads swaps (the sync's poke has zero liquidity delta and does not move the price), so a second `getSlot0`
would return the same value.

Why `_snapshotRange` is a step of `_deposit` and not of `_addLiquidity`: only the deposit into an empty vault
and the reinvest after a rebalance start a new position, and both say so at the call site. Taking the
snapshot after `_addLiquidity`'s pay and take (instead of right after its `modifyLiquidity`, as the old code
did) reads the same values: `sync`, `settle` and `take` on the pool manager do not call the hook, so
`lvrGrowthInside` cannot change between the two points.

**`withdraw(shares, to)`** → `_withdraw(ExitArgs, holdings, sqrtPriceHat)`:
1. `sharesBefore = _requireRedeemable(lp, shares)` (`InsufficientShares` if 0 or above the balance).
2. `atHat = _valuationAt(holdings, sqrtPriceHat)` = `(√P̂, V(P̂))`.
3. `VaultMath.requireWithinDrift(_sqrtPriceLive(), sqrtPriceHat, maxDriftBps)`.
4. `charged = accountant.onWithdraw(lp, shares, sharesBefore, atHat)`.
5. `_settleExit(args, holdings, sqrtPriceHat, charged)`.

**`emergencyWithdraw(shares, to)`** → `_emergencyWithdraw(ExitArgs, holdings, sqrtPriceHat)`: as `withdraw`
without step 3; step 4 is `accountant.onEmergencyWithdraw(lp, shares, sharesBefore, atHat,
atLive = _valuationAt(holdings, _sqrtPriceLive()))`.

**`_settleExit`** (both exits):
1. `redeemed = _redeem(holdings, shares)`: `(redeemedLiquidity, redeemed) = VaultMath.redeemedHoldingsDown(holdings,
   shares, S)`; if `redeemedLiquidity > 0`, `_removeLiquidity` (`_modifyLiquidity(−ΔL)`, `_takeToIdle`) and add
   what it took to `redeemed`; idle −= redeemed.
2. `_burn(lp, shares)`.
3. `fee = VaultMath.feeInTokensDown(charged.fee, redeemed, sqrtPriceHat)`; `_send(curator, fee)`.
4. `paidOut = redeemed − fee`; `_send(to, paidOut)`.
5. Emit `ExitFee(lp, fee, E', H)` and `Withdrawn(lp, shares, paidOut)`.

**`rebalance(newTickLower, newTickUpper, swapParams)`** (curator only, `NotCurator`) → `_rebalance(RebalanceArgs,
holdings, sqrtPriceHat)`:
1. `vaultValueBefore = VaultMath.vaultValueDown(holdings, P̂)` (fees just collected by the sync included).
2. `_removeAllLiquidity(holdings.liquidity)` into idle.
3. `swapCost = amountSpecified == 0 ? 0 : _swapIdle(swapParams, P̂)`: `poolManager.swap`;
   `VaultMath.swapCostAtHatUp(swapDelta, P̂)` (the sync's P̂, simplification 2a);
   `_payFromIdle(VaultMath.amountsOwedByVault(swapDelta))`; `_takeToIdle(swapDelta)`.
4. `VaultMath.requireRebalanceCostWithinCap(swapCost, vaultValueBefore, maxRebalanceCostBps)`.
5. Write the new range.
6. `_reinvestIdle()`: if any idle, `_addLiquidity(address(this), idle, _sqrtPriceLive())` (live price read
   after the swap), then `_snapshotRange()`.
7. `_chargeRebalanceCost(swapCost)`: `indices.rebalanceCostPerShare += VaultIdx.rebalanceCostPerShareUp(cost, S)`.
8. Emit `Rebalanced`.

Why the reinvest always snapshots the new range: the vault holds liquidity only in its current range, and
step 2 removed all of it, so the position on the new range is empty before step 6 (also when the new range
equals the old one). Its inside LVR and seconds must count from now. With no idle to reinvest the vault ends
with L = 0; the next sync returns early, and the next deposit snapshots (deposit step 4).

**Views.** `totalValueAtHat()` = `VaultMath.vaultValueDown(_holdings(liquidity()), P̂)` (no uncollected fees;
the accountant's `previewExitFee` adds them). `positionKey()`, `liquidity()` as before.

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
| `redeemedHoldingsDown(holdings, redeemed, S)` → `(liquidity, idle)` | ⌊L·redeemed/S⌋, ⌊idle_i·redeemed/S⌋ | ⌊⌋: favours the LPs who stay; the last exit (redeemed = S) takes everything exactly | §2.5 Emergency exit (in-kind, pro rata) | first half of `_redeem` |
| `feeInTokensDown(fee, redeemed, ŝ)` | fee = 0 → (0, 0); v = ⌈P̂·r0⌉ + r1; v = 0 → (0, 0); fee' = min(fee, v); fee_i = ⌊r_i·fee'/v⌋ | v ⌈⌉ and fee_i ⌊⌋: the split never exceeds the fee or the amounts (LP) | §2.5 "takes the fee in tokens ... caps it" | `NetMath.splitFee` (deleted; `test/VaultMath.t.sol` keeps a verbatim copy as oracle) |
| `swapCostAtHatUp(swapDelta, ŝ)` | paid = ⌈P̂·paid0⌉ + paid1; received = ⌊P̂·recv0⌋ + recv1; max(paid − received, 0) | cost ⌈⌉: more cost booked to the curator side and a stricter cap (LP) | §2.5 Rebalances | `_swap` valuation |
| `amountsPaidIn(callerDelta, feesAccrued)` | per token −(callerDelta − feesAccrued) | exact | v4 `modifyLiquidity` deltas | inline in `_addLiquidity` |
| `amountsOwedToVault(delta)` | per token max(delta, 0) | exact | v4 sign convention (+ = owed to caller) | `_takeToIdle` conditions |
| `amountsOwedByVault(delta)` | per token max(−delta, 0) | exact | v4 sign convention | `_swap` paid side |
| `secondsInsideGrowth(now, snapshot)` | now − snapshot mod 2^64 | exact | §2.4 inside values | `unchecked` in `_sync` and in the accountant's `_accrueSinceSync` |

Why `feeInTokensDown` returns early twice: with fee = 0 there is nothing to split, and the early return skips
two mulDivs on every exit that pays no fee. With a redeemed value v = 0 (nothing redeemed, or token0 dust worth
0 at P̂ with no token1) the split would divide by 0; there is nothing to take the fee from, so the fee in
tokens is (0, 0). Both returns give the same result as the deleted `NetMath.splitFee`.

Safety reasons (each `unchecked` block and each cast; in code they carry only the bare forge-lint line):

| Where | What | Why it is safe |
|---|---|---|
| `secondsInsideGrowth` | `unchecked { now − snapshot }` on `uint64` | Intended wrap: the hook's seconds-inside is a wrapping accumulator (like v4 fee growth); the true growth between two syncs is < 2^64 s, so the modular difference is exact. |
| `redeemedHoldingsDown` | `uint128(⌊L·redeemed/S⌋)` | redeemed ≤ S (checked by `_requireRedeemable` before), so the result ≤ L < 2^128. |
| `amountsPaidIn` | checked `callerAmount − feeAmount` per token (int128), then `uint256(−int256(principal))` | The subtraction is checked int128 arithmetic, one token at a time (`_principalPaid`): an overflow panics (0x11), as the old code's per-token subtraction did. Adding liquidity makes each principal delta ≤ 0, so the negation (in int256, no overflow even at int128.min) is ≥ 0. |
| `amountsOwedToVault` | `uint256(int256(delta.amountN()))` ×2 | cast only after `amountN <= 0` returned 0. |
| `amountsOwedByVault` | `uint256(−int256(delta.amountN()))` ×2 | cast only after `amountN >= 0` returned 0; negation in int256 cannot overflow for an int128. |
| `requireWithinDrift` | checked `mulDivRoundingUp(gap, s + ŝ, ŝ) · 10⁴` | the early `gap > ŝ` revert bounds the quotient by ≈ 3ŝ < 2^162, ×10⁴ < 2^176; s + ŝ < 2^161. Valid for any cap < 300% (the cap is ≤ 10%). |
| `requireWithinDrift` | ŝ = 0 | With s > 0 the early `gap > ŝ` check reverts `Drift`. With s = ŝ = 0 the `mulDivRoundingUp` divides by 0 and reverts in FullMath. Unreachable: the hook sets P̂ at pool initialisation from the initial tick (`sqrtAtMeanUp`, > 0), and every v4 sqrt price is ≥ `MIN_SQRT_PRICE` > 0. |
| `requireRebalanceCostWithinCap` | checked `cost·10⁴`, `V·bps` | real values are far below 2^242; an overflow would revert (the safe direction). |
| `NetVault._toLiquidityDelta` | `int256(uint256(uint128))`, then negated by callers | lossless widening; −(< 2^128) fits int256. Not flagged by forge-lint. |
| `NetVault._settleExit` | checked `redeemed − fee` | `feeInTokensDown` caps each fee_i at r_i. |
| `NetVault` idle `-=` | checked | `_payFromIdle` pays only what a liquidity add or swap took from idle; `_redeem` takes ⌊idle·r/S⌋ + what it just added. An underflow would be a bug and reverts. |

No first-depositor inflation: idle is tracked in `idleToken0/1`, not read from `balanceOf(this)`, so a direct
token donation does not move V; shares are non-transferable.

## Model simplifications (decided at the phase 0 gate)

1. **Drift check form: compare ticks instead of prices.** Not adopted.
   - Current: `⌈|s − ŝ|·(s + ŝ)/ŝ⌉·10⁴ ≤ maxDriftBps·ŝ` with an early `gap > ŝ` revert.
   - Proposed: `|liveTick − hatTick| ≤ maxDriftTicks` (1 tick ≈ 1 bp).
   - Impact: P̂ is not a tick (rounded-up sqrt of a Q8 mean); flooring both to ticks moves the boundary by up
     to ~1 bp either way, so the guard can pass at cap + 1 bp. `NetInvariant`'s exact `driftBypass` check needs
     a tolerance; caps become tick counts, not bps.
   - Risk: low-medium; the current form is exact, documented and fuzzed.
2. **Rebalance cost measurement.**
   - 2a. **Read P̂ once per rebalance** (for V before and for the swap cost). Adopted.
     - Before: V used P̂ read before the swap; the cost read P̂ again after the swap.
     - Impact: none when L > 0 (the sync's poke already ran the hook's `_touch` this block, and `_touch`
       runs once per block, so the swap cannot close a window). With L = 0 the swap's touch can close a
       window; then S = 0 (L = 0 ⇔ S = 0), a nonzero cost already reverts in `rebalanceCostPerShareUp`, so no
       fee or cap outcome changes.
   - 2b. **Cost as V(P̂) before − V(P̂) after the whole rebalance.** Not adopted.
     - Impact: the new position is valued at P̂ while its tokens went in at the live price, so V after
       moves with the range shape and p vs P̂, not only with the swap: an honest roll can show a "cost", and a
       curator can shape ranges to show a gain that offsets a bad swap. Gameable.
3. **Deposit share math.** None adopted.
   - Current: S = 0 → shares = value; else ⌊value·S/V_before⌋, both at P̂ after the sync collected fees.
   - Virtual shares/offset (ERC-4626 style) are not needed (no donation path, see above); valuing V_before
     up (⌈⌉) would remove the one depositor-favouring rounding (≤ 1 wei per deposit), but changes the scenario
     by ≤ 1 share-wei and adds a second valuation function; L-based shares would misprice idle.
4. **The sync guard (`L == 0 → return`).** Kept.
   - It is required: v4 reverts a zero-delta poke on an empty position, and there is nothing to accrue.
     `VaultIdx.accrue`'s own `S = 0` guard is unreachable from the vault (L > 0 ⇒ S > 0) but the accountant's
     preview shares it; keep both.
5. **Drop the ERC20 base for the non-transferable share.** Not adopted (open question 1).
   - Current: `NetVault is ERC20` (solmate); `transfer`/`transferFrom` revert, but `approve`, `allowance`,
     `permit`, `nonces`, `DOMAIN_SEPARATOR` stay in the ABI with no use.
   - Proposed: own `balanceOf`/`totalSupply` and `_mint`/`_burn`, keep `name`/`symbol`/`decimals` and the
     `Transfer` event for wallets and indexers. One interface (`NetVault is INetVault`, no `INetVaultCore`),
     errors and events back on the contract, smaller bytecode, no dead approval/permit surface.
   - Impact: no accounting change; integrators that call `approve`/`permit` (none known) break.

## History

- Phase 0: comment ban, `INetVault`, `VaultMath` signatures, `NetVault` skeleton with enum dispatch; a
  prototype with the old inline formulas passed every test.
- Phase 1 (four agents): `VaultMath` bodies with tests that fuzz each rule against verbatim copies of the
  old formulas (`test/VaultMath.t.sol`); `NetVault` rewritten as named steps (liquidity and P̂ read once per
  action and passed to each flow, the live price reused between the drift guard and the liquidity add,
  simplification 2a, `_snapshotRange` moved out of `_addLiquidity`); tests and SDK ported to the new ABI.
- Phase 2 (integration): `secondsInsideSnapshot` packed with the ticks; `redeemedHoldingsDown` returns
  `(liquidity, idle)`; `NetMath.splitFee` and `NetMath.fullRangeLiquidity` deleted (tests keep oracle copies);
  the accountant's preview reuses `VaultMath.secondsInsideGrowth`; bindings regenerated; this doc brought up
  to date.

## Open questions

1. Keep the `INetVaultCore` / `INetVault` split, or adopt simplification 5 (drop the ERC20 base)?
2. The comment ban's diff check in the phase 2 brief
   (`rg --pcre2 '^\+.*(//(?!/| SPDX| forge-lint)|/\*)'`) also matches every added `///` line, because
   `.*` lets the match start at the second slash. A check that skips NatSpec:
   `rg --pcre2 '^\+.*(?<![/:])//(?!/| SPDX| forge-lint)|^\+.*/\*'`. Adopt it in `docs/code-style.md`?
