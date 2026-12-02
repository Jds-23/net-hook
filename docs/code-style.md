# Solidity code style (math and accounting)

Conventions for Net's contracts. First applied to the accountant (`src/NetAccountant.sol`,
`src/accounting/`); to be rolled out to `NetVault` and `NetHook`. Background:
`../readable-defi-math.md`, outside this repo (Uniswap v4, Morpho, Aave, Solady patterns). Names and spec symbols:
the glossary in `docs/accountant-design.md`.

## Checklist

- [ ] **Units in the type or the name.** Core units use the value types in `src/types/Units.sol`:
  `Token1` (unit-of-account amount), `GrowthX128` (token1 per unit, wrapping index), `SqrtPriceX96`,
  `Shares`. Any other scaled value puts its scale and unit in the name: `liquiditySecondsPerShareX64`,
  `lvrRateX32`, `lastMeanTickQ8`, `windowSeconds`, `perfBps`. A raw `uint256` never carries a hidden scale.
- [ ] **A type means one unit.** Never wrap a token0 amount (or token0 fee growth) in `Token1` or
  `GrowthX128`, even for one line. Convert explicitly: `sqrtPriceHat.valueToken0Down(amount0)`.
- [ ] **Every mul/div names its rounding**, and a short comment or NatSpec line says who it favours:
  `mulDown`/`mulUp`, `proRataDown`/`proRataUp`, `valueToken0Down`/`Up`, `FullMath.mulDiv` (down) vs
  `mulDivRoundingUp`. Default for Net: round in the LP's favour (lower exit fee): curator fees down;
  LVR, costs, benchmark, ℓ_f, principal and the carry up; the fee itself down. Two deliberate exceptions,
  kept from `main`, round down in the curator's favour by < 1 unit: the LP's liquidity
  ⌊L · lpShares / totalSupply⌋ (`NetAccountant._lpLiquidity`, < 1 L) and the short-hold open span
  τ + ⌊W/2⌋ (`ExitFee.pnlShortHold`, < 1 s). Name any exception like these in its NatSpec.
- [ ] **Every `unchecked` block has a one-line reason** directly above it: either why it cannot
  overflow, or `// Intended wrap: ...` for modular indices. Keep the block as small as the reason.
- [ ] **Every narrowing or sign-changing cast that forge-lint flags and that is safe says why**, in two
  lines directly above it: `// casting to 'uint128' is safe because <one-line reason>` then
  `// forge-lint: disable-next-line(unsafe-typecast)`. A cast with no such reason is a bug or needs
  `SafeCast`. Applied to the accountant (`src/NetAccountant.sol`, `src/accounting/`, `src/types/`) and
  the math libraries (`NetMath`, `LvrMath`, `VaultIdx`); `NetVault` and `NetHook` follow in their rollout.
- [ ] **NatSpec states the formula and the spec section.** `@notice` says what and why in one or two
  lines; `@dev` gives the formula as the code computes it (with ⌊ ⌋ / ⌈ ⌉) and cites `spec §x.y`.
  A reader must be able to check the code against the spec without re-deriving it.
- [ ] **Named steps over in-place mutation.** State changes happen through named library steps on a
  storage pointer (`account.checkpoint(...)`, `account.mergeTopUp(...)`), each doing one thing the
  spec names. No helper silently mutates a memory struct that the caller later writes back.
- [ ] **Compute in memory, write each slot once.** A step that needs intermediate values (accrue,
  then zero; accrue, then scale) builds them in a memory struct and commits once. Writing 0 → x → 0
  costs a 20k SSTORE for nothing (measured: +43.7k gas on a top-up).
- [ ] **Views compute, mutators commit.** Every booking has a `view` that returns what it would write
  (`accruedSince`), so previews and multi-price quotes reuse it without writing.
- [ ] **No single-letter or cryptic names** (`p`, `c`, `t`, `e`, `x`, `b`, `sh`, `ls`, `lF`). Allowed
  only inside one short formula whose symbols are defined on the line above (e.g. a NatSpec formula),
  and for loop indices. Spec symbols go in a trailing comment: `benchmarkLiquidity // ℓ_f`.
- [ ] **Pure rules, thin contracts.** Formulas live in libraries with no state reads (testable alone);
  contracts read state, call the steps in order, and own access control and events.
- [ ] **Structs group what belongs together** (`Principal`, `VaultSide`, `BenchmarkSide`, `Valuation`,
  `Redemption`), so call sites pass meaning, not five positional `uint256`s.
- [ ] **Glossary pointer.** A contract or library header that uses spec symbols links the glossary
  (`docs/accountant-design.md`) or the spec section.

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
