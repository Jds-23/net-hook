import { getDeployment } from '@net-hook/sdk'
import { privateKeyToAccount } from 'viem/accounts'
import { unichainSepolia } from 'viem/chains'
import { expect, test } from 'vitest'
import cli from '../src/index.ts'
import { FORK_PORT } from './setup.ts'

const env = { PRIVATE_KEY: '0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d' }
const d = getDeployment(unichainSepolia.id)
const LP = privateKeyToAccount(env.PRIVATE_KEY as `0x${string}`).address

async function net(...argv: string[]) {
  let out = ''
  let code = 0
  await cli.serve([...argv, '--rpc-url', `http://127.0.0.1:${FORK_PORT}`, '--format', 'json'], {
    env,
    stdout: (s) => {
      out += s
    },
    exit: (c) => {
      code = c
    },
  })
  return { code, out: JSON.parse(out) }
}

test('faucet → deposit → lp → withdraw --all', async () => {
  expect((await net('faucet', '50')).code).toBe(0)

  const dep = await net('deposit', '10', '10')
  expect(dep.out.status).toBe('success')
  expect(Number(dep.out.shares)).toBeGreaterThan(0)

  const lp = await net('lp')
  expect(lp.out.lp).toBe(LP)
  expect(lp.out.shares).toBe(dep.out.shares)
  expect(lp.out.exitFee).toBe('0')

  const h = await net('history', '--lp', LP, '--blocks', '20')
  expect(h.out.events.map((e: { event: string }) => e.event)).toEqual(['Deposited'])

  const w = await net('withdraw', '--all')
  expect(w.out.status).toBe('success')
  expect((await net('lp', LP)).out.shares).toBe('0')
})

test('rebalance parses negative ticks and refuses a non-curator', async () => {
  const r = await net('rebalance', '--lo', '-1000', '--hi', '1000')
  expect(r.code).not.toBe(0)
  expect(JSON.stringify(r.out)).toMatch(/not the vault curator/)
})

test('status shows the caps; emergency-withdraw --all exits', async () => {
  const s = await net('status')
  expect([s.out.maxRebalanceCostBps, s.out.maxDriftBps]).toEqual([50, 50])
  expect(s.out.accountant).toBe(d.accountant)

  expect((await net('faucet', '20')).code).toBe(0)
  expect((await net('deposit', '5', '5')).out.status).toBe('success')
  const w = await net('emergency-withdraw', '--all')
  expect(w.out.status).toBe('success')
  expect((await net('lp', LP)).out.shares).toBe('0')
})
