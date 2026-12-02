import { erc20Abi, maxUint256, parseEther } from 'viem'
import { unichainSepolia } from 'viem/chains'
import { expect, test } from 'vitest'
import {
  type DepositStep,
  getDeployment,
  getSqrtPriceAtTick,
  MAX_SQRT_PRICE,
  MAX_TICK,
  MIN_SQRT_PRICE,
  MIN_TICK,
  poolKey,
  swapCalls,
  vaultErrorMessage,
} from '../src/index.ts'
import { client, impersonate, lp } from './utils.ts'

const d = getDeployment(unichainSepolia.id)
const tokens = { vault: d.vault, token0: d.token0, token1: d.token1 }
const wait = (hash: `0x${string}`) => client.waitForTransactionReceipt({ hash })

test('getSqrtPriceAtTick matches v4 bounds', () => {
  expect(getSqrtPriceAtTick(0)).toBe(1n << 96n)
  expect(getSqrtPriceAtTick(MIN_TICK)).toBe(MIN_SQRT_PRICE)
  expect(getSqrtPriceAtTick(MAX_TICK)).toBe(MAX_SQRT_PRICE)
})

test('faucet → deposit → withdraw round trip', async () => {
  const amount = parseEther('100')
  await wait(await lp.mint({ token: d.token0, amount }))
  await wait(await lp.mint({ token: d.token1, amount }))

  const r = await wait(await lp.deposit({ ...tokens, amount0Max: amount, amount1Max: amount }))
  expect(r.status).toBe('success')
  const { shares } = await client.getAccount({ vault: d.vault, lp: lp.account.address })
  expect(shares).toBeGreaterThan(0n)

  const fee = await client.previewExitFee({ vault: d.vault, lp: lp.account.address, shares })
  expect(fee.fee).toBe(0n)

  expect((await wait(await lp.withdraw({ vault: d.vault, shares }))).status).toBe('success')
  expect((await client.getAccount({ vault: d.vault, lp: lp.account.address })).shares).toBe(0n)
})

test('deposit reports approval steps, skipping covered allowances', async () => {
  const amount = parseEther('10')
  await wait(await lp.mint({ token: d.token0, amount: amount * 2n }))
  await wait(await lp.mint({ token: d.token1, amount: amount * 2n }))
  const run = async () => {
    const steps: DepositStep[] = []
    await wait(
      await lp.deposit({ ...tokens, amount0Max: amount, amount1Max: amount, onStep: (s) => steps.push(s) }),
    )
    return steps.map((s) => `${s.step}:${s.status}${s.hash ? '+' : ''}`)
  }
  expect(await run()).toEqual([
    'approve0:pending',
    'approve0:confirmed+',
    'approve1:pending',
    'approve1:confirmed+',
    'deposit:pending',
    'deposit:pending+',
  ])

  for (const token of [d.token0, d.token1])
    await wait(
      await lp.writeContract({
        address: token,
        abi: erc20Abi,
        functionName: 'approve',
        args: [d.vault, maxUint256],
      }),
    )
  expect(await run()).toEqual([
    'approve0:pending',
    'approve0:skipped',
    'approve1:pending',
    'approve1:skipped',
    'deposit:pending',
    'deposit:pending+',
  ])
})

test('curator rebalances to a new range with a swap', async () => {
  const { curator } = await client.getVault({ vault: d.vault })
  const curatorClient = await impersonate(curator)
  await wait(await curatorClient.mint({ token: d.token0, amount: parseEther('1'), to: d.vault }))
  const r = await wait(
    await curatorClient.rebalance({
      vault: d.vault,
      tickLower: -1000,
      tickUpper: 1000,
      swap: { zeroForOne: false, amountIn: 10n ** 15n },
    }),
  )
  expect(r.status).toBe('success')
  const v = await client.getVault({ vault: d.vault })
  expect([v.tickLower, v.tickUpper]).toEqual([-1000, 1000])
})

test('rebalance rejects a non-curator signer', async () => {
  await expect(lp.rebalance({ vault: d.vault, tickLower: -1000, tickUpper: 1000 })).rejects.toThrow(
    /not the vault curator/,
  )
})

test('off P̂ a deposit reverts with Drift; emergencyWithdraw still exits', async () => {
  const snap = await client.snapshot()
  try {
    const amount = parseEther('100')
    await wait(await lp.mint({ token: d.token0, amount }))
    await wait(await lp.mint({ token: d.token1, amount }))
    await wait(await lp.deposit({ ...tokens, amount0Max: parseEther('10'), amount1Max: parseEther('10') }))
    const { shares } = await client.getAccount({ vault: d.vault, lp: lp.account.address })

    // ~5% up in price: well past MAX_DRIFT_BPS (0.5%) from P̂, which only moves when a window closes.
    for (const call of swapCalls({
      router: d.swapRouter,
      key: poolKey(d),
      zeroForOne: false,
      amountIn: parseEther('50'),
      sqrtPriceLimitX96: MAX_SQRT_PRICE - 1n,
    }))
      await wait(await lp.sendTransaction(call))

    const err = await lp.deposit({ ...tokens, amount0Max: amount, amount1Max: amount }).catch((e) => e)
    expect(vaultErrorMessage(err)).toMatch(/^Drift/)
    expect(vaultErrorMessage(await lp.withdraw({ vault: d.vault, shares }).catch((e) => e))).toMatch(/^Drift/)

    expect((await wait(await lp.emergencyWithdraw({ vault: d.vault, shares }))).status).toBe('success')
    expect((await client.getAccount({ vault: d.vault, lp: lp.account.address })).shares).toBe(0n)
  } finally {
    await client.revert({ id: snap })
  }
})
