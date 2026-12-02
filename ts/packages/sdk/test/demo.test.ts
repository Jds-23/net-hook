import {
  type Address,
  decodeFunctionData,
  encodeAbiParameters,
  encodeEventTopics,
  erc20Abi,
  type Hex,
  type Log,
  maxUint256,
  parseEther,
  zeroHash,
} from 'viem'
import { unichainSepolia } from 'viem/chains'
import { describe, expect, test } from 'vitest'
import {
  approveCall,
  type Call,
  createPairAndPoolCall,
  createVaultCall,
  DEMO_POOL_FACTORY,
  demoDeployment,
  demoPoolFactoryAbi,
  demoPoolKey,
  demoRoundCalls,
  depositCalls,
  getDemoDeployment,
  getDeployment,
  MAX_SQRT_PRICE,
  MIN_SQRT_PRICE,
  mintCall,
  netVaultAbi,
  netVaultFactoryAbi,
  parsePairCreated,
  parseVaultCreated,
  parseWithdraw,
  pokeCall,
  poolIdOf,
  poolKey,
  poolModifyLiquidityTestAbi,
  poolSwapTestAbi,
  rebalanceCall,
  swapCall,
  withdrawCall,
} from '../src/index.ts'
import { client, lp } from './utils.ts'

const d = getDeployment(unichainSepolia.id)
const demo = getDemoDeployment(unichainSepolia.id)
const t0 = '0x1111111111111111111111111111111111111111' as Address
const t1 = '0x2222222222222222222222222222222222222222' as Address
const curator = '0x3333333333333333333333333333333333333333' as Address
const key = demoPoolKey(t0, t1)

function log(address: Address, topics: Hex[], data: Hex): Log {
  return {
    address,
    topics: topics as [Hex, ...Hex[]],
    data,
    blockHash: zeroHash,
    blockNumber: 1n,
    logIndex: 0,
    transactionHash: zeroHash,
    transactionIndex: 0,
    removed: false,
  }
}

describe('demo deployment', () => {
  test('params mirror Demo.s.sol', () => {
    expect(demo).toBe(demoDeployment)
    expect(demo.demoPoolFactory).toBe(DEMO_POOL_FACTORY)
    expect(demo.stateView).toBe(d.stateView)
    expect(demo.lpAmount).toBe(parseEther('1000'))
    expect(demo.roundAmount).toBe(parseEther('150'))
    expect(key).toEqual({ currency0: t0, currency1: t1, fee: 3000, tickSpacing: 60, hooks: demo.hook })
    expect(() => getDemoDeployment(1)).toThrow()
  })

  test('poolIdOf matches the deployed pool id', () => {
    expect(poolIdOf(poolKey(d))).toBe(d.poolId)
  })
})

describe('call builders', () => {
  test('createPairAndPoolCall', () => {
    const call = createPairAndPoolCall({
      factory: demo.vaultFactory,
      name: 'Ann',
      hook: demo.hook,
      lp: t0,
      curator,
    })
    expect(call.to).toBe(demo.vaultFactory)
    const { functionName, args } = decodeFunctionData({ abi: demoPoolFactoryAbi, data: call.data })
    expect(functionName).toBe('createPairAndPool')
    expect(args).toEqual(['Ann', demo.hook, t0, curator])
  })

  test('createVaultCall', () => {
    const call = createVaultCall({
      factory: demo.vaultFactory,
      key,
      curator,
      perfBps: demo.perfBps,
      tickLower: demo.range[0],
      tickUpper: demo.range[1],
      maxRebalCostBps: demo.maxRebalCostBps,
      maxDriftBps: demo.maxDriftBps,
    })
    const { functionName, args } = decodeFunctionData({ abi: netVaultFactoryAbi, data: call.data })
    expect(functionName).toBe('createVault')
    expect(args).toEqual([key, curator, 2000, -1980, 1980, 50, 50, zeroHash])
  })

  test('rebalanceCall defaults to no swap', () => {
    const call = rebalanceCall({ vault: t0, tickLower: -960, tickUpper: 960 })
    expect(call.to).toBe(t0)
    const { functionName, args } = decodeFunctionData({ abi: netVaultAbi, data: call.data })
    expect(functionName).toBe('rebalance')
    expect(args).toEqual([-960, 960, { zeroForOne: true, amountSpecified: 0n, sqrtPriceLimitX96: 0n }])
  })

  test('pokeCall is a zero-liquidity full-range touch', () => {
    const call = pokeCall({ router: demo.lpRouter, key })
    expect(call.to).toBe(demo.lpRouter)
    const { args } = decodeFunctionData({ abi: poolModifyLiquidityTestAbi, data: call.data })
    expect(args).toEqual([
      key,
      { tickLower: -887220, tickUpper: 887220, liquidityDelta: 0n, salt: zeroHash },
      '0x',
    ])
  })

  test('demoRoundCalls sells exact-in then buys back exact-out', () => {
    const [sell, buy] = demoRoundCalls({ router: demo.swapRouter, key, amount: demo.roundAmount }).map(
      (c) => decodeFunctionData({ abi: poolSwapTestAbi, data: c.data }).args[1],
    )
    expect(sell).toEqual({
      zeroForOne: true,
      amountSpecified: -demo.roundAmount,
      sqrtPriceLimitX96: MIN_SQRT_PRICE + 1n,
    })
    expect(buy).toEqual({
      zeroForOne: false,
      amountSpecified: demo.roundAmount,
      sqrtPriceLimitX96: MAX_SQRT_PRICE - 1n,
    })
  })
})

