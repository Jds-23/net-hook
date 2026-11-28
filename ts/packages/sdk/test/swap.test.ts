import { erc20Abi, parseEther } from 'viem'
import { unichainSepolia } from 'viem/chains'
import { expect, test } from 'vitest'
import {
  type Call,
  getDeployment,
  getSlot0,
  MAX_SQRT_PRICE,
  MIN_SQRT_PRICE,
  mintCall,
  poolKey,
  quoteExactInput,
  slippageLimit,
  swapCalls,
} from '../src/index.ts'
import { client, lp } from './utils.ts'

const d = getDeployment(unichainSepolia.id)
const key = poolKey(d)
const me = lp.account.address
const balance = (token: `0x${string}`) =>
  client.readContract({ address: token, abi: erc20Abi, functionName: 'balanceOf', args: [me] })

async function run(calls: Call[]) {
  for (const call of calls) {
    const r = await client.waitForTransactionReceipt({ hash: await lp.sendTransaction(call) })
    expect(r.status).toBe('success')
  }
}

test('slippageLimit moves sqrt price by sqrt(1 ∓ bps) and clamps', () => {
  const q96 = 1n << 96n
  const down = slippageLimit(q96, true, 100)
  const up = slippageLimit(q96, false, 100)
  expect(Number(down) / Number(q96)).toBeCloseTo(Math.sqrt(0.99), 12)
  expect(Number(up) / Number(q96)).toBeCloseTo(Math.sqrt(1.01), 12)
  expect(slippageLimit(MIN_SQRT_PRICE, true, 100)).toBe(MIN_SQRT_PRICE + 1n)
  expect(slippageLimit(MAX_SQRT_PRICE, false, 100)).toBe(MAX_SQRT_PRICE - 1n)
})

test('swapCalls leaves out a covered approval', () => {
  const base = { router: d.swapRouter, key, zeroForOne: true, amountIn: 10n, sqrtPriceLimitX96: 1n }
  expect(swapCalls(base).map((c) => c.to)).toEqual([d.token0, d.swapRouter])
  expect(swapCalls({ ...base, zeroForOne: false }).map((c) => c.to)).toEqual([d.token1, d.swapRouter])
  expect(swapCalls({ ...base, allowance: 10n }).map((c) => c.to)).toEqual([d.swapRouter])
})

test('exact-input swap lands the quoted amount', async () => {
  const amountIn = parseEther('1')
  await run([mintCall({ token: d.token0, amount: amountIn, to: me })])
  const { sqrtPriceX96 } = await getSlot0(client, { stateView: d.stateView, poolId: d.poolId })
  const { amountOut } = await quoteExactInput(client, { quoter: d.quoter, key, zeroForOne: true, amountIn })
  const atSpot = (amountIn * sqrtPriceX96 * sqrtPriceX96) >> 192n
  expect(amountOut).toBeGreaterThan((atSpot * 9990n) / 10_000n)
  expect(amountOut).toBeLessThan(atSpot)

  const [in0, out0] = await Promise.all([balance(d.token0), balance(d.token1)])
  await run(
    swapCalls({
      router: d.swapRouter,
      key,
      zeroForOne: true,
      amountIn,
      sqrtPriceLimitX96: slippageLimit(sqrtPriceX96, true, 100),
    }),
  )
  const [in1, out1] = await Promise.all([balance(d.token0), balance(d.token1)])
  expect(in0 - in1).toBe(amountIn)
  expect(out1 - out0).toBe(amountOut)
  expect((await getSlot0(client, { stateView: d.stateView, poolId: d.poolId })).sqrtPriceX96).toBeLessThan(
    sqrtPriceX96,
  )
})

test('a tight price limit fills partially instead of reverting', async () => {
  const amountIn = parseEther('100')
  await run([mintCall({ token: d.token1, amount: amountIn, to: me })])
  const { sqrtPriceX96 } = await getSlot0(client, { stateView: d.stateView, poolId: d.poolId })
  const before = await balance(d.token1)
  await run(
    swapCalls({
      router: d.swapRouter,
      key,
      zeroForOne: false,
      amountIn,
      sqrtPriceLimitX96: slippageLimit(sqrtPriceX96, false, 1),
    }),
  )
  const spent = before - (await balance(d.token1))
  expect(spent).toBeGreaterThan(0n)
  expect(spent).toBeLessThan(amountIn)
})
