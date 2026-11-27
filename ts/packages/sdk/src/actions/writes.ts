import { type Account, type Address, type Chain, type Client, erc20Abi, type Hex, type Transport } from 'viem'
import { readContract, waitForTransactionReceipt, writeContract } from 'viem/actions'
import { netVaultAbi } from '../generated.ts'
import { getSqrtPriceAtTick, MAX_SQRT_PRICE, MIN_SQRT_PRICE } from '../tickMath.ts'
import { mockErc20Abi } from './calls.ts'

type WalletClient = Client<Transport, Chain | undefined, Account>

/** Approve `spender` for exactly `amount` when the current allowance is short; waits for the receipt. */
export async function ensureAllowance(
  client: WalletClient,
  { token, spender, amount }: { token: Address; spender: Address; amount: bigint },
) {
  const owner = client.account.address
  const allowance = await readContract(client, {
    address: token,
    abi: erc20Abi,
    functionName: 'allowance',
    args: [owner, spender],
  })
  if (allowance >= amount) return undefined
  const hash = await writeContract(client, {
    address: token,
    abi: erc20Abi,
    functionName: 'approve',
    args: [spender, amount],
    chain: client.chain,
  })
  await waitForTransactionReceipt(client, { hash })
  return hash
}

/** Progress of `deposit`: each approval is `skipped` when the allowance already covers it. */
export type DepositStep = {
  step: 'approve0' | 'approve1' | 'deposit'
  status: 'pending' | 'skipped' | 'confirmed'
  hash?: Hex
}

export async function deposit(
  client: WalletClient,
  {
    vault,
    token0,
    token1,
    amount0Max,
    amount1Max,
    minShares = 0n,
    onStep,
  }: {
    vault: Address
    token0: Address
    token1: Address
    amount0Max: bigint
    amount1Max: bigint
    minShares?: bigint
    onStep?: (s: DepositStep) => void
  },
) {
  for (const [step, token, amount] of [
    ['approve0', token0, amount0Max],
    ['approve1', token1, amount1Max],
  ] as const) {
    onStep?.({ step, status: 'pending' })
    const hash = await ensureAllowance(client, { token, spender: vault, amount })
    onStep?.(hash ? { step, status: 'confirmed', hash } : { step, status: 'skipped' })
  }
  onStep?.({ step: 'deposit', status: 'pending' })
  const hash = await writeContract(client, {
    address: vault,
    abi: netVaultAbi,
    functionName: 'deposit',
    args: [amount0Max, amount1Max, minShares],
    chain: client.chain,
  })
  onStep?.({ step: 'deposit', status: 'pending', hash })
  return hash
}

export function withdraw(
  client: WalletClient,
  { vault, shares, to }: { vault: Address; shares: bigint; to?: Address },
) {
  return writeContract(client, {
    address: vault,
    abi: netVaultAbi,
    functionName: 'withdraw',
    args: [shares, to ?? client.account.address],
    chain: client.chain,
  })
}

/**
 * `withdraw` without the drift check, for when the live price is more than `MAX_DRIFT_BPS` from P̂.
 * The exit fee is the larger of the fees at P̂ and at the live price.
 */
export function emergencyWithdraw(
  client: WalletClient,
  { vault, shares, to }: { vault: Address; shares: bigint; to?: Address },
) {
  return writeContract(client, {
    address: vault,
    abi: netVaultAbi,
    functionName: 'emergencyWithdraw',
    args: [shares, to ?? client.account.address],
    chain: client.chain,
  })
}

/** Exact-input swap of idle tokens during a rebalance. `limitTick` bounds the price; default is no bound. */
export type RebalanceSwap = { zeroForOne: boolean; amountIn: bigint; limitTick?: number }

export function buildSwapParams(swap?: RebalanceSwap) {
  if (!swap || swap.amountIn === 0n) return { zeroForOne: true, amountSpecified: 0n, sqrtPriceLimitX96: 0n }
  const sqrtPriceLimitX96 =
    swap.limitTick !== undefined
      ? getSqrtPriceAtTick(swap.limitTick)
      : swap.zeroForOne
        ? MIN_SQRT_PRICE + 1n
        : MAX_SQRT_PRICE - 1n
  return { zeroForOne: swap.zeroForOne, amountSpecified: -swap.amountIn, sqrtPriceLimitX96 }
}

export async function rebalance(
  client: WalletClient,
  {
    vault,
    tickLower,
    tickUpper,
    swap,
  }: { vault: Address; tickLower: number; tickUpper: number; swap?: RebalanceSwap },
) {
  const curator = await readContract(client, { address: vault, abi: netVaultAbi, functionName: 'curator' })
  if (curator.toLowerCase() !== client.account.address.toLowerCase())
    throw new Error(`signer ${client.account.address} is not the vault curator ${curator}`)
  return writeContract(client, {
    address: vault,
    abi: netVaultAbi,
    functionName: 'rebalance',
    args: [tickLower, tickUpper, buildSwapParams(swap)],
    chain: client.chain,
  })
}

/** Mint deployed mock tokens (public `mint`) to `to`, default the signer. */
export function mint(
  client: WalletClient,
  { token, amount, to }: { token: Address; amount: bigint; to?: Address },
) {
  return writeContract(client, {
    address: token,
    abi: mockErc20Abi,
    functionName: 'mint',
    args: [to ?? client.account.address, amount],
    chain: client.chain,
  })
}
