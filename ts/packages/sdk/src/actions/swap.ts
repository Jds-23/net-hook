import type { Address, Client, Hex } from 'viem'
import { readContract, simulateContract } from 'viem/actions'
import { stateViewAbi, v4QuoterAbi } from '../abis.ts'
import type { PoolKey } from '../deployments.ts'
import { MAX_SQRT_PRICE, MIN_SQRT_PRICE } from '../tickMath.ts'

export async function getSlot0(client: Client, { stateView, poolId }: { stateView: Address; poolId: Hex }) {
  const [sqrtPriceX96, tick, , lpFee] = await readContract(client, {
    address: stateView,
    abi: stateViewAbi,
    functionName: 'getSlot0',
    args: [poolId],
  })
  return { sqrtPriceX96, tick, lpFee }
}

/** Exact-input quote from the v4 quoter (an eth_call; the quoter is not a view function). */
export async function quoteExactInput(
  client: Client,
  {
    quoter,
    key,
    zeroForOne,
    amountIn,
  }: { quoter: Address; key: PoolKey; zeroForOne: boolean; amountIn: bigint },
) {
  const { result } = await simulateContract(client, {
    address: quoter,
    abi: v4QuoterAbi,
    functionName: 'quoteExactInputSingle',
    args: [{ poolKey: key, zeroForOne, exactAmount: amountIn, hookData: '0x' }],
  })
  const [amountOut, gasEstimate] = result
  return { amountOut, gasEstimate }
}

function isqrt(n: bigint) {
  if (n < 2n) return n
  let x = n
  let y = (x + 1n) >> 1n
  while (y < x) {
    x = y
    y = (x + n / x) >> 1n
  }
  return x
}

/**
 * Price limit for a swap that may move the price at most `bps` basis points from `sqrtPriceX96`:
 * down for zeroForOne, up otherwise. Clamped to the v4 bounds.
 */
export function slippageLimit(sqrtPriceX96: bigint, zeroForOne: boolean, bps: number) {
  const b = BigInt(Math.round(bps))
  const factor = isqrt((zeroForOne ? 10_000n - b : 10_000n + b) * 10n ** 32n)
  const limit = (sqrtPriceX96 * factor) / 10n ** 18n
  if (limit <= MIN_SQRT_PRICE) return MIN_SQRT_PRICE + 1n
  if (limit >= MAX_SQRT_PRICE) return MAX_SQRT_PRICE - 1n
  return limit
}
