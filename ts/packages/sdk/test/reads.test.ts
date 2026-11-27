import { unichainSepolia } from 'viem/chains'
import { expect, test } from 'vitest'
import { getDeployment } from '../src/index.ts'
import { client } from './utils.ts'

const d = getDeployment(unichainSepolia.id)

test('vault reads match the live deployment', async () => {
  const vault = await client.getVault({ vault: d.vault })
  expect(vault.hook).toBe(d.hook)
  expect(vault.poolId).toBe(d.poolId)
  expect(vault.liquidity).toBeGreaterThan(0n)
  expect(vault.totalValue).toBeGreaterThan(0n)
  expect([vault.maxRebalCostBps, vault.maxDriftBps]).toEqual([50, 50])
})

test('meter runs a 600s window on the 5bp pool', async () => {
  const meter = await client.getMeter({ hook: d.hook, poolId: d.poolId })
  expect(meter.window).toBe(600)
})

test('curator has shares and a pending net', async () => {
  const { curator } = await client.getVault({ vault: d.vault })
  const lp = await client.getLp({ vault: d.vault, lp: curator })
  expect(lp.shares).toBeGreaterThan(0n)
  const fee = await client.previewExitFee({ vault: d.vault, lp: curator, shares: lp.shares })
  expect(fee.fee).toBeGreaterThanOrEqual(0n)
})
