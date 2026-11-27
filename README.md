# Net hook — Foundry build

Uniswap v4 hook that meters realised LVR per range, so a curator's performance fee can be charged on
fees − LVR above a full-range benchmark. Design: `../fixes/net-v2-spec.md`.

## Status
| Phase | Scope (spec §) | State |
|---|---|---|
| 1 | Meter: window-mean accumulator, `_touch`/`_close` (2.3), registered ticks + `lvrGrowthInside` (2.4, 2.7), `LvrMath` (2.1) | done, tested |
| 2 | Benchmark index Φ_G, exit stub, short-hold rule, hurdle + HODL cap, exit fee via `afterRemoveLiquidityReturnDelta` (2.4–2.6) | done, tested (branch `feat/phase-2-exit-fee`) |
| 3a | `NetVault`: per-LP accounts (benchmark, HODL cap, HWM per LP), exit fee on redemption, curator rebalance with swap cost booked at P̂ (2.5) | done, tested (branch `feat/phase-3-vault`) |
| 3b | Curator range cap (2.7), griefed-bitmap gas bound (4.9) | done, tested (branch `feat/phase-3b-cap`) |
| 3c | Invariant run (4.10, 4.8) | done (same branch) |
| 3d | Unichain Sepolia deploy | deployed 2026-11-21 (see Deployments) |
| 3e | Demo | todo |
| ts | TypeScript SDK and `net` CLI (viem, ox, incur), see `ts/README.md` | done (branches `feat/ts-1-scaffold` to `feat/ts-5-docs`) |

## Run
```
forge test                                              # needs ../.venv/bin/python for the ffi oracle
forge test --mt test_gas_firstTouch --isolate -vvvv     # real per-tx gas of the hook frames
forge script script/Deploy.s.sol --rpc-url https://sepolia.unichain.org            # fork dry run
forge script script/Deploy.s.sol --rpc-url https://sepolia.unichain.org \
  --broadcast --browser --sender <wallet address> --slow                         # browser wallet
script/deploy7702.sh [keystore account]   # current deployment: keystore EOA, 7702-batched, resumable
```
With `--browser` forge serves a signing page on localhost:9545 and asks the wallet to confirm each of the
17 transactions in order (`--slow` waits for each receipt). `--sender` must be the connected wallet, so
the simulation mints to it and makes it the vault's curator.
`Deploy.s.sol` mines the hook address (CREATE2 factory), deploys two mock tokens, test routers, a 5bp Net
pool with background liquidity and a `NetVault` (broadcaster = curator) with a first deposit. Env:
`POOL_MANAGER` (default Unichain Sepolia `0x00B036B58a818B1BC34d502D3fE730Db729e62AC`), `MIN_REGISTER_L`
(default 1e15).

## Deployments
Unichain Sepolia (chain 1301), 2026-11-23, `script/deploy7702.sh` (`script/Deploy7702.s.sol`), curator /
deployer `0x7b8D2fFc2d9eAe55142Ac2c8b71845Ae4de0604c`, an EOA delegated with EIP-7702 to `BatchExecutor`
`0x4843FeAaB1a828Bf2FdDc09DeE008FF982512b6a`. Every contract is created through the CREATE2 factory, in 3
transactions (executor, delegation + deploys, setup); deploy block 68496985. Emits `ExitFeeCharged`. The
2026-11-21 deployment (hook `0xB1697325daA6cc13Ac615d1Dbfc4919fd8f71f81`, old `ExitFee` event) is superseded.

| Contract | Address |
|---|---|
| PoolManager (Uniswap) | `0x00B036B58a818B1BC34d502D3fE730Db729e62AC` |
| V4Quoter (Uniswap) | `0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472` |
| StateView (Uniswap) | `0xc199f1072a74d4e905aba1a84d9a45e2546b6222` |
| NetHook (`minRegisterLiquidity` 1e15) | `0x196cC4B275F7D9778C504C5c815C1Da3aC231F81` |
| token0 (NTB, mock) | `0x12546E8fAc640881f5E1bA783Dc0f46b69541D76` |
| token1 (NTA, mock) | `0xFaAfD49aDE444981A23052b428e14fFe3e986328` |
| PoolModifyLiquidityTest | `0x4B19b8933D13710F36E058b656862776a450186B` |
| PoolSwapTest | `0x7d7AC71d302c291C1b9c64f6156Ef87560911375` |
| NetVault (±2000 ticks, PERF 20%) | `0x76057C0a2D75c43B5e1Ee1A9B08e685126C593cF` |

Pool: 5bp, tick spacing 10, id `0x178c7ee7946ac68474d70342eeb592aa8b9d09c3e668c059c1356dbf04f64c02`,
background liquidity 1e21 on ±60000; the vault's first deposit (1e20 of each token) is registered with the meter.

## Tests
- `LvrMath.t.sol`: increment vs a Python big-int + 80-digit Decimal oracle (`script/ref/lvr_ref.py`) via ffi;
  never below exact, within 1e-9; extremes don't overflow; floorDiv/floorTick.
- `NetMath.t.sol`: Φ_G fee increment rounds up and saturates instead of reverting; exit stub vs an 80-digit
  Decimal oracle (`script/ref/stub_ref.py`) via ffi, never below exact, within 1e-12 plus √P rounding;
  τ = 0 / W − 1, partial vs rate branch; expected-LVR booking.
