import { parseEther } from 'viem'
import { unichainSepolia } from 'viem/chains'
import { expect, test } from 'vitest'
import { type Call, depositCalls, getDeployment, mintCall, withdrawCall } from '../src/index.ts'
import { client, lp } from './utils.ts'

const d = getDeployment(unichainSepolia.id)
const me = lp.account.address

async function run(calls: Call[]) {
  for (const call of calls) {
    const r = await client.waitForTransactionReceipt({ hash: await lp.sendTransaction(call) })
    expect(r.status).toBe('success')
  }
}

test('depositCalls skips approvals the allowance covers', () => {
  const base = { vault: d.vault, token0: d.token0, token1: d.token1, amount0Max: 10n, amount1Max: 20n }
  expect(depositCalls(base).map((c) => c.to)).toEqual([d.token0, d.token1, d.vault])
  expect(depositCalls({ ...base, allowance0: 10n, allowance1: 19n }).map((c) => c.to)).toEqual([
    d.token1,
    d.vault,
  ])
  expect(depositCalls({ ...base, allowance0: 99n, allowance1: 20n }).map((c) => c.to)).toEqual([d.vault])
})

test('mint → deposit → withdraw through call builders', async () => {
  const amount = parseEther('5')
  await run([mintCall({ token: d.token0, amount, to: me }), mintCall({ token: d.token1, amount, to: me })])
  const before = (await client.getAccount({ vault: d.vault, lp: me })).shares
  await run(
    depositCalls({
      vault: d.vault,
      token0: d.token0,
      token1: d.token1,
      amount0Max: amount,
      amount1Max: amount,
    }),
  )
  const { shares } = await client.getAccount({ vault: d.vault, lp: me })
  expect(shares).toBeGreaterThan(before)
  await run([withdrawCall({ vault: d.vault, shares, to: me })])
  expect((await client.getAccount({ vault: d.vault, lp: me })).shares).toBe(0n)
})
