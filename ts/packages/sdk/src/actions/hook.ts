import type { Address, Client, Hex } from 'viem'
import { readContract } from 'viem/actions'
import { netHookAbi } from '../generated.ts'

type HookParams = { hook: Address; poolId: Hex }

export function getMeter(client: Client, { hook, poolId }: HookParams) {
  return readContract(client, { address: hook, abi: netHookAbi, functionName: 'getMeter', args: [poolId] })
}

export function getMeanTick(client: Client, { hook, poolId }: HookParams) {
  return readContract(client, { address: hook, abi: netHookAbi, functionName: 'meanTick', args: [poolId] })
}

export function getPhiG(client: Client, { hook, poolId }: HookParams) {
  return readContract(client, { address: hook, abi: netHookAbi, functionName: 'phiGNow', args: [poolId] })
}

export async function getCloseState(client: Client, { hook, poolId }: HookParams) {
  const [lastMeanSqrtPX96, rateX32] = await readContract(client, {
    address: hook,
    abi: netHookAbi,
    functionName: 'closeState',
    args: [poolId],
  })
  return { lastMeanSqrtPX96, rateX32 }
}

export async function getGrowth(client: Client, { hook, poolId }: HookParams) {
  const [lvrGlobalX128, secondsGlobal] = await readContract(client, {
    address: hook,
    abi: netHookAbi,
    functionName: 'growth',
    args: [poolId],
  })
  return { lvrGlobalX128, secondsGlobal }
}

type PositionParams = HookParams & { positionKey: Hex }

export function getAccount(client: Client, { hook, poolId, positionKey }: PositionParams) {
  return readContract(client, {
    address: hook,
    abi: netHookAbi,
    functionName: 'getAccount',
    args: [poolId, positionKey],
  })
}

export function isRegistered(client: Client, { hook, poolId, positionKey }: PositionParams) {
  return readContract(client, {
    address: hook,
    abi: netHookAbi,
    functionName: 'registered',
    args: [poolId, positionKey],
  })
}

export async function getPositionPendingNet(client: Client, { hook, poolId, positionKey }: PositionParams) {
  const [netC, netF] = await readContract(client, {
    address: hook,
    abi: netHookAbi,
    functionName: 'pendingNet',
    args: [poolId, positionKey],
  })
  return { netC, netF }
}
