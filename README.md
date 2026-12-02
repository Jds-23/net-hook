![Net](docs/assets/readme-header.png)

A Uniswap v4 hook that lets LP curators charge a performance fee only on fees minus LVR above a passive full-range position.

Built at the Atrium Hookathon.

[Demo video](https://joydeeeep.com/r/net-demo-video) · [Live UI](https://joydeeeep.com/r/net-ui) · Contracts on Unichain Sepolia (chain 1301) below

<!-- TODO: screenshot or GIF of the UI (Meter screen and a Swap with its before/after panel) -->

| Contract | Address |
|---|---|
| NetHook (meter) | [`0xD1B868F1B6e08617712e0E9679b57D7b97B81f80`](https://sepolia.uniscan.xyz/address/0xD1B868F1B6e08617712e0E9679b57D7b97B81f80) |
| NetVault (±2000 ticks, 20% performance fee) | [`0x9dea821952c621DA225D33400345f72110c4671e`](https://sepolia.uniscan.xyz/address/0x9dea821952c621DA225D33400345f72110c4671e) |
| NetAccountant (created by the vault) | [`0x476667BB292c74D44Ecc6A66E57A496fD9D91c80`](https://sepolia.uniscan.xyz/address/0x476667BB292c74D44Ecc6A66E57A496fD9D91c80) |
| token0 NTB (mock) | [`0x12546E8fAc640881f5E1bA783Dc0f46b69541D76`](https://sepolia.uniscan.xyz/address/0x12546E8fAc640881f5E1bA783Dc0f46b69541D76) |
| token1 NTA (mock) | [`0xFaAfD49aDE444981A23052b428e14fFe3e986328`](https://sepolia.uniscan.xyz/address/0xFaAfD49aDE444981A23052b428e14fFe3e986328) |

Pool: 5 bp, tick spacing 10, id `0x3981b8bf2934f6608a43df63d68d3f2c0db696044f45c364011d89096ee9edf7`.

## Problem

A curator who manages your liquidity takes a cut of the fees it earns. Nothing checks whether the curator did better than parking the same money full range and doing nothing, so a lazy curator still gets paid. Fees are also not profit. Arbitrageurs take value from every pool whose price lags the market (loss versus rebalancing, or LVR), and LVR can be larger than the fees. We simulated 48 week-long price paths on a 5 bp pool with fees about equal to LVR. A rule that charges on gross fees charged the curator in 100% of runs, but the curator beat full range in 52% and a fair fee was owed in only 33%.

## Solution

Net measures realised LVR on-chain and charges the curator only on what they earned above a full-range benchmark:

```
fee = 20% · min(net_curator − net_full_range, H)
net = fees − LVR        H = the LP's profit over holding the two tokens
```

On the same 48 paths, Net charged in 33% of runs and matched the fair decision in all 48.

- The hook is a meter. It records LVR per registered range and a full-range benchmark index (Φ_G). It never takes or adds tokens.
- `NetVault` holds one v4 position for many LPs. Its `NetAccountant` keeps one account per LP and computes the fee when the LP withdraws.
- A high-water mark carries losses forward, so a curator can't lose money one month and charge on the recovery.
- A position held for less than the minimum hold books expected LVR instead of realised LVR, so a just-in-time entry can't skip the meter.

## How it works

```mermaid
flowchart LR
    T[Swap / add / remove] --> PM[PoolManager]
    PM -->|beforeSwap, beforeAdd, beforeRemove| H[NetHook._touch<br/>block-start price]
    H -->|new window| C[_close<br/>LVR of mean move,<br/>cross registered ticks,<br/>accrue Φ_G]
    PM -->|afterAdd / afterRemove<br/>hookData 0x01| R[register / deregister range]
    LP[LP] -->|deposit / withdraw| V[NetVault]
    CU[Curator] -->|rebalance| V
    V -->|unlock, modifyLiquidity| PM
    V -->|onDeposit / onWithdraw / onEmergencyWithdraw| A[NetAccountant]
    A -->|lvrGrowthInside, phiGNow| H
    A -->|feeGrowthInside| PM
    A -->|exit fee| V
    V -->|fee in token0 + token1| CU
```

1. The first swap or liquidity change in a block calls `_touch`, which records the pool price before anything trades in that block. Later calls in the same block return early.
2. Time is split into windows: 600 s for pools up to 5 bp, 3600 s up to 30 bp. When a window ends, the hook books the LVR of the move from the previous window's mean price to this one's. It attributes the LVR to the range that held the previous mean, the same way v4 tracks `feeGrowthInside`.
3. LVR increments are squares, so a curator can't push the meter below the true value. The spec compares this estimator with a realised-variance one, which a curator could push negative (`docs/net-v2-spec.md` §0).
4. On withdraw, the accountant reads fees from v4, LVR from the hook and the benchmark Φ_G, then charges `fee` above. The vault pays it to the curator out of the withdrawn tokens.

The exit path, guarded and emergency, step by step: [`docs/exit-flow.md`](docs/exit-flow.md).

Hook callbacks (`getHookPermissions`, [`src/NetHook.sol#L126`](src/NetHook.sol#L126)):

| Callback | Why |
|---|---|
| `afterInitialize` | Seeds the meter with the initial tick and picks the window from the fee tier. Rejects dynamic fees. |
| `beforeSwap` | First touch in the block, so the meter sees the block-start price. |
| `beforeAddLiquidity`, `beforeRemoveLiquidity` | First touch, so a liquidity change in a block with no swap still closes windows. |
| `afterAddLiquidity` | Registers the range with the meter if `hookData` starts with `0x01`. |
| `afterRemoveLiquidity` | Deregisters the range when its last liquidity leaves. |

The hook has no return-delta permission. Every callback returns a zero delta.

## Built with Uniswap v4

- Hook permissions and callbacks: [`NetHook.sol#L126`](src/NetHook.sol#L126), [`afterInitialize` L140](src/NetHook.sol#L140), [`beforeSwap` L170](src/NetHook.sol#L170), [`afterAddLiquidity` L197](src/NetHook.sol#L197), [`afterRemoveLiquidity` L222](src/NetHook.sol#L222).
- Block-start price from `StateLibrary.getSlot0` in [`_touch` L246](src/NetHook.sol#L246).
- Per-range LVR stored as outside values on ticks, crossed like v4 crosses fee growth: [`_crossRegistered` L343](src/NetHook.sol#L343), [`lvrGrowthInside` L452](src/NetHook.sol#L452).
- Full-range benchmark Φ_G built from `getFeeGrowthGlobals`: [`_accrueFees` L314](src/NetHook.sol#L314), [`phiGNow` L429](src/NetHook.sol#L429).
- Opt-in registration through `hookData`: [`_maybeRegister` L379](src/NetHook.sol#L379).
- The vault manages its position through `PoolManager.unlock`: [`NetVault.sol#L142`](src/NetVault.sol#L142), [`unlockCallback` L174](src/NetVault.sol#L174).
- The accountant reads `getFeeGrowthInside` next to the hook's `lvrGrowthInside`: [`NetAccountant.sol#L202`](src/NetAccountant.sol#L202).
- The SDK quotes swaps with `V4Quoter` and reads prices with `StateView`: [`ts/packages/sdk/src/actions/swap.ts`](ts/packages/sdk/src/actions/swap.ts).

## Built with Unichain

- Every contract is deployed on Unichain Sepolia through a CREATE2 factory, from an EOA delegated with EIP-7702 to a batch executor ([`script/Deploy7702.s.sol`](script/Deploy7702.s.sol)). Deploy batch A: [`0x7179bf…e81e`](https://sepolia.uniscan.xyz/tx/0x7179bf556759aca62baad01fa7e65fddc216c1512ff9e411e3ef0084acc1e81e). Batch B: [`0x4e9a13…676f`](https://sepolia.uniscan.xyz/tx/0x4e9a1393c408d7314d93b4ffe91e829676468e57ad2eb7a66beb02d802ea676f).
- The meter is designed for 1 s blocks. The spec's accuracy and attack numbers use Unichain's block time, and the first-touch-per-block design keeps the cost per block at one storage write.
- The UI sends gas-sponsored userOps on Unichain Sepolia. First run from the UI:

| Action | Transaction |
|---|---|
| Faucet (carries the 7702 authorization) | [`0xb26dd3…623c`](https://sepolia.uniscan.xyz/tx/0xb26dd3eb31eee6998a336696d7e6a96ae53dae53b38b906d0a79840c7194623c) |
| Deposit | [`0x61824b…2f06`](https://sepolia.uniscan.xyz/tx/0x61824b9a917785f87a86ef295cd0151a5eaffe0aca4db3ae22a2ce028e3a2f06) |
| Swap | [`0x364254…f70a`](https://sepolia.uniscan.xyz/tx/0x3642543d02f72e3449fb5d991ea457b44613df99b1d9ccd3437c28e5ae9ea146) |
| Withdraw, 62 s after deposit (short-hold rule applied) | [`0xe55cbf…c648`](https://sepolia.uniscan.xyz/tx/0xe55cbfe305f8d346a6a58753eab7d1da8937516ad8a44a67e65c70b2e895c648) |

## Tests and gas

`forge test` runs 80 tests in 8 suites, all passing.

- The whole meter is fuzzed against a per-second integration of the price path ([`test/NetHook.t.sol`](test/NetHook.t.sol)).
- `LvrMath` and the exit stub are checked against 80-digit Python Decimal oracles through `ffi` ([`script/ref/`](script/ref/)).
- The vault is fuzzed against a separate reference model built only from v4 `feeGrowthInside` and the hook's views ([`test/utils/NetRef.sol`](test/utils/NetRef.sol)).
- An invariant run (256 runs × 100 calls) mixes swaps, direct adds and removes, deposits, withdrawals and rebalances. It checks that the hook never holds tokens, no swap reverts in the hook, the vault stays solvent, and no fee exceeds 20% of max(0, H) ([`test/NetInvariant.t.sol`](test/NetInvariant.t.sol)).

Hook gas per transaction, hook frame only:

| Path | Gas |
|---|---|
| `beforeSwap`, first touch in a block | 9,580 |
| `beforeSwap`, later in the same block | 4,259 |
| `beforeSwap` that closes a window (once per window per pool) | 54,963 |

Runtime sizes: NetHook 14,310 B, NetVault 16,533 B, NetAccountant 13,880 B (EIP-170 limit 24,576 B).

## Run locally

Needs Foundry, Python 3, Node 23.6+ and pnpm 10.

```sh
git clone --recursive git@github.com:Jds-23/net-hook.git
cd net-hook
python3 -m venv ../.venv          # the ffi oracle tests call ../.venv/bin/python (stdlib only)
forge test
```

SDK, CLI and UI:

```sh
cd ts
pnpm install
pnpm test                 # vitest against an anvil fork of Unichain Sepolia
pnpm net status           # read the live vault
cp packages/ui/.env.example packages/ui/.env
pnpm ui
```

| `.env` key | Required | Notes |
|---|---|---|
| `VITE_ZERODEV_PROJECT_ID` | yes | ZeroDev project with Unichain Sepolia (1301) and a gas sponsorship policy |
| `VITE_RPC_URL` | no | Defaults to `https://sepolia.unichain.org` |

The UI generates a demo key and keeps it in `localStorage`. Use it on testnet only.

Step-by-step demo (forge script + shell). It deploys your own token pair (`NAME` / `xNAME`), a 0.30% pool, and a vault run by a curator. You deposit, the curator trades and rebalances, then you withdraw and see your fees and the curator's 20% cut. Each step prints its messages and tx hashes. It runs on the demo NetHook `0xfAbB22D16e426bD5eD882f9eFA9F00EF15a29f80` (W 30 s, min hold 60 s).

```sh
script/demo.sh ALICE                                                       # local anvil fork, no keys, seconds
PRIVATE_KEY=<LP key> CURATOR_PRIVATE_KEY=<curator key> script/demo.sh --broadcast ALICE   # live, about 3 min
```

`YES=1` skips the pauses. `forge test --match-path test/DemoScript.t.sol -vv` runs the same flow in-process.

## What we built and what we reused

Built during the hackathon (every commit in this repo, from 2026-11-18): the three contracts, `LvrMath`, `NetMath`, the tests and reference model, the deploy scripts, the TypeScript SDK, the `net` CLI and the UI.

Reused: `forge-std`, Uniswap `v4-core` and `v4-periphery` (including the `PoolSwapTest` and `PoolModifyLiquidityTest` routers), viem, ox, incur, the ZeroDev SDK and shadcn/ui components. The Python simulations behind the spec's numbers come from research done before the build. Only their results appear here.

## Limitations and next steps

- There is no vault factory or registry yet. LPs have to trust the code of the one deployed vault.
- Vault shares are priced at the window mean price P̂, not the live price. Deposits and withdrawals revert if the two differ by more than 0.5%. `emergencyWithdraw` skips the check and charges the larger of the two fees.
- The cap of 4 ranges per curator does not stop sybil curators. The minimum registered liquidity and minimum range width set the real cost of griefing the meter.
- If every tick spacing within ±5% is registered (81 ranges), one window close costs about 552k extra gas.
- When an LP tops up, the accountant merges the two lots by weighted average, so a losing lot can hide behind a winning one through the HODL cap (issue #20).
- The deployment uses mock tokens and test routers.

Next: a vault factory and registry, a mainnet-shaped pool with real tokens, and a curator dashboard.

## Team

Joydeep Singha ([Jds-23](https://github.com/Jds-23)). Solo: contracts, tests, SDK, CLI and UI.

---

More detail: [dev log](docs/DEVLOG.md), [design spec](docs/net-v2-spec.md), [SDK and CLI](ts/README.md).
