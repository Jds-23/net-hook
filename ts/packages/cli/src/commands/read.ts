import { amount, big, priceAtTick } from '@net-hook/sdk'
import { z } from 'zod'
import { address, net, signerEnv } from '../context.ts'
import type { NetCli } from '../index.ts'

export function registerReads(cli: NetCli) {
  cli.command('meter', {
    description: 'LVR meter state of the vault pool',
    output: z.object({
      window: z.number(),
      windowId: z.number(),
      lastBlock: z.string(),
      meanTick: z.number(),
      meanPrice: z.string(),
      rateX32: z.string(),
      lvrGlobalX128: z.string(),
      secondsGlobal: z.string(),
      phiGX128: z.string(),
    }),
    async run(c) {
      const { client, addrs } = net(c.globals)
      const p = { hook: addrs.hook, poolId: addrs.poolId }
      const [m, meanTick, close, growth, phiG] = await Promise.all([
        client.getMeter(p),
        client.getMeanTick(p),
        client.getCloseState(p),
        client.getGrowth(p),
        client.getPhiG(p),
      ])
      return {
        window: m.window,
        windowId: m.windowId,
        lastBlock: String(m.lastBlock),
        meanTick,
        meanPrice: priceAtTick(meanTick),
        rateX32: big(close.rateX32),
        lvrGlobalX128: big(growth.lvrGlobalX128),
        secondsGlobal: big(growth.secondsGlobal),
        phiGX128: big(phiG),
      }
    },
  })

  cli.command('status', {
    description: 'Vault range, curator, liquidity and value (token1)',
    output: z.object({
      vault: z.string(),
      accountant: z.string(),
      curator: z.string(),
      perfBps: z.number(),
      maxRebalanceCostBps: z.number(),
      maxDriftBps: z.number(),
      tickLower: z.number(),
      tickUpper: z.number(),
      liquidity: z.string(),
      idleToken0: z.string(),
      idleToken1: z.string(),
      totalShares: z.string(),
      totalValueAtHat: z.string(),
    }),
    async run(c) {
      const { client, addrs, fmt } = net(c.globals)
      const v = await client.getVault({ vault: addrs.vault })
      return {
        vault: addrs.vault,
        accountant: v.accountant,
        curator: v.curator,
        perfBps: v.perfBps,
        maxRebalanceCostBps: v.maxRebalanceCostBps,
        maxDriftBps: v.maxDriftBps,
        tickLower: v.tickLower,
        tickUpper: v.tickUpper,
        liquidity: big(v.liquidity),
        idleToken0: amount(fmt, v.idleToken0),
        idleToken1: amount(fmt, v.idleToken1),
        totalShares: amount(fmt, v.totalSupply),
        totalValueAtHat: amount(fmt, v.totalValueAtHat),
      }
    },
  })

  cli.command('lp', {
    description: 'An LP account: shares, deposits, pending net and exit fee (token1)',
    args: z.object({ address: address.optional().describe('LP address (default: signer)') }),
    env: signerEnv,
    output: z.object({
      lp: z.string(),
      shares: z.string(),
      entryTimestamp: z.number(),
      deposited0: z.string(),
      deposited1: z.string(),
      netVault: z.string(),
      netBenchmark: z.string(),
      exitFee: z.string(),
      excessOverHurdle: z.string(),
      pnlVsHodl: z.string(),
    }),
    async run(c) {
      const { client, addrs, fmt, wallet } = net(c.globals)
      const lp = c.args.address ?? (await wallet(c.env)).account.address
      const p = { vault: addrs.vault, lp }
      const account = await client.getAccount(p)
      const [n, f] = await Promise.all([
        client.getPendingNet(p),
        client.previewExitFee({ ...p, shares: account.shares }),
      ])
      return {
        lp,
        shares: amount(fmt, account.shares),
        entryTimestamp: account.entryTimestamp,
        deposited0: amount(fmt, account.principal.token0),
        deposited1: amount(fmt, account.principal.token1),
        netVault: amount(fmt, n.netVault),
        netBenchmark: amount(fmt, n.netBenchmark),
        exitFee: amount(fmt, f.fee),
        excessOverHurdle: amount(fmt, f.excessOverHurdle),
        pnlVsHodl: amount(fmt, f.pnlVsHodl),
      }
    },
  })
}
