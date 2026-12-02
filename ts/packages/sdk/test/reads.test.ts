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
  expect(vault.totalValueAtHat).toBeGreaterThan(0n)
  expect([vault.maxRebalanceCostBps, vault.maxDriftBps]).toEqual([50, 50])
  expect(vault.accountant).toBe(d.accountant)
  expect(await client.getAccountant({ vault: d.vault })).toBe(d.accountant)
})

test('meter runs a 600s window on the 5bp pool', async () => {
  const meter = await client.getMeter({ hook: d.hook, poolId: d.poolId })
  expect(meter.window).toBe(600)
})

test('curator has shares and a pending net', async () => {
  const { curator } = await client.getVault({ vault: d.vault })
  const lp = await client.getAccount({ vault: d.vault, lp: curator })
  expect(lp.shares).toBeGreaterThan(0n)
  const fee = await client.previewExitFee({ vault: d.vault, lp: curator, shares: lp.shares })
  expect(fee.fee).toBeGreaterThanOrEqual(0n)
  // An explicit accountant skips the `vault.accountant()` read and gives the same answer.
  const pinned = { vault: d.vault, lp: curator, accountant: d.accountant }
  expect(await client.getAccount(pinned)).toEqual(lp)
  expect(await client.previewExitFee({ ...pinned, shares: lp.shares })).toEqual(fee)
  expect(await client.getPendingNet(pinned)).toEqual(
    await client.getPendingNet({ vault: d.vault, lp: curator }),
  )
})
