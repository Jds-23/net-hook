# Net hook — Foundry build

Uniswap v4 hook that meters realised LVR per range, so a curator's performance fee can be charged on
fees − LVR above a full-range benchmark. Design: `../fixes/net-v2-spec.md`.

## Status
| Phase | Scope (spec §) | State |
|---|---|---|
| 1 | Meter: window-mean accumulator, `_touch`/`_close` (2.3), registered ticks + `lvrGrowthInside` (2.4, 2.7), `LvrMath` (2.1) | done, tested |
| 2 | Benchmark index Φ_G, exit stub, short-hold rule, hurdle + HODL cap, exit fee via `afterRemoveLiquidityReturnDelta` (2.4–2.6) | done, tested (branch `feat/phase-2-exit-fee`) |
| 3 | Per-account vault accounting, curator range cap, invariant runs, Unichain Sepolia deploy, demo | todo |

## Run
```
forge test                                              # needs ../.venv/bin/python for the ffi oracle
forge test --mt test_gas_firstTouch --isolate -vvvv     # real per-tx gas of the hook frames
```

## Tests
- `LvrMath.t.sol`: increment vs a Python big-int + 80-digit Decimal oracle (`script/ref/lvr_ref.py`) via ffi;
  never below exact, within 1e-9; extremes don't overflow; floorDiv/floorTick.
- `NetMath.t.sol`: Φ_G fee increment rounds up and saturates instead of reverting; exit stub vs an 80-digit
  Decimal oracle (`script/ref/stub_ref.py`) via ffi, never below exact, within 1e-12 plus √P rounding;
  τ = 0 / W − 1, partial vs rate branch; expected-LVR booking.
- `NetHook.t.sol` (phase 2): Φ_G + Λ_G equals feeGrowthGlobal1 exactly with token1-only fees, and tracks a
  real full-range position; account opening, PERF cap, deposit checkpoints; curator net equals the fees v4
  actually pays; stub wiring in and out of range; short-hold switch at MIN_HOLD − 1 / MIN_HOLD and
  intra-window JIT; exit fee: same-block add + remove pays 0, never-in-range pays 0, held move with H < 0
  pays 0, noise flow pays within bounds, two half exits == one full exit, and a fuzz checking the charged
  fee against the rule, ≤ PERF·φ·H.
- `NetHook.t.sol` (phase 1): differential fuzz of the whole meter (global LVR, seconds, mean, `lvrGrowthInside`,
  `secondsInside`) against a first-principles per-second integration of the price path; first-touch guard;
  multi-window gaps; crossing registered ticks; registration refcounts and deregistration.
  Mutation check: attributing a window to the new mean instead of the previous one fails both tests.

## Gas (isolated transactions, hook frame only)
| Path | Gas |
|---|---|
| beforeSwap, first touch in block | 9,641 |
| beforeSwap, later in same block | 4,320 |
| beforeSwap, window close, steady state | 54,954 (once per 10 min per pool; phase 1: 35,405, +Φ_G: 2 `extsload` + 3 SSTOREs) |
| beforeSwap, very first window close of a pool | 126,581 (one-time: storage goes from zero to nonzero) |

## Deviations from the spec
- `afterInitialize` seeds `cum` with the initial tick from the window start. The spec's `cum = 0` would drag
  the first window mean toward tick 0.
- `Meter` packs `uint40 lastBlock` and `uint16 window` (per-pool W from the fee tier) into the hot slot.
- Registration is opt-in via `hookData = 0x01` on add; per-curator range cap not enforced yet.
- `secondsGlobal` counts closed windows, including untouched ones.
- Phase 2 accounts are per v4 position (key = owner, range, salt), opened by register hookData
  `0x01 ++ abi.encode(curator, perfBps)` on a fresh position only. Phase 3 moves them to vault accounts.
- Accounts keep fees and LVR apart (`accFeeC`, `accLvrC`, `accFeeF`, `accLvrF`) and crystallise them whenever
  liquidity changes, since the short-hold rule replaces only the LVR part. The spec has a single `accruedF`.
- Short-hold curator seconds = closed-window seconds inside since entry + the open span (τ + W/2) if in
  range, capped at the hold. The spec's closed-window seconds alone book 0 for a JIT inside one window.
  A short-hold exit books rate × seconds on the current liquidity, so adding during the hold over-books
  (LP-favouring).
- `hwmCarry` is scaled on partial exits but never set: phase 2 crystallises only on exit, and the
  remaining (1 − φ) keeps its un-reset accruals. Periodic crystallisation (phase 3) will set it.
- The exit crystallises in `beforeRemoveLiquidity`: removing a position's last liquidity clears its ticks
  in v4, so `feeGrowthInside` read in `afterRemoveLiquidity` is meaningless.
- The fee (token1 value) is split pro rata over the withdrawn amounts and paid as ERC6909 claims.
