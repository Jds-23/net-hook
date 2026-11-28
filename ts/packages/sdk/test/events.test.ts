import { parseEther } from 'viem'
import { unichainSepolia } from 'viem/chains'
import { expect, test } from 'vitest'
import { getDeployment } from '../src/index.ts'
import { client, lp } from './utils.ts'

const d = getDeployment(unichainSepolia.id)

test('history has the deploy-time deposit and a new LP deposit', async () => {
  const { curator } = await client.getVault({ vault: d.vault })
  const seeded = await client.getHistory({ vault: d.vault, lp: curator, fromBlock: d.deployBlock })
  expect(seeded.map((e) => e.eventName)).toContain('Deposited')

  const amount = parseEther('10')
  for (const token of [d.token0, d.token1])
    await client.waitForTransactionReceipt({ hash: await lp.mint({ token, amount }) })
  const hash = await lp.deposit({
    vault: d.vault,
    token0: d.token0,
    token1: d.token1,
    amount0Max: amount,
    amount1Max: amount,
  })
  const { blockNumber } = await client.waitForTransactionReceipt({ hash })

  // toBlock: viem caches getBlockNumber for a few seconds, so the head it reads can predate the deposit.
  const mine = await client.getHistory({
    vault: d.vault,
    lp: lp.account.address,
    fromBlock: blockNumber,
    toBlock: blockNumber,
  })
  expect(mine).toHaveLength(1)
  expect(mine[0]?.eventName).toBe('Deposited')
  expect(mine[0]?.transactionHash).toBe(hash)
})
