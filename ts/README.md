# Net hook TypeScript SDK and CLI

`ts/` holds three private pnpm packages for the Net hook deployment on Unichain Sepolia (chain 1301).

| Package         | Path           | Contents                                                                   |
| --------------- | -------------- | -------------------------------------------------------------------------- |
| `@net-hook/sdk` | `packages/sdk` | viem actions for `NetHook` and `NetVault`, ABIs, deployment addresses      |
| `@net-hook/cli` | `packages/cli` | The `net` command, built with incur                                        |
| `@net-hook/ui`  | `packages/ui`  | Browser demo of the SDK: meter, vault, LP, faucet, swap, deposit, withdraw |

## Requirements

- Node 23.6 or later. Node runs the `.ts` sources directly, so there is no build step.
- pnpm 10.
- Foundry. `pnpm gen` runs `forge build`, and the tests start `anvil`.

## Scripts

Run these from `ts/`.

| Command              | Does                                                                                      |
| -------------------- | ----------------------------------------------------------------------------------------- |
| `pnpm install`       | Installs both packages.                                                                   |
| `pnpm gen`           | Builds the contracts and writes `packages/sdk/src/generated.ts` from the forge artifacts. |
| `pnpm typecheck`     | Runs `tsc` in both packages.                                                              |
| `pnpm check`         | Runs Biome.                                                                               |
| `pnpm test`          | Runs vitest in both packages against an anvil fork of Unichain Sepolia.                   |
| `pnpm net <command>` | Runs the CLI.                                                                             |
| `pnpm ui`            | Starts the UI dev server. See [UI](#ui) for the environment.                              |

The tests fork `https://sepolia.unichain.org` unless `FORK_URL` is set. They fail if the RPC is not reachable.

## CLI

    pnpm net status
    PRIVATE_KEY=0x... pnpm net faucet 100
    PRIVATE_KEY=0x... pnpm net deposit 10 10
    pnpm net lp 0x92FF938f4f2724bC09bb7f72610d8789e324cE44 --format json

### Commands

| Command                                                                            | Signer                  | Output                                                                                                                                     |
| ---------------------------------------------------------------------------------- | ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `meter`                                                                            | no                      | Window length, window id, mean tick and price, EWMA rate, `lvrGlobalX128`, `secondsGlobal`, `phiGX128`                                     |
| `status`                                                                           | no                      | Vault range, curator, `perfBps`, `maxRebalCostBps`, `maxDriftBps`, liquidity, idle balances, total shares, total value in token1           |
| `lp [address]`                                                                     | if `address` is omitted | Shares, deposits, pending net for the curator side and the benchmark, exit fee preview                                                     |
| `faucet [amount]`                                                                  | yes                     | Mints `amount` (default 1000) of both mock tokens to the signer                                                                            |
| `deposit <amount0> <amount1> [--min-shares]`                                       | yes                     | Approves each token for exactly the missing allowance, deposits, and prints the minted shares                                              |
| `withdraw [shares] [--all] [--to]`                                                 | yes                     | Redeems shares and prints the exit fee that the vault charged. Reverts with `Drift` if the live price is more than `MAX_DRIFT_BPS` from P̂. |
| `emergency-withdraw [shares] [--all] [--to]`                                       | yes                     | `withdraw` without the drift check. The exit fee is the larger of the fees at P̂ and at the live price.                                     |
| `rebalance --lo --hi [--zero-for-one \| --one-for-zero] [--amount] [--limit-tick]` | curator                 | Moves the vault to `[lo, hi)`. A swap of `--amount` exact input runs first if a direction is given.                                        |
| `history [--lp] [--from-block \| --blocks] [--block-range]`                        | no                      | Vault `Deposited`, `Withdrawn`, `Rebalanced`, `ExitFee`, and pool `WindowClosed` events, oldest first                                      |
| `watch`                                                                            | no                      | Streams the same events as `history` until you stop it                                                                                     |

Vault reverts are decoded into readable messages: `Drift`, `RebalCostTooHigh(cost, value)` (a rebalance swap costing more than `MAX_REBAL_COST_BPS` of the vault value), `RebalCapTooHigh`, `DriftCapTooHigh`, `NotCurator`, `Slippage`, `InsufficientShares`.

Amounts are decimal strings in token units (18 decimals). With `--raw`, they are integers. X128 and X32 values are always raw.

`history` reads from the deployment block by default. It requests 1000 blocks per `eth_getLogs` call, which is the public RPC limit. With `--lp`, it returns only that LP's events.

### Global options

| Option          | Default                                                   |
| --------------- | --------------------------------------------------------- |
| `--rpc-url`     | `https://sepolia.unichain.org`                            |
| `--hook`        | `0x0220956e1ef24B75d55d7f29Ab37E0fd1d0d9F80`              |
| `--vault`       | `0x6E2B0fEDf1e6dEfBe3A5d9eF170819dc71221f4e`              |
| `--private-key` | `PRIVATE_KEY` env                                         |
| `--account`     | none. Names a Foundry keystore in `~/.foundry/keystores`. |
| `--raw`         | off                                                       |

The CLI picks the signer in this order.

1. `--private-key`.
2. The `PRIVATE_KEY` environment variable.
3. The keystore that `--account` names. The password comes from `ETH_PASSWORD`, or from a prompt that does not echo.

incur adds `--format <toon|json|yaml|md|jsonl>`, `--schema`, `--llms`, and `--mcp`. Every command declares an output schema, so `net --mcp` serves all commands as MCP tools.

## SDK

    import { getDeployment, netActions, netWalletActions } from '@net-hook/sdk'
    import { createPublicClient, createWalletClient, http } from 'viem'
    import { privateKeyToAccount } from 'viem/accounts'
    import { unichainSepolia } from 'viem/chains'

    const d = getDeployment(unichainSepolia.id)
    const client = createPublicClient({ chain: unichainSepolia, transport: http() }).extend(netActions())
    const lp = await client.getAccount({ vault: d.vault, lp: '0x...' })

    const wallet = createWalletClient({ chain: unichainSepolia, transport: http(), account: privateKeyToAccount('0x...') })
    	.extend(netWalletActions())
    await wallet.deposit({ vault: d.vault, token0: d.token0, token1: d.token1, amount0Max: 10n ** 19n, amount1Max: 10n ** 19n })

Each action is also a standalone function that takes the client as its first argument, for example `getAccount(client, { vault, lp })`. Actions return raw `bigint` values.

| Action                                                                     | Contract                                 | Returns                                                                                                                                                                      |
| -------------------------------------------------------------------------- | ---------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `getMeter`, `getMeanTick`, `getPhiG`, `getCloseState`, `getGrowth`         | `NetHook`                                | Meter state for `poolId`                                                                                                                                                     |
| `isRegistered`                                                             | `NetHook`                                | Whether one `positionKey` is registered with the meter. The hook keeps no per-position accounts; LP accounting is in the vault's `NetAccountant`.                            |
| `getVault`                                                                 | `NetVault`                               | Range, curator, `perfBps`, `maxRebalCostBps`, `maxDriftBps`, `poolId`, idle balances, liquidity, total supply, total value, `accountant`                                     |
| `getAccountant`                                                            | `NetVault`                               | The vault's `NetAccountant` address (also `Deployment.accountant`)                                                                                                           |
| `getAccount`, `getPendingPnlSinceEntry`, `getPendingNet`, `previewExitFee` | `NetAccountant` (shares from `NetVault`) | State for one LP. Take `{ vault, lp }`; pass `accountant` too to skip the `vault.accountant()` read.                                                                         |
| `getHistory`, `watchEvents`                                                | both                                     | Decoded events, as in the CLI                                                                                                                                                |
| `deposit`, `withdraw`, `emergencyWithdraw`, `rebalance`                    | `NetVault`                               | Transaction hash                                                                                                                                                             |
| `mint`                                                                     | mock ERC-20                              | Transaction hash                                                                                                                                                             |
| `ensureAllowance`                                                          | ERC-20                                   | Approval hash, or `undefined` if the allowance was enough                                                                                                                    |
| `depositCalls`, `withdrawCall`, `mintCall`, `approveCall`                  | `NetVault`, ERC-20                       | `{ to, data }` calls to batch, for example in a smart-account userOp. `depositCalls` leaves out an approval when the `allowance0` / `allowance1` you pass already covers it. |
| `swapCalls`                                                                | `PoolSwapTest`, ERC-20                   | Exact-input swap calls: an approval of the router, left out when `allowance` covers `amountIn`, then the swap. The swap stops at `sqrtPriceLimitX96` instead of reverting.   |
| `getSlot0`, `quoteExactInput`                                              | `StateView`, `V4Quoter`                  | Pool price and tick; the amount out of an exact-input swap                                                                                                                   |

`slippageLimit(sqrtPriceX96, zeroForOne, bps)` turns a tolerance into a `sqrtPriceLimitX96`, clamped to the v4 bounds. `poolKey(deployment)` builds the pool key. `getDeployment` also returns the pool `fee` and `tickSpacing`, and the `swapRouter` (`PoolSwapTest`), `quoter` and `stateView` addresses.

`buildSwapParams({ zeroForOne, amountIn, limitTick? })` builds the exact-input `SwapParams` that `rebalance` sends. Without `limitTick`, the price limit is the v4 minimum or maximum. `getSqrtPriceAtTick` is a port of v4 `TickMath.getSqrtPriceAtTick`.

`rebalance` reverts in the client if the signer is not the vault curator. `vaultErrorMessage(err)` turns a decoded vault revert into a readable message, or returns `undefined`.

`deployments` holds the current deployment; `superseded` lists the earlier hook and vault addresses (other ABIs, for old events only).

`deposit` takes an optional `onStep` callback. It reports each approval as `pending`, then `confirmed` with its hash or `skipped` when the allowance already covers it, and reports the deposit as `pending` before and after it is sent. The format helpers (`amount`, `priceAtTick`, `fromX32`, `fromX128`, `trimDecimals`) are exported too.

## UI

`packages/ui` shows the SDK in the browser. It has a sidebar of screens: Meter, Vault and LP read the deployment, and Faucet, Swap, Deposit and Withdraw write to it.

Writes come from a demo account, not from a browser wallet. On first load the UI generates a private key and keeps it in `localStorage`. It then delegates that EOA to ZeroDev Kernel v3.3 with EIP-7702. Each action is sent as one userOp, and the ZeroDev paymaster pays the gas. A deposit batches only the approvals it needs, followed by the deposit. A swap is exact input through `PoolSwapTest`, quoted by the V4Quoter. The slippage setting sets the price limit, and a swap that reaches it fills partially. After each swap the screen compares the pool tick, the meter mean tick and the vault value before and after. The sidebar footer shows the address, a reset button, and a "Get tokens" faucet while both token balances are zero.

> The key sits unencrypted in `localStorage`. It is for testnet demos only.

Copy `packages/ui/.env.example` to `packages/ui/.env` and set the following.

| Variable                  | Required | Notes                                                                               |
| ------------------------- | -------- | ----------------------------------------------------------------------------------- |
| `VITE_ZERODEV_PROJECT_ID` | yes      | A ZeroDev project with Unichain Sepolia (1301) enabled and a gas sponsorship policy |
| `VITE_RPC_URL`            | no       | Defaults to `https://sepolia.unichain.org`                                          |
