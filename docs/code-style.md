# Solidity code style (math and accounting)

Conventions for Net's contracts. First applied to the accountant (`src/NetAccountant.sol`,
`src/accounting/`); being rolled out to `NetVault` (`docs/vault-design.md`), then `NetHook`. Vault and hook
code also follow the comment ban below. Background:
`../readable-defi-math.md`, outside this repo (Uniswap v4, Morpho, Aave, Solady patterns). Names and spec symbols:
the glossary in `docs/accountant-design.md`.

## Checklist

- [ ] **Units in the type or the name.** Core units use the value types in `src/types/Units.sol`:
  `Token1` (unit-of-account amount), `GrowthX128` (token1 per unit, wrapping index), `SqrtPriceX96`,
  `Shares`. Any other scaled value puts its scale and unit in the name: `liquiditySecondsPerShareX64`,
  `lvrRateX32`, `lastMeanTickQ8`, `windowSeconds`, `perfBps`. A raw `uint256` never carries a hidden scale.
- [ ] **A type means one unit.** Never wrap a token0 amount (or token0 fee growth) in `Token1` or
  `GrowthX128`, even for one line. Convert explicitly: `sqrtPriceHat.valueToken0Down(amount0)`.
- [ ] **Every mul/div names its rounding**, and a short comment or NatSpec line (vault and hook code: the
  design doc's rounding table) says who it favours:
  `mulDown`/`mulUp`, `proRataDown`/`proRataUp`, `valueToken0Down`/`Up`, `FullMath.mulDiv` (down) vs
  `mulDivRoundingUp`. Default for Net: round in the LP's favour (lower exit fee): curator fees down;
  LVR, costs, benchmark, ℓ_f, principal and the carry up; the fee itself down. Two deliberate exceptions,
  kept from `main`, round down in the curator's favour by < 1 unit: the LP's liquidity
  ⌊L · lpShares / totalSupply⌋ (`NetAccountant._lpLiquidity`, < 1 L) and the short-hold open span
  τ + ⌊W/2⌋ (`ExitFee.pnlShortHold`, < 1 s). Name any exception like these in its NatSpec.
- [ ] **Every `unchecked` block has a one-line reason**: either why it cannot overflow, or "intended
  wrap" for modular indices. Keep the block as small as the reason. Accountant and math libraries: the
  reason is a comment directly above the block. Vault and hook code: the reason is a row in the design
  doc's safety table (`docs/vault-design.md`), and the block sits in a function whose name says what it
  computes (`VaultMath.secondsInsideGrowth`).
- [ ] **Every narrowing or sign-changing cast that forge-lint flags and that is safe says why.** A cast
  with no such reason is a bug or needs `SafeCast`. Accountant (`src/NetAccountant.sol`,
  `src/accounting/`, `src/types/`) and math libraries (`NetMath`, `LvrMath`, `VaultIdx`): two lines
  directly above it, `// casting to 'uint128' is safe because <one-line reason>` then
  `// forge-lint: disable-next-line(unsafe-typecast)`. Vault and hook code: only the bare
  `// forge-lint: disable-next-line(unsafe-typecast)` line; the reason is a row in the design doc's
  safety table, keyed by function name.
- [ ] **The formula and the spec section are written down.** A reader must be able to check the code
  against the spec without re-deriving it. Accountant and math libraries: `@notice` says what and why
  in one or two lines; `@dev` gives the formula as the code computes it (with ⌊ ⌋ / ⌈ ⌉) and cites
  `spec §x.y`. Vault and hook code: the design doc's per-function table holds the formula, the rounding
  and the spec section; NatSpec on public items says only what they do.
- [ ] **Named steps over in-place mutation.** State changes happen through named library steps on a
  storage pointer (`account.crystallise(...)`, `account.mergeTopUp(...)`), each doing one thing the
  spec names. No helper silently mutates a memory struct that the caller later writes back.
- [ ] **Compute in memory, write each slot once.** A step that needs intermediate values (accrue,
  then zero; accrue, then scale) builds them in a memory struct and commits once. Writing 0 → x → 0
  costs a 20k SSTORE for nothing (measured: +43.7k gas on a top-up).
- [ ] **Views compute, mutators commit.** Every booking has a `view` that returns what it would write
  (`accruedSince`), so previews and multi-price quotes reuse it without writing.
- [ ] **No single-letter or cryptic names** (`p`, `c`, `t`, `e`, `x`, `b`, `sh`, `ls`, `lF`). Allowed
  only inside one short formula whose symbols are defined on the line above (e.g. a NatSpec formula),
  and for loop indices. Spec symbols go in a trailing comment (`benchmarkLiquidity // ℓ_f`) in the
  accountant, and in the design doc's glossary in vault and hook code.
- [ ] **Pure rules, thin contracts.** Formulas live in libraries with no state reads (testable alone);
  contracts read state, call the steps in order, and own access control and events.
- [ ] **Structs group what belongs together** (`Principal`, `VaultSide`, `BenchmarkSide`, `Valuation`,
  `Redemption`), so call sites pass meaning, not five positional `uint256`s.
- [ ] **Glossary pointer.** Accountant: a contract or library header that uses spec symbols links the
  glossary (`docs/accountant-design.md`) or the spec section. Vault and hook code has no headers; its
  design doc (`docs/vault-design.md`) is the pointer and lists every file it covers.

## Comments

Applies to the vault now (`src/NetVault.sol`, `src/vault/`, `src/interfaces/INetVault.sol` and the tests and
test helpers written for them) and to the hook in its rollout. The accountant (`src/NetAccountant.sol`,
`src/accounting/`, `src/interfaces/INetAccountant.sol`) and the math libraries still follow the older,
NatSpec-heavy rules in the checklist above.

- **No `//` and no `/* */` comments anywhere**: not in function bodies, structs, state variables,
  internal or private functions, or tests.
- **`///` NatSpec only on external and public functions, events, errors and public state variables**
  (`@inheritdoc` counts). No NatSpec on internal or private functions, structs, enums, constants, or on
  contract, library and interface headers. Internal library functions count as internal, including a
  library's API (`VaultMath`): no NatSpec; what they compute is a row of the design doc's per-function table.
- **Allowed tooling lines**: `// SPDX-License-Identifier: ...` and a bare
  `// forge-lint: disable-next-line(unsafe-typecast)`, with no reason line above it.
- **The "why" lives in the design doc** (`docs/vault-design.md`): the formula as computed with ⌊ ⌋ / ⌈ ⌉,
  the rounding direction and who it favours, the spec section, and the safety reason of every `unchecked`
  block and every cast, each keyed by function name.
- **Meaning goes into names and types**: rounding in the name (`proRataDown`, `swapCostAtHatUp`,
  `vaultValueDown`), units in the type (`Token1`, `SqrtPriceX96`, `Shares`, `GrowthX128`), steps as named
  functions (`_syncIndices`, `_settleExit`) instead of commented blocks.
- **Edits outside these files** (shims for a rename) add no comments either.

Check (must print nothing):

```
rg -n --pcre2 '^\s*//(?!/| SPDX| forge-lint)|/\*' src/NetVault.sol src/vault src/interfaces/INetVault.sol test/VaultMath.t.sol
```

## Solidity gotchas met while applying this

- `+=`, `-=` are not defined for user-defined operators: write `a = a + b`.
- `delete` does not apply to a user-defined value type: assign `Token1.wrap(0)`. Nested structs can be
  deleted whole (`delete account.vault`).
- forge-std's `Test` declares `struct Account` (StdCheats), which shadows any imported `Account` inside
  a test contract. That is why the accountant's struct is `AccountState`.
- Static structs ABI-encode like the flat tuple of their fields, so returning a struct instead of a
  tuple keeps the selector and the bytes (`cast` signatures still decode), but generated TS bindings
  change from arrays to objects.
- Units are `using ... global`: the operators and helpers work in every file that sees the type,
  with no `using` line.
