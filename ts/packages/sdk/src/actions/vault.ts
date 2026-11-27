import type { Address, Client } from 'viem'
import { readContract } from 'viem/actions'
import { netVaultAbi } from '../generated.ts'

type VaultParams = { vault: Address }
type LpParams = VaultParams & { lp: Address }

export async function getVault(client: Client, { vault }: VaultParams) {
  const read = <const fn extends VaultGetter>(functionName: fn) =>
    readContract(client, { address: vault, abi: netVaultAbi, functionName })
  const [
    hook,
    curator,
    perfBps,
    poolId,
    tickLower,
    tickUpper,
    idle0,
    idle1,
    liquidity,
    totalSupply,
    totalValue,
  ] = await Promise.all([
    read('hook'),
    read('curator'),
    read('perfBps'),
    read('id'),
    read('tickLower'),
    read('tickUpper'),
    read('idle0'),
    read('idle1'),
    read('liquidity'),
    read('totalSupply'),
    read('totalValue'),
  ])
  return {
    hook,
    curator,
    perfBps,
    poolId,
    tickLower,
    tickUpper,
    idle0,
    idle1,
    liquidity,
    totalSupply,
    totalValue,
  }
}

type VaultGetter =
  | 'hook'
  | 'curator'
  | 'perfBps'
  | 'id'
  | 'tickLower'
  | 'tickUpper'
  | 'idle0'
  | 'idle1'
  | 'liquidity'
  | 'totalSupply'
  | 'totalValue'

export async function getLp(client: Client, { vault, lp }: LpParams) {
  const [account, shares] = await Promise.all([
    readContract(client, { address: vault, abi: netVaultAbi, functionName: 'getLp', args: [lp] }),
    readContract(client, { address: vault, abi: netVaultAbi, functionName: 'balanceOf', args: [lp] }),
  ])
  return { ...account, shares }
}

export function getPendingTotals(client: Client, { vault, lp }: LpParams) {
  return readContract(client, { address: vault, abi: netVaultAbi, functionName: 'pendingTotals', args: [lp] })
}

export async function getPendingNet(client: Client, { vault, lp }: LpParams) {
  const [netC, netF] = await readContract(client, {
    address: vault,
    abi: netVaultAbi,
    functionName: 'pendingNet',
    args: [lp],
  })
  return { netC, netF }
}

export async function previewExitFee(client: Client, { vault, lp, shares }: LpParams & { shares: bigint }) {
  const [fee, excess, h] = await readContract(client, {
    address: vault,
    abi: netVaultAbi,
    functionName: 'previewExitFee',
    args: [lp, shares],
  })
  return { fee, excess, h }
}
