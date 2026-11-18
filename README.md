# Net hook — Foundry build

Uniswap v4 hook that meters realised LVR per range, so a curator's performance fee can be charged on
fees − LVR above a full-range benchmark. Design: `../fixes/net-v2-spec.md`.

## Status
| Phase | Scope (spec §) | State |
|---|---|---|
| 1 | Meter: window-mean accumulator, `_touch`/`_close` (2.3), registered ticks + `lvrGrowthInside` (2.4, 2.7), `LvrMath` (2.1) | done, tested |
| 2 | Benchmark index Φ_G, exit stub, short-hold rule, hurdle + HODL cap, exit fee via `afterRemoveLiquidityReturnDelta` (2.4–2.6) | todo |
| 3 | Per-account vault accounting, curator range cap, invariant runs, Unichain Sepolia deploy, demo | todo |

## Run
```
forge test                                              # needs ../.venv/bin/python for the ffi oracle
forge test --mt test_gas_firstTouch --isolate -vvvv     # real per-tx gas of the hook frames
```

## Tests
- `LvrMath.t.sol`: increment vs a Python big-int + 80-digit Decimal oracle (`script/ref/lvr_ref.py`) via ffi;
  never below exact, within 1e-9; extremes don't overflow; floorDiv/floorTick.
- `NetHook.t.sol`: differential fuzz of the whole meter (global LVR, seconds, mean, `lvrGrowthInside`,
  `secondsInside`) against a first-principles per-second integration of the price path; first-touch guard;
  multi-window gaps; crossing registered ticks; registration refcounts and deregistration.
  Mutation check: attributing a window to the new mean instead of the previous one fails both tests.

## Gas (isolated transactions, hook frame only)
| Path | Gas |
|---|---|
| beforeSwap, first touch in block | 9,641 |
| beforeSwap, later in same block | 4,320 |
| beforeSwap, window close, steady state | 35,405 (once per 10 min per pool) |
| beforeSwap, very first window close of a pool | 72,341 (one-time: storage goes from zero to nonzero) |

## Deviations from the spec
- `afterInitialize` seeds `cum` with the initial tick from the window start. The spec's `cum = 0` would drag
  the first window mean toward tick 0.
- `Meter` packs `uint40 lastBlock` and `uint16 window` (per-pool W from the fee tier) into the hot slot.
- Registration is opt-in via `hookData = 0x01` on add; per-curator range cap not enforced yet.
- `secondsGlobal` counts closed windows, including untouched ones.
