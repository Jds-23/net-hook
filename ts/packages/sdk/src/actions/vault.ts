import type { Address, Client } from 'viem'
import { readContract } from 'viem/actions'
import { netAccountantAbi, netVaultAbi } from '../generated.ts'

type VaultParams = { vault: Address }
type LpParams = VaultParams & {
  lp: Address
  /** The vault's `NetAccountant` (see `Deployment.accountant`); read from `vault.accountant()` when omitted. */
  accountant?: Address
}

/** The vault's `NetAccountant`: per-LP accounts, exit fee and the LP previews (#32). */
export function getAccountant(client: Client, { vault }: VaultParams) {
  return readContract(client, { address: vault, abi: netVaultAbi, functionName: 'accountant' })
}

async function accountantOf(client: Client, { vault, accountant }: LpParams) {
  return accountant ?? getAccountant(client, { vault })
}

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
    idleToken0,
    idleToken1,
    liquidity,
    totalSupply,
    totalValueAtHat,
    maxRebalanceCostBps,
    maxDriftBps,
    accountant,
  ] = await Promise.all([
    read('hook'),
    read('curator'),
    read('perfBps'),
    read('poolId'),
    read('tickLower'),
    read('tickUpper'),
    read('idleToken0'),
    read('idleToken1'),
    read('liquidity'),
    read('totalSupply'),
    read('totalValueAtHat'),
    read('maxRebalanceCostBps'),
    read('maxDriftBps'),
    read('accountant'),
  ])
  return {
    hook,
    curator,
    perfBps,
    poolId,
    tickLower,
    tickUpper,
    idleToken0,
    idleToken1,
    liquidity,
    totalSupply,
    totalValueAtHat,
    /** Cap on a rebalance swap's cost at P̂, in bps of the vault value (`RebalanceCostTooHigh` above it). */
    maxRebalanceCostBps,
    /** Max |live price / P̂ − 1| in bps for `deposit` and `withdraw` (`Drift` above it). */
    maxDriftBps,
    /** `NetAccountant`: per-LP accounts and the exit fee. */
    accountant,
  }
}

type VaultGetter =
  | 'hook'
  | 'curator'
  | 'perfBps'
  | 'poolId'
  | 'tickLower'
  | 'tickUpper'
  | 'idleToken0'
  | 'idleToken1'
  | 'liquidity'
  | 'totalSupply'
  | 'totalValueAtHat'
  | 'maxRebalanceCostBps'
  | 'maxDriftBps'
  | 'accountant'

/** The LP's `NetAccountant` account (entryTimestamp, principal, vault side, benchmark side, hurdleCarry) plus its vault shares. */
export async function getAccount(client: Client, p: LpParams) {
  const [account, shares] = await Promise.all([
    accountantOf(client, p).then((address) =>
      readContract(client, { address, abi: netAccountantAbi, functionName: 'getAccount', args: [p.lp] }),
    ),
    readContract(client, { address: p.vault, abi: netVaultAbi, functionName: 'balanceOf', args: [p.lp] }),
  ])
  return { ...account, shares }
}

/** P&L since entry if the LP exited now: vaultFees, vaultLvr, rebalanceCost, benchmarkFees, benchmarkLvr (token1). */
export async function getPendingPnlSinceEntry(client: Client, p: LpParams) {
  const address = await accountantOf(client, p)
  return readContract(client, {
    address,
    abi: netAccountantAbi,
    functionName: 'pendingPnlSinceEntry',
    args: [p.lp],
  })
}

export async function getPendingNet(client: Client, p: LpParams) {
  const [netVault, netBenchmark] = await readContract(client, {
    address: await accountantOf(client, p),
    abi: netAccountantAbi,
    functionName: 'pendingNet',
    args: [p.lp],
  })
  return { netVault, netBenchmark }
}

export async function previewExitFee(client: Client, p: LpParams & { shares: bigint }) {
  const quote = await readContract(client, {
    address: await accountantOf(client, p),
    abi: netAccountantAbi,
    functionName: 'previewExitFee',
    args: [p.lp, p.shares],
  })
  return {
    fee: quote.fee,
    /** E′ = net_c − max(net_f, 0) − hurdleCarry, whole account (what the fee is the min of with H). */
    excessOverHurdle: quote.excessOverHurdle,
    /** H: P&L vs HODL at the quote's price, whole account. */
    pnlVsHodl: quote.pnlVsHodl,
  }
}
