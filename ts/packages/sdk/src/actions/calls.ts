import { type Address, encodeFunctionData, erc20Abi, type Hex, parseAbi, zeroHash } from 'viem'
import { demoPoolFactoryAbi, poolModifyLiquidityTestAbi, poolSwapTestAbi } from '../abis.ts'
import type { PoolKey } from '../deployments.ts'
import { netVaultAbi, netVaultFactoryAbi } from '../generated.ts'
import { MAX_SQRT_PRICE, MIN_SQRT_PRICE } from '../tickMath.ts'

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

/** One `PoolSwapTest` swap without approval. `amountSpecified < 0` is exact input, `> 0` exact output. */
export function swapCall({
  router,
  key,
  zeroForOne,
  amountSpecified,
  sqrtPriceLimitX96 = zeroForOne ? MIN_SQRT_PRICE + 1n : MAX_SQRT_PRICE - 1n,
}: {
  router: Address
  key: PoolKey
  zeroForOne: boolean
  amountSpecified: bigint
  sqrtPriceLimitX96?: bigint
}) {
  return {
    to: router,
    data: encodeFunctionData({
      abi: poolSwapTestAbi,
      functionName: 'swap',
      args: [
        key,
        { zeroForOne, amountSpecified, sqrtPriceLimitX96 },
        { takeClaims: false, settleUsingBurn: false },
        '0x',
      ],
    }),
  } satisfies Call
}

/** One demo market round: sell `amount` token0 exact-in, then buy the same `amount` token0 back exact-out. */
export function demoRoundCalls({
  router,
  key,
  amount,
}: {
  router: Address
  key: PoolKey
  amount: bigint
}): Call[] {
  return [
    swapCall({ router, key, zeroForOne: true, amountSpecified: -amount }),
    swapCall({ router, key, zeroForOne: false, amountSpecified: amount }),
  ]
}

export function createPairAndPoolCall({
  factory,
  name,
  hook,
  lp,
  curator,
}: {
  factory: Address
  name: string
  hook: Address
  lp: Address
  curator: Address
}) {
  return {
    to: factory,
    data: encodeFunctionData({
      abi: demoPoolFactoryAbi,
      functionName: 'createPairAndPool',
      args: [name, hook, lp, curator],
    }),
  } satisfies Call
}

export function createVaultCall({
  factory,
  key,
  curator,
  perfBps,
  tickLower,
  tickUpper,
  maxRebalCostBps,
  maxDriftBps,
  salt = zeroHash,
}: {
  factory: Address
  key: PoolKey
  curator: Address
  perfBps: number
  tickLower: number
  tickUpper: number
  maxRebalCostBps: number
  maxDriftBps: number
  salt?: Hex
}) {
  return {
    to: factory,
    data: encodeFunctionData({
      abi: netVaultFactoryAbi,
      functionName: 'createVault',
      args: [key, curator, perfBps, tickLower, tickUpper, maxRebalCostBps, maxDriftBps, salt],
    }),
  } satisfies Call
}

/** Curator rebalance to `[tickLower, tickUpper)`; without `swap` it moves the range only. */
export function rebalanceCall({
  vault,
  tickLower,
  tickUpper,
  swap = { zeroForOne: true, amountSpecified: 0n, sqrtPriceLimitX96: 0n },
}: {
  vault: Address
  tickLower: number
  tickUpper: number
  swap?: { zeroForOne: boolean; amountSpecified: bigint; sqrtPriceLimitX96: bigint }
}) {
  return {
    to: vault,
    data: encodeFunctionData({
      abi: netVaultAbi,
      functionName: 'rebalance',
      args: [tickLower, tickUpper, swap],
    }),
  } satisfies Call
}

export const FULL_RANGE_TICK = 887220

/** Zero-liquidity full-range touch through `PoolModifyLiquidityTest`, so the hook closes a due window. */
export function pokeCall({ router, key }: { router: Address; key: PoolKey }) {
  return {
    to: router,
    data: encodeFunctionData({
      abi: poolModifyLiquidityTestAbi,
      functionName: 'modifyLiquidity',
      args: [
        key,
        { tickLower: -FULL_RANGE_TICK, tickUpper: FULL_RANGE_TICK, liquidityDelta: 0n, salt: zeroHash },
        '0x',
      ],
    }),
  } satisfies Call
}
