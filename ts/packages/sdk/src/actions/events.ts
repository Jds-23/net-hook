import type { Address, Client, Hex, Log } from 'viem'
import { getBlockNumber, getContractEvents, watchContractEvent } from 'viem/actions'
import { netHookAbi, netVaultAbi } from '../generated.ts'

export const vaultEventNames = ['Deposited', 'Withdrawn', 'Rebalanced', 'ExitFee'] as const

export type NetEvent = {
  source: 'vault' | 'hook'
  eventName: string
  blockNumber: bigint
  transactionHash: Hex
  logIndex: number
  args: Record<string, unknown>
}

const PARALLEL = 8

type HistoryParams = {
  vault: Address
  hook?: Address
  poolId?: Hex
  lp?: Address
  fromBlock: bigint
  toBlock?: bigint
  /** Max blocks per `eth_getLogs` (public Unichain RPC: 1000). */
  blockRange?: bigint
}

/** Vault events (optionally one LP's) plus the hook's `WindowClosed` for `poolId`, oldest first. */
export async function getHistory(client: Client, params: HistoryParams) {
  const { vault, hook, poolId, lp, fromBlock, blockRange = 1000n } = params
  const end = params.toBlock ?? (await getBlockNumber(client))
  const ranges: [bigint, bigint][] = []
  for (let from = fromBlock; from <= end; from += blockRange)
    ranges.push([from, from + blockRange - 1n < end ? from + blockRange - 1n : end])
  const events: NetEvent[] = []
  for (let i = 0; i < ranges.length; i += PARALLEL) {
    const batch = await Promise.all(ranges.slice(i, i + PARALLEL).map(([from, to]) => chunk(from, to)))
    events.push(...batch.flat())
  }
  return events.sort((a, b) =>
    a.blockNumber === b.blockNumber ? a.logIndex - b.logIndex : a.blockNumber < b.blockNumber ? -1 : 1,
  )

  async function chunk(fromBlock: bigint, toBlock: bigint) {
    const out: NetEvent[] = []
    const vaultLogs = await getContractEvents(client, {
      address: vault,
      abi: netVaultAbi,
      fromBlock,
      toBlock,
    })
    for (const log of vaultLogs) {
      if (!vaultEventNames.includes(log.eventName as (typeof vaultEventNames)[number])) continue
      if (lp && log.eventName === 'Rebalanced') continue
      if (lp && 'lp' in log.args && log.args.lp?.toLowerCase() !== lp.toLowerCase()) continue
      out.push(toEvent('vault', log))
    }
    if (hook && poolId && !lp) {
      const hookLogs = await getContractEvents(client, {
        address: hook,
        abi: netHookAbi,
        eventName: 'WindowClosed',
        args: { id: poolId },
        fromBlock,
        toBlock,
      })
      for (const log of hookLogs) out.push(toEvent('hook', log))
    }
    return out
  }
}

/** Calls `onEvent` for each new vault event and pool `WindowClosed`; returns an unwatch function. */
export function watchEvents(
  client: Client,
  {
    vault,
    hook,
    poolId,
    onEvent,
  }: { vault: Address; hook?: Address; poolId?: Hex; onEvent: (e: NetEvent) => void },
) {
  const unwatchVault = watchContractEvent(client, {
    address: vault,
    abi: netVaultAbi,
    onLogs: (logs) => {
      for (const log of logs)
        if (vaultEventNames.includes(log.eventName as (typeof vaultEventNames)[number]))
          onEvent(toEvent('vault', log))
    },
  })
  const unwatchHook =
    hook && poolId
      ? watchContractEvent(client, {
          address: hook,
          abi: netHookAbi,
          eventName: 'WindowClosed',
          args: { id: poolId },
          onLogs: (logs) => {
            for (const log of logs) onEvent(toEvent('hook', log))
          },
        })
      : () => {}
  return () => {
    unwatchVault()
    unwatchHook()
  }
}

type DecodedLog = Log<bigint, number, false> & { eventName: string; args: unknown }

function toEvent(source: NetEvent['source'], log: DecodedLog): NetEvent {
  return {
    source,
    eventName: log.eventName,
    blockNumber: log.blockNumber,
    transactionHash: log.transactionHash,
    logIndex: log.logIndex,
    args: log.args as Record<string, unknown>,
  }
}