describe('receipt parsers', () => {
  test('parsePairCreated', () => {
    const poolId = poolIdOf(key)
    const topics = encodeEventTopics({
      abi: demoPoolFactoryAbi,
      eventName: 'PairCreated',
      args: { sender: curator },
    })
    const data = encodeAbiParameters(
      [{ type: 'string' }, { type: 'address' }, { type: 'address' }, { type: 'bytes32' }],
      ['Ann', t0, t1, poolId],
    )
    expect(parsePairCreated({ logs: [log(DEMO_POOL_FACTORY, topics as Hex[], data)] })).toEqual({
      token0: t0,
      token1: t1,
      poolId,
      name: 'Ann',
    })
    expect(() => parsePairCreated({ logs: [] })).toThrow('no PairCreated event')
  })

  test('parseVaultCreated', () => {
    const id = poolIdOf(key)
    const topics = encodeEventTopics({
      abi: netVaultFactoryAbi,
      eventName: 'VaultCreated',
      args: { vault: t0, accountant: t1, id },
    })
    const data = encodeAbiParameters([{ type: 'address' }], [curator])
    const receipt = { logs: [log(demo.vaultFactory, topics as Hex[], data)] }
    expect(parseVaultCreated(receipt)).toEqual({ vault: t0, accountant: t1, id, curator })
    expect(() => parseVaultCreated(receipt, t0)).toThrow('no VaultCreated event')
  })
})

async function run(calls: Call[], from = lp) {
  const receipts = []
  for (const call of calls) {
    const r = await client.waitForTransactionReceipt({ hash: await from.sendTransaction(call) })
    expect(r.status).toBe('success')
    receipts.push(r)
  }
  return receipts
}

test('demo round swaps and parseWithdraw on the fork', async () => {
  const me = lp.account.address
  const amount = parseEther('100')
  await run([mintCall({ token: d.token0, amount, to: me }), mintCall({ token: d.token1, amount, to: me })])
  await run(
    depositCalls({
      vault: d.vault,
      token0: d.token0,
      token1: d.token1,
      amount0Max: amount,
      amount1Max: amount,
    }),
  )

  const trade = parseEther('1')
  await run([
    mintCall({ token: d.token0, amount: trade * 2n, to: me }),
    mintCall({ token: d.token1, amount: trade * 2n, to: me }),
    approveCall({ token: d.token0, spender: d.swapRouter, amount: maxUint256 }),
    approveCall({ token: d.token1, spender: d.swapRouter, amount: maxUint256 }),
  ])
  const balance0 = () =>
    client.readContract({ address: d.token0, abi: erc20Abi, functionName: 'balanceOf', args: [me] })
  const before = await balance0()
  await run(demoRoundCalls({ router: d.swapRouter, key: poolKey(d), amount: trade }))
  expect(await balance0()).toBe(before)
  await run([swapCall({ router: d.swapRouter, key: poolKey(d), zeroForOne: false, amountSpecified: trade })])
  expect(await balance0()).toBe(before + trade)

  const { shares } = await client.getLp({ vault: d.vault, lp: me })
  const [receipt] = await run([withdrawCall({ vault: d.vault, shares, to: me })])
  if (!receipt) throw new Error('no receipt')
  const w = parseWithdraw(receipt, d.vault)
  expect(w.shares).toBe(shares)
  expect(w.out0 + w.out1).toBeGreaterThan(0n)
  expect(w.fee0).toBeGreaterThanOrEqual(0n)
  expect(typeof w.excess).toBe('bigint')
  expect(typeof w.hodlPnl).toBe('bigint')
})
