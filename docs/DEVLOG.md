# Net hook dev log

Uniswap v4 hook that meters realised LVR per range, so a curator's performance fee can be charged on
fees − LVR above a full-range benchmark. The hook is a meter only (no accounts, no fee, no return delta);
`NetVault` holds the shares and the v4 position, and its `NetAccountant` books the fee per LP from the
hook's views. Design: `docs/net-v2-spec.md`.

## Architecture
| Contract | Role |
|---|---|
| `NetHook` | Public LVR meter: per-pool and per-tick state, benchmark index Φ_G, range registration. No per-LP state, no fee, no return delta. |
| `NetVault` | Non-transferable shares, one v4 position (unlock callback), per-share curator indices (`_sync`), curator rebalance with its cost cap, drift guard, `emergencyWithdraw`, fee split and payout, all vault events. |
| `NetAccountant` | Per-LP accounts (benchmark ℓ_f, HODL basis, HWM carry), the exit-fee rule including the emergency worse-of, and the LP views `getLp`, `pendingPnlSinceEntry`, `pendingNet`, `previewExitFee`. Created by the vault constructor (CREATE from the vault, nonce 1); `onDeposit`, `onWithdraw` and `onEmergencyWithdraw` are vault-only (#32, exit split). |

## Status
| Phase | Scope (spec §) | State |
|---|---|---|
| 1 | Meter: window-mean accumulator, `_touch`/`_close` (2.3), registered ticks + `lvrGrowthInside` (2.4, 2.7), `LvrMath` (2.1) | done, tested |
| 2 | Benchmark index Φ_G, exit stub, short-hold rule, hurdle + HODL cap, exit fee via `afterRemoveLiquidityReturnDelta` (2.4–2.6) | done; the hook-side accounts and exit fee were removed in #17 (meter-only hook, fee in `NetVault`) |
| 3a | `NetVault`: per-LP accounts (benchmark, HODL cap, HWM per LP), exit fee on redemption, curator rebalance with swap cost booked at P̂ (2.5) | done, tested (branch `feat/phase-3-vault`) |
| 3b | Curator range cap (2.7), griefed-bitmap gas bound (4.9) | done, tested (branch `feat/phase-3b-cap`) |
| 3c | Invariant run (4.10, 4.8) | done (same branch) |
| 3d | Unichain Sepolia deploy | deployed 2026-11-21 (see Deployments) |
| 3e | Demo | todo |
| #17 | Meter-only hook: per-position accounts, exit fee, ERC6909 payout and the return-delta permission removed | done, tested |
| #18 | Redeploy of the meter-only hook and the capped vault (#23, #24); SDK and CLI updated | addresses mined and dry-run on a fork; broadcast pending (see Deployments) |
| #32 | Per-LP accounting split from `NetVault` into `NetAccountant` (EIP-170 headroom), pure move | done, tested; part of the pending #18 broadcast |
| exit split | Guarded and emergency exits as separate paths (`_withdraw` / `_emergencyWithdraw`, `onWithdraw` / `onEmergencyWithdraw`) instead of a flag and a live-price-0 sentinel; no behaviour change (`docs/exit-flow.md`) | done, tested (branch `refactor/split-emergency-exit`); not deployed |
| ts | TypeScript SDK and `net` CLI (viem, ox, incur), see `ts/README.md` | done (branches `feat/ts-1-scaffold` to `feat/ts-5-docs`) |

## Run
```
forge test                                              # ffi oracle needs python3 on PATH (stdlib only)
forge test --mt test_gas_firstTouch --isolate -vvvv     # real per-tx gas of the hook frames
forge script script/Deploy.s.sol --rpc-url https://sepolia.unichain.org            # fork dry run
forge script script/Deploy.s.sol --rpc-url https://sepolia.unichain.org \
  --broadcast --browser --sender <wallet address> --slow                         # browser wallet
script/deploy7702.sh [keystore account]   # current deployment: keystore EOA, 7702-batched, resumable
HOOK=… TOKEN0=… TOKEN1=… LP_ROUTER=… SWAP_ROUTER=… script/deploy7702.sh   # vault side only, onto a live pool (all five or none)
script/smoke7702.sh [keystore account]    # vault smoke: deposit, swap noise, rebalance, withdraw with a curator fee (~1 h 50 min)
```
With `--browser` forge serves a signing page on localhost:9545 and asks the wallet to confirm each of the
17 transactions in order (`--slow` waits for each receipt). `--sender` must be the connected wallet, so
the simulation mints to it and makes it the vault's curator.
`Deploy.s.sol` mines the hook address (CREATE2 factory), deploys two mock tokens, test routers, a 5bp Net
pool with background liquidity and a `NetVault` (broadcaster = curator) with a first deposit. Env:
`POOL_MANAGER` (default Unichain Sepolia `0x00B036B58a818B1BC34d502D3fE730Db729e62AC`), `MIN_REGISTER_L`
(default 1e15).

## Deployments
Unichain Sepolia (chain 1301), meter-only hook (#18), `script/deploy7702.sh` (`script/Deploy7702.s.sol`),
curator / deployer `0x7b8D2fFc2d9eAe55142Ac2c8b71845Ae4de0604c`, an EOA delegated with EIP-7702 to
`BatchExecutor` `0x4843FeAaB1a828Bf2FdDc09DeE008FF982512b6a`. Every contract is created through the CREATE2
factory with EOA-scoped salts, so the addresses below are fixed before the broadcast. The hook's permission
bits are `0x…1F80` (no `afterRemoveLiquidityReturnDelta`), so it has a new mined address. The mock tokens
and test routers do not depend on the hook and are reused from the 2026-11-23 deployment; batch A deploys
only the hook, batch B the vault (which creates its `NetAccountant`), the pool and the first deposit (1e20
of each token).

> Broadcast 2026-11-28 on Unichain Sepolia: batch A (hook, tokens, routers) `0x7179bf556759aca62baad01fa7e65fddc216c1512ff9e411e3ef0084acc1e81e` block 68946994; batch B (vault, pool, liquidity, deposit) `0x4e9a1393c408d7314d93b4ffe91e829676468e57ad2eb7a66beb02d802ea676f` block 68947006; registered add + remove smoke `0xa7b50f032f84943a0d736f26f2a290e191abb2ab0059c72d0c4a372c0bd7d620`.

| Contract | Address |
|---|---|
| PoolManager (Uniswap) | `0x00B036B58a818B1BC34d502D3fE730Db729e62AC` |
| V4Quoter (Uniswap) | `0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472` |
| StateView (Uniswap) | `0xc199f1072a74d4e905aba1a84d9a45e2546b6222` |
| NetHook (meter-only, `minRegisterLiquidity` 1e15) | `0x0220956e1ef24B75d55d7f29Ab37E0fd1d0d9F80` |
| token0 (NTB, mock) | `0x12546E8fAc640881f5E1bA783Dc0f46b69541D76` |
| token1 (NTA, mock) | `0xFaAfD49aDE444981A23052b428e14fFe3e986328` |
| PoolModifyLiquidityTest | `0x4B19b8933D13710F36E058b656862776a450186B` |
| PoolSwapTest | `0x7d7AC71d302c291C1b9c64f6156Ef87560911375` |
| NetVault (±2000 ticks, PERF 20%, `MAX_REBAL_COST_BPS` 50, `MAX_DRIFT_BPS` 50) | `0x6E2B0fEDf1e6dEfBe3A5d9eF170819dc71221f4e` |
| NetAccountant (created by the vault, CREATE nonce 1) | `0xFa77CD3f5077F9836C6fd3159B277eeb61166B3C` |

Pool: 5bp, tick spacing 10, id `0xec27831776b82010fc15d64e2f24341ddf6afdaa1b47b8a0d27386f336014e30`,
background liquidity 1e21 on ±60000; the vault's first deposit is registered with the meter.

First sponsored UI userOps (2026-11-28, `pnpm ui`). These are ERC-4337 v0.7 userOps from the demo EOA
`0x13e7739f3826f71eb723daea7f6538f7d160aacd`, delegated by 7702 to Kernel v3.3. The ZeroDev paymaster
`0x777777777777aec03fd955926dbf81597e66834c` paid the gas, and every userOp has `success` = true.

| Action | Block | txHash | userOpHash |
|---|---|---|---|
| Faucet (type-4 tx carrying the 7702 authorization) | 68994980 | `0xb26dd3eb31eee6998a336696d7e6a96ae53dae53b38b906d0a79840c7194623c` | `0x8fac80b5498449e421c0b485b2fccc77fa53007cd06c77c714243415961c4e4f` |
| Deposit | 68995033 | `0x61824b9a917785f87a86ef295cd0151a5eaffe0aca4db3ae22a2ce028e3a2f06` | `0x4e5e68572a5c2efddd8152ddc73ef1c02084c09e871c20edd068270915390cc6` |
| Swap | 68995052 | `0x3642543d02f72e3449fb5d991ea457b44613df99b1d9ccd3437c28e5ae9ea146` | `0x8b2bbfccfdd07c51a027db57e5ec22f956efab76d68aa5b5ce8f8a4420edf70a` |
| Withdraw (partial) | 68995095 | `0xe55cbfe305f8d346a6a58753eab7d1da8937516ad8a44a67e65c70b2e895c648` | `0xd0b8e8b790488827255073f078e718f83faa4d4fee1bf39556f7a165fe61879d` |

The withdraw came 62 s after the deposit, which is under `minHold`, so the exit fee followed the short-hold rule:
expected LVR stands in for realised LVR, and the fees earned are kept. The swap in between earned fees, so the
excess was positive. `ExitFee` reports fee0 1.51e14, fee1 1.48e14, excess 3.36e15 (whole account), hodlPnl 3.71e15.

Superseded (other ABIs; kept in the SDK's `superseded` list for old events only):
- 2026-11-23, deploy block 68496985: phase-2 hook `0x196cC4B275F7D9778C504C5c815C1Da3aC231F81` (per-position
  accounts, `ExitFeeCharged`, return-delta bit), vault `0x76057C0a2D75c43B5e1Ee1A9B08e685126C593cF`, pool
  `0x178c7ee7946ac68474d70342eeb592aa8b9d09c3e668c059c1356dbf04f64c02`.
- 2026-11-21: hook `0xB1697325daA6cc13Ac615d1Dbfc4919fd8f71f81`, vault `0xBeBc79EdD968d3C12ba24CeAA204174dA24dF197`
  (old `ExitFee` event).

Vault-side redeploy, 2026-12-02 (`NetVaultFactory` + Solady clones with immutable args, #50; pinned
`script/deploy7702.sh`, #52). Hooks, tokens, routers and pools unchanged; only batch B was sent.
- Prod (5bp, 600/3600/3600), hook `0xD1B868F1B6e08617712e0E9679b57D7b97B81f80`, pool
  `0x3981b8bf2934f6608a43df63d68d3f2c0db696044f45c364011d89096ee9edf7`: batch B
  `0x9125991640ad4ec687c5590cb6305355bd257a9a7b1db900595eb6433e4890c3` block 69379635. NetVault
  `0x9FF5Fa4DD2eFd4caf55f857D4d02b77ade013934`, NetAccountant `0xeDB2EDE5008A7Aa5Bc3b97ed802e3a9f31DE9D7A`,
  NetVaultFactory `0x383A1DB80B88b5C2E70E011B47536de0fEe2630F`, NetVault impl
  `0xc603879721A78d3E2A9820bF605f440201792b61`, NetAccountant impl `0xcfE26b20271eba7a5E82e54B15e6294a3977cD43`.
  Replaces vault `0x9dea821952c621DA225D33400345f72110c4671e` / accountant
  `0x476667BB292c74D44Ecc6A66E57A496fD9D91c80` (deploy block 69364106, now in `superseded`).
- Demo (30/30/60), hook `0xfAbB22D16e426bD5eD882f9eFA9F00EF15a29f80`, pool
  `0x1c5b83e03e0a909ef3dc683c37f55c9c8a36d4423aa55a050948450b5dd55b3d`, tokens
  `0x7303555587a25D57B565249943D13A2804Ae40FA` / `0xd44a725C2Ea88c42Cbcf7f83ACf20B8Ac61F3E18`, routers
  `0xFe49fdA2164B9715a79c2313502c328630cE1f17` (LP) / `0xc222F72a2B318C668eCb00B194bF2D2d9FEb95B3` (swap): batch B
  `0xb8b4d44fdfab4b1f064a8db22f700b02a035b14047c495e8728baefad0091c7f` block 69379707. NetVault
  `0x2A2f09B4018770D9f70f8F8a9CEeE4595118aCE0`, NetAccountant `0x0AceA1EA701C8A5eC29EF6Da820E8CD8E97eDf29`,
  NetVaultFactory `0x0A97FfFd978478af76CcE3Ecd512653101AC047b`, NetVault impl
  `0xc0F9438Aac85Ea38EE2C888f563d5B20659c1c23`, NetAccountant impl `0xCbE52D02576f3695b3677F7A13E3d0Fa57633cD2`.

## Tests
- `NetAccountant.t.sol` (#32): a fixed scenario (two LPs, a top-up after MIN_HOLD, a rebalance with a swap,
  a guarded partial exit, an emergency exit at +2% drift, a full exit) gives the same shares, ℓ_f, cost,
  tokens out, curator fees and `ExitFee` values as the vault before the split, hard-coded to the wei. The
  accountant sits at `computeCreateAddress(vault, 1)` and is wired to the vault, hook, pool and PERF. Its
  mutators (`onDeposit`, `onWithdraw`, `onEmergencyWithdraw`) revert `NotVault` for any other caller. The
  exit split left every hard-coded value unchanged. The vault, invariant and reference-model tests read the
  LP views from `vault.accountant()` with unchanged tolerances.
- `LvrMath.t.sol`: increment vs a Python big-int + 80-digit Decimal oracle (`script/ref/lvr_ref.py`) via ffi;
  never below exact, within 1e-9; extremes don't overflow; floorDiv/floorTick.
- `NetMath.t.sol`: Φ_G fee increment rounds up and saturates instead of reverting; exit stub vs an 80-digit
  Decimal oracle (`script/ref/stub_ref.py`) via ffi, never below exact, within 1e-12 plus √P rounding;
  τ = 0 / W − 1, partial vs rate branch; expected-LVR booking.
- `NetInvariant.t.sol` (phase 3c, ported in #17): handler-driven invariant run over swaps, noise flow,
  time jumps, registered direct adds/removes on three ranges, vault deposits/withdrawals by two LPs and
  curator rebalances. Invariants: Σ vault fees taken ≤ Σ PERF·φ·max(0, H) at each exit; the hook takes
  nothing (no ERC6909 claims minted on a direct remove, no tokens or claims held by the hook); no swap
  reverts inside the hook; meter first-touch state consistent; vault solvent (idle ≤ balances, shares
  sum); registration tracks positions (none without liquidity, the range cap counts live ranges, the vault
  uses one slot). 256 runs × 100 depth (25,600 calls) clean; a fixed handler sequence proves the vault
  fee path is reached and the same win on a direct position is charged nothing.
- `NetHook.t.sol` (phase 3b): range cap per registrant, slot freed by the last removal; griefed-bitmap
  window close, gas per crossing.
- `NetVault.t.sol` (phase 3a): meter-only registration (no hook account), round trip, non-transferable
  shares, fees collected to idle, pro-rata shares; **differential fuzz**: a one-LP vault books the same
  net_c / net_f as a test-only reference model (`test/utils/NetRef.sol`, built from v4 `feeGrowthInside`
  and the hook's meter views only: benchmark index, `lvrGrowthInside`, P̂, stub, expected LVR) for the same
  L, range, flow and checkpoints; exit fee, excess and H equal the reference's; same-block,
  never-in-range and loss pay 0; partial == full; a late entrant is charged on its own H; fuzzed rule
  bounds with two LPs; rebalance books the swap cost exactly, re-registers ranges and keeps ℓ_f;
  roll-gaming: a per-position account on the new range (the reference model on a direct position)
  charges its win, the vault's per-LP account nets the earlier loss and charges 0.
  Rebalance cost cap (#23): constructor bound (1,000 ok, 1,001 reverts); at b = ⌈cost·1e4/V⌉ the same
  swap passes with cap b and reverts with cap b − 1 (same cost and V in the error), and the passing one
  books the cost to net_c pro rata; a cap of 0 still allows a roll without a swap; a large dump above
  the default 50 bp reverts and moves nothing.
  Drift guard (#24): constructor bound (1,000 ok, 1,001 reverts). Deposit and withdraw pass 1 wei of √p
  inside the exact price bound and revert with `Drift` 1 wei outside, on both sides. The check is on
  price, not √p (+49 ticks passes, +50 reverts, −50 passes, −51 reverts). A fuzz against the exact bound
  on squares shows the guard is never lenient and never stricter than 1e-8 in p. The guard clears once P̂
  catches up. `emergencyWithdraw` equals `withdraw` at p = P̂, passes at ±2% drift for at least the fee at
  P̂, and charges more (H at the live price) when H binds. Fuzz and scenario tests that move the price
  one-sidedly swap it back to P̂ before a vault action. Invariant handlers: a deposit outside the cap
  either aligns the price first or must revert; a withdraw outside the cap must revert and then exits
  through `emergencyWithdraw`, bounded by PERF·φ·max(0, H) with the H it charged (from `ExitFee`).
  `invariant_driftGuard` checks that no guarded action passed outside the cap.
  HWM carry (#22): a top-up after MIN_HOLD crystallises the hurdle into `hwmCarry` and matches the
  reference model, and a top-up inside MIN_HOLD sets no carry. An under-water top-up pays less than
  the new lot alone while the loss lot has not recovered, and once it has, pays no less than the loss
  lot alone and no more than the two lots separately. After a partial exit the carry is scaled
  (rounded up) and the rest later pays its share of one full exit. A fuzz over random deposit, top-up
  and partial-withdraw sequences checks the vault against NetRef (net_c, net_f, carry, excess, fee)
  at tolerance 1e9. Invariant: only a top-up sets the carry, and an exit never raises it.
- `NetHook.t.sol` (meter only, #17): no return-delta permission (flags and mined address); the remove
  callback returns a zero delta; a registered position opened with the old curator hookData gets exactly
  what an unregistered twin gets after a win, and no claims are minted; a top-up and a partial remove of a
  registered range write no hook storage; hookData registrant (`0x01 ++ abi.encode(curator)`, old
  `(curator, perfBps)` encoding accepted, zero falls back to the owner).
- `NetHook.t.sol` (phase 2): Φ_G + Λ_G equals feeGrowthGlobal1 exactly with token1-only fees, and tracks a
  real full-range position. (The phase-2 account, stub, short-hold and exit-fee tests now run against
  `NetVault` and `test/utils/NetRef.sol`.)
- `NetHook.t.sol` (phase 1): differential fuzz of the whole meter (global LVR, seconds, mean, `lvrGrowthInside`,
  `secondsInside`) against a first-principles per-second integration of the price path; first-touch guard;
  multi-window gaps; crossing registered ticks; registration refcounts and deregistration.
  Mutation check: attributing a window to the new mean instead of the previous one fails both tests.

## Gas (isolated transactions, hook frame only)
| Path | Gas |
|---|---|
| beforeSwap, first touch in block | 9,580 |
| beforeSwap, later in same block | 4,259 |
| beforeSwap, window close, steady state | 54,963 (once per 10 min per pool; phase 1: 35,405, +Φ_G: 2 `extsload` + 3 SSTOREs) |
| beforeSwap, very first window close of a pool | 126,590 (one-time: storage goes from zero to nonzero) |

Vault, whole transaction (includes the PoolManager, hook and accountant frames). Fixed scenario in
`test/NetAccountant.t.sol`, before → after the #32 split: top-up deposit 722,463 → 726,931 (+0.6%), partial
withdraw 574,585 → 580,524 (+1.0%), rebalance 667,577 → 667,499, emergencyWithdraw (full exit, two fee
evaluations) 417,145 → 419,267 (+0.5%). Test gas report medians (fuzzed mix, so only roughly comparable):
deposit 626,739 → 631,520, withdraw 431,655 → 440,782, emergencyWithdraw 479,534 → 484,635, rebalance
676,160 → 687,094.

Exit split (same fixed scenario, after #32 → after the split): top-up deposit 726,931 → 727,036, partial
withdraw 580,524 → 580,822 (+0.05%), rebalance 667,499 → 667,559, emergencyWithdraw 419,267 → 409,440
(−2.3%: the hurdle totals and their hook reads now run once for both fee prices, not once per price).

Sizes (`forge build --sizes`, runtime / initcode; EIP-170 limit 24,576 B, EIP-3860 initcode limit 49,152 B):
| Contract | Before #32 | After #32 | After the exit split |
|---|---|---|---|
| NetHook | 14,310 / 15,068 | 14,310 / 15,068 | 14,310 / 15,068 |
| NetVault | 24,374 / 26,563 (202 B headroom) | 16,263 / 32,430 (8,313 B headroom; initcode embeds the accountant's) | 16,533 / 33,141 (8,043 B headroom) |
| NetAccountant | n/a | 13,460 / 13,960 | 13,880 / 14,387 (one more external entry point) |

Earlier NetVault runtimes: 23,646 B before #24, 23,442 B before #23, 22,981 B before #22. NetHook was
22,583 B before #17 removed the accounts.

## Deviations from the spec
- `afterInitialize` seeds `cum` with the initial tick from the window start. The spec's `cum = 0` would drag
  the first window mean toward tick 0.
- `Meter` packs `uint40 lastBlock` and `uint16 window` (per-pool W from the fee tier) into the hot slot.
- The hook is a meter only (epic #14, #17): no per-LP or per-position account, no exit fee, no ERC6909
  payout, no return-delta permission. The fee lives only in `NetVault`; a direct curated position can
  register with the meter but pays no fee (#15). The only per-position hook state is the registration
  (`registrant`, used for the range cap and deregistration).
- Registration is opt-in via `hookData = 0x01` on add, optionally `0x01 ++ abi.encode(curator)` (trailing
  bytes, such as the old phase-2 perfBps word, are ignored). The `MAX_RANGES_PER_CURATOR = 4` cap counts live
  registered ranges per registrant: the hookData curator, else the position owner (so meter-only
  registrations through a shared router all count against the router; vaults call the PoolManager
  directly). Over the cap the position is simply not registered. The cap does not stop sybil curators:
  `minRegisterLiquidity` (deploy parameter) and `MIN_WIDTH` are the real griefing cost.
- `lvrOutsideX128` is stored + 1 so its slot is never zero: the registrant pays the zero → nonzero write
  and a mean crossing costs ≈ 10.8k gas (was ≈ 28k on a never-crossed tick). With every tick spacing in
  ±5% registered (81 ranges, 51 ticks crossed at spacing 10) one window close costs ≈ +552k gas; the
  spec's 160–185k estimate assumed fewer ticks.
- `secondsGlobal` counts closed windows, including untouched ones.
- `NetVault` does the per-LP accounting (the hook is meter + Φ_G + views; the vault's position is
  registered meter-only), and the fee is paid on redemption in ERC20s.
  The trust anchor is the vault's fixed code; there is no factory/registry yet.
- Vault shares are priced at P̂ while liquidity enters at the live price. When the two differ, a depositor
  gains or loses that gap against existing LPs. Guarded (#24): `deposit` and `withdraw` revert with
  `Drift()` if `|p/P̂ − 1| > MAX_DRIFT_BPS`, measured on price from the sqrt prices
  (`⌈|s − ŝ|·(s + ŝ)/ŝ⌉·10⁴ ≤ MAX_DRIFT_BPS·ŝ`, rounded toward reverting). `MAX_DRIFT_BPS` is a constructor
  immutable (default 50 in the deploy scripts, ≤ 1,000: past 10% a depositor could take a material cut of
  the other LPs). `emergencyWithdraw` skips the check so LPs cannot be locked in by a stale P̂ or a stuck
  pool. It returns the same pro-rata tokens and charges exit fee = max(fee at P̂, fee at the live price),
  so it is never cheaper than the guarded exit.
- Vault curator side is booked by per-share indices at each vault action; token0 fees are valued at the
  P̂ of the sync that collects them.
- Rebalance cost = value paid − value received in the curator's swap, at P̂, if positive (gains are not
  credited). It lowers the curator's fee but is a real LP loss, so it is capped (#23): a rebalance
  reverts with `RebalCostTooHigh(cost, value)` if `cost·10⁴ > V·MAX_REBAL_COST_BPS`, V = vault value at
  P̂ before the swap. `MAX_REBAL_COST_BPS` is a constructor immutable (default 50 in the deploy scripts,
  ≤ 1,000: a larger per-rebalance cap would not protect principal). Paid is valued rounded up, received
  and V rounded down, so the check rounds against the curator.
- Vault shares are non-transferable (a transfer would move H and HWM between accounts).
- Vault accounts keep fees and LVR apart (`vaultFeesAcc`, `vaultLvrAcc`, `benchmarkFeesAcc`, `benchmarkLvrAcc`) and crystallise
  them whenever the LP's shares change, since the short-hold rule replaces only the LVR part. The spec has a single `accruedF`.
- Short-hold curator seconds = closed-window seconds inside since entry + the open span (τ + W/2) if in
  range, capped at the hold. The spec's closed-window seconds alone book 0 for a JIT inside one window.
  A short-hold exit books rate × seconds on the current liquidity, so adding during the hold over-books
  (LP-favouring).
- HWM carry (#22): the vault never resets an account, so a deficit (negative E') stays in the
  cumulative accruals instead of moving into `hwmCarry` as the spec's `hwmCarry = −E'` would. A top-up
  after MIN_HOLD crystallises the benchmark hurdle, `hwmCarry += max(benchmarkFeesAcc − benchmarkLvrAcc, 0)`, and resets
  the benchmark accruals. This keeps E' additive across the merge, so the new lot's benchmark never nets
  against the old lot's hurdle. A partial exit scales the carry, `⌈carry·keep/all⌉`. A top-up inside
  MIN_HOLD stays one benchmark segment. `entryTs` stays at the first deposit (it is not blended).
  Weighted-average merging can still hide a loss lot against a gain lot through the HODL cap and the
  `⁺` (#20).
- The vault reads `feeGrowthInside` / `lvrGrowthInside` before removing liquidity: removing a position's
  last liquidity clears its ticks in v4 (and deregisters them in the hook).
- The fee (token1 value) is split pro rata over the withdrawn amounts and paid in ERC20s by the vault.
