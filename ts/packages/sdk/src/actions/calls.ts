import { type Address, encodeFunctionData, erc20Abi, type Hex, parseAbi } from 'viem'
import { poolSwapTestAbi } from '../abis.ts'
import type { PoolKey } from '../deployments.ts'
import { netVaultAbi } from '../generated.ts'

/** One call of a batch, e.g. for a smart account userOp. */
export type Call = { to: Address; data: Hex }

export const mockErc20Abi = parseAbi(['function mint(address to, uint256 value)'])

export function approveCall({
  token,
  spender,
  amount,
}: {
  token: Address
  spender: Address
  amount: bigint
}) {
  return {
    to: token,
    data: encodeFunctionData({ abi: erc20Abi, functionName: 'approve', args: [spender, amount] }),
  } satisfies Call
}

/**
 * Approvals plus the deposit, as a batch. Each approval is left out when the matching
 * `allowance` is given and already covers the amount; without it the approval is always included.
 */
export function depositCalls({
  vault,
  token0,
  token1,
  amount0Max,
  amount1Max,
  minShares = 0n,
  allowance0,
  allowance1,
}: {
  vault: Address
  token0: Address
  token1: Address
  amount0Max: bigint
  amount1Max: bigint
  minShares?: bigint
  allowance0?: bigint
  allowance1?: bigint
}): Call[] {
  const calls: Call[] = []
  if (allowance0 === undefined || allowance0 < amount0Max)
    calls.push(approveCall({ token: token0, spender: vault, amount: amount0Max }))
  if (allowance1 === undefined || allowance1 < amount1Max)
    calls.push(approveCall({ token: token1, spender: vault, amount: amount1Max }))
  calls.push({
    to: vault,
    data: encodeFunctionData({
      abi: netVaultAbi,
      functionName: 'deposit',
      args: [amount0Max, amount1Max, minShares],
    }),
  })
  return calls
}

export function withdrawCall({ vault, shares, to }: { vault: Address; shares: bigint; to: Address }) {
  return {
    to: vault,
    data: encodeFunctionData({ abi: netVaultAbi, functionName: 'withdraw', args: [shares, to] }),
  } satisfies Call
}

/** Mint a deployed mock token (public `mint`). */
export function mintCall({ token, amount, to }: { token: Address; amount: bigint; to: Address }) {
  return {
    to: token,
    data: encodeFunctionData({ abi: mockErc20Abi, functionName: 'mint', args: [to, amount] }),
  } satisfies Call
}

/**
 * Exact-input swap through `PoolSwapTest`: the approval (left out when `allowance` covers
 * `amountIn`) then the swap. The swap stops at `sqrtPriceLimitX96` instead of reverting.
 */
export function swapCalls({
  router,
  key,
  zeroForOne,
  amountIn,
  sqrtPriceLimitX96,
  allowance,
}: {
  router: Address
  key: PoolKey
  zeroForOne: boolean
  amountIn: bigint
  sqrtPriceLimitX96: bigint
  allowance?: bigint
}): Call[] {
  const tokenIn = zeroForOne ? key.currency0 : key.currency1
  const calls: Call[] = []
  if (allowance === undefined || allowance < amountIn)
    calls.push(approveCall({ token: tokenIn, spender: router, amount: amountIn }))
  calls.push({
    to: router,
    data: encodeFunctionData({
      abi: poolSwapTestAbi,
      functionName: 'swap',
      args: [
        key,
        { zeroForOne, amountSpecified: -amountIn, sqrtPriceLimitX96 },
        { takeClaims: false, settleUsingBurn: false },
        '0x',
      ],
    }),
  })
  return calls
}