- `NetInvariant.t.sol` (phase 3c): handler-driven invariant run over swaps, noise flow, time jumps, curated
  adds/removes on three hook accounts, vault deposits/withdrawals by two LPs and curator rebalances.
  Invariants: Σ fees taken ≤ Σ PERF·φ·max(0, H) at each exit; no swap reverts inside the hook; meter
  first-touch state consistent; vault solvent (idle ≤ balances, shares sum); no account or registration
  without liquidity. 256 runs × 100 depth (25,600 calls) clean; a fixed handler sequence proves the fee
  path is reached on both the hook and the vault.
- `NetHook.t.sol` (phase 3b): range cap per registrant, slot freed by the last removal; griefed-bitmap
  window close, gas per crossing.
- `NetVault.t.sol` (phase 3a): meter-only registration (no hook account), round trip, non-transferable
  shares, fees collected to idle, pro-rata shares; **differential fuzz**: a one-LP vault books the same
  net_c / net_f as a test-only reference model (`test/utils/NetRef.sol`, built from v4 `feeGrowthInside`
  and the hook's meter views only: benchmark index, `lvrGrowthInside`, P̂, stub, expected LVR) for the same
  L, range, flow and checkpoints; exit fee, excess and H equal the reference's; the reference is
  cross-checked against a hook-accounted twin position while the hook still keeps accounts; same-block, never-in-range and loss pay 0; partial == full; a late entrant is charged on its own
  H; fuzzed rule bounds with two LPs; rebalance books the swap cost exactly, re-registers ranges and keeps
  ℓ_f; roll-gaming: a per-position account on the new range charges its win, the vault's per-LP account
  nets the earlier loss and charges 0.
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

Vault, whole transaction (test gas report, includes the PoolManager and hook frames): deposit ≈ 573k,
withdraw ≈ 529k, rebalance with swap ≈ 791k (median). Sizes: NetHook 21.8 KB, NetVault 23.0 KB.

## Deviations from the spec
- `afterInitialize` seeds `cum` with the initial tick from the window start. The spec's `cum = 0` would drag
  the first window mean toward tick 0.
- `Meter` packs `uint40 lastBlock` and `uint16 window` (per-pool W from the fee tier) into the hot slot.
- Registration is opt-in via `hookData = 0x01` on add. The `MAX_RANGES_PER_CURATOR = 4` cap counts live
  registered ranges per registrant: the hookData curator, else the position owner (so meter-only
  registrations through a shared router all count against the router; vaults call the PoolManager
  directly). Over the cap the position is simply not registered. The cap does not stop sybil curators:
  `minRegisterLiquidity` (deploy parameter) and `MIN_WIDTH` are the real griefing cost.
- `lvrOutsideX128` is stored + 1 so its slot is never zero: the registrant pays the zero → nonzero write
  and a mean crossing costs ≈ 10.8k gas (was ≈ 28k on a never-crossed tick). With every tick spacing in
  ±5% registered (81 ranges, 51 ticks crossed at spacing 10) one window close costs ≈ +552k gas; the
  spec's 160–185k estimate assumed fewer ticks.
- `secondsGlobal` counts closed windows, including untouched ones.
- Phase 2 accounts are per v4 position (key = owner, range, salt), opened by register hookData
  `0x01 ++ abi.encode(curator, perfBps)` on a fresh position only. They remain for direct curated
  positions; pooled LPs use `NetVault`.
- `NetVault` does the per-LP accounting itself (the hook stays meter + Φ_G + views; the vault's position is
  registered meter-only), so the fee is paid on redemption in ERC20s rather than through the hook delta.
  The trust anchor is the vault's fixed code; there is no factory/registry yet.
- Vault shares are priced at P̂ while liquidity enters at the live price. When the two differ, a depositor
  gains or loses that gap against existing LPs (≈ 1e-6 relative in tests). Not yet guarded.
- Vault curator side is booked by per-share indices at each vault action; token0 fees are valued at the
  P̂ of the sync that collects them (the hook values them at its own checkpoints).
- Rebalance cost = value paid − value received in the curator's swap, at P̂, if positive (gains are not
  credited). It lowers the curator's fee but is a real LP loss; there is no cost cap.
- Vault shares are non-transferable (a transfer would move H and HWM between accounts).
- Accounts keep fees and LVR apart (`accFeeC`, `accLvrC`, `accFeeF`, `accLvrF`) and crystallise them whenever
  liquidity changes, since the short-hold rule replaces only the LVR part. The spec has a single `accruedF`.
- Short-hold curator seconds = closed-window seconds inside since entry + the open span (τ + W/2) if in
  range, capped at the hold. The spec's closed-window seconds alone book 0 for a JIT inside one window.
  A short-hold exit books rate × seconds on the current liquidity, so adding during the hold over-books
  (LP-favouring).
- `hwmCarry` is scaled on partial exits but never set (hook and vault): fees crystallise only on exit, and
  the remaining (1 − φ) keeps its un-reset accruals. Periodic crystallisation would set it.
- The exit crystallises in `beforeRemoveLiquidity`: removing a position's last liquidity clears its ticks
  in v4, so `feeGrowthInside` read in `afterRemoveLiquidity` is meaningless.
- The fee (token1 value) is split pro rata over the withdrawn amounts and paid as ERC6909 claims.
