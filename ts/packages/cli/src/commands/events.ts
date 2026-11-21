import type { NetEvent } from '@net-hook/sdk'
import { z } from 'zod'
import { address, net } from '../context.ts'
import type { NetCli } from '../index.ts'

const event = z.object({
  block: z.string(),
  tx: z.string(),
  source: z.string(),
  event: z.string(),
  args: z.record(z.string(), z.string()),
})

const show = (e: NetEvent): z.output<typeof event> => ({
  block: e.blockNumber.toString(),
  tx: e.transactionHash,
  source: e.source,
  event: e.eventName,
  args: Object.fromEntries(Object.entries(e.args).map(([k, v]) => [k, String(v)])),
})

export function registerEvents(cli: NetCli) {
  cli.command('history', {
    description:
      'Vault events (Deposited, Withdrawn, Rebalanced, ExitFee) and pool WindowClosed, oldest first',
    options: z.object({
      lp: address.optional().describe('Only this LP (drops Rebalanced and WindowClosed)'),
      fromBlock: z.coerce.bigint().optional().describe('Start block (default: deployment block)'),
      blocks: z.coerce.bigint().optional().describe('Only the last N blocks'),
      blockRange: z.coerce.bigint().default(1000n).describe('Blocks per eth_getLogs'),
    }),
    output: z.object({ events: z.array(event) }),
    async run(c) {
      const { client, addrs } = net(c.globals)
      const fromBlock =
        c.options.blocks !== undefined
          ? (await client.getBlockNumber()) - c.options.blocks
          : (c.options.fromBlock ?? addrs.deployBlock)
      const events = await client.getHistory({
        vault: addrs.vault,
        hook: addrs.hook,
        poolId: addrs.poolId,
        lp: c.options.lp,
        fromBlock,
        blockRange: c.options.blockRange,
      })
      return { events: events.map(show) }
    },
  })

  cli.command('watch', {
    description: 'Stream new vault events and pool WindowClosed until interrupted',
    output: event,
    async *run(c) {
      const { client, addrs } = net(c.globals)
      const queue: NetEvent[] = []
      let wake: (() => void) | undefined
      const unwatch = client.watchEvents({
        vault: addrs.vault,
        hook: addrs.hook,
        poolId: addrs.poolId,
        onEvent: (e) => {
          queue.push(e)
          wake?.()
        },
      })
      try {
        while (true) {
          const next = queue.shift()
          if (next) yield show(next)
          else await new Promise<void>((r) => (wake = r))
        }
      } finally {
        unwatch()
      }
    },
  })
}
