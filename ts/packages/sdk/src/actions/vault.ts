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
    idle0,
    idle1,
    liquidity,
    totalSupply,
    totalValue,
    maxRebalCostBps,
    maxDriftBps,
    accountant,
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
    read('MAX_REBAL_COST_BPS'),
    read('MAX_DRIFT_BPS'),
    read('accountant'),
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
    /** Cap on a rebalance swap's cost at P̂, in bps of the vault value (`RebalCostTooHigh` above it). */
    maxRebalCostBps,
    /** Max |live price / P̂ − 1| in bps for `deposit` and `withdraw` (`Drift` above it). */
    maxDriftBps,
    /** `NetAccountant`: per-LP accounts and the exit fee. */
    accountant,
  }
}

/**
 * Rebalance guards: cooldown, window cost cap and their state. Not part of `getVault`, since vaults
 * deployed before the guards do not have these getters.
 */
export async function getRebalGuards(client: Client, { vault }: VaultParams) {
  const read = <const fn extends RebalGuardGetter>(functionName: fn) =>
    readContract(client, { address: vault, abi: netVaultAbi, functionName })
  const [minRebalInterval, rebalWindow, maxRebalWindowBps, lastRebalTs, windowStart, windowCostBps] =
    await Promise.all([
      read('MIN_REBAL_INTERVAL'),
      read('REBAL_WINDOW'),
      read('MAX_REBAL_WINDOW_BPS'),
      read('lastRebalTs'),
      read('windowStart'),
      read('windowCostBps'),
    ])
  return {
    /** Min seconds between two rebalances (`RebalTooSoon` inside it). */
    minRebalInterval,
    /** Length of the fixed cost window, in seconds. */
    rebalWindow,
    /** Cap on Σ ⌈cost·1e4 / V⌉ over the window's rebalances (`RebalWindowCapHit` above it). */
    maxRebalWindowBps,
    /** Timestamp of the last rebalance (0: none yet). */
    lastRebalTs,
    /** Start of the current cost window. */
    windowStart,
    /** Bps booked in the window starting at `windowStart`. */
    windowCostBps,
  }
}

type RebalGuardGetter =
  | 'MIN_REBAL_INTERVAL'
  | 'REBAL_WINDOW'
  | 'MAX_REBAL_WINDOW_BPS'
  | 'lastRebalTs'
  | 'windowStart'
  | 'windowCostBps'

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
  | 'MAX_REBAL_COST_BPS'
  | 'MAX_DRIFT_BPS'
  | 'accountant'

export async function getLp(client: Client, p: LpParams) {
  const [account, shares] = await Promise.all([
    accountantOf(client, p).then((address) =>
      readContract(client, { address, abi: netAccountantAbi, functionName: 'getLp', args: [p.lp] }),
    ),
    readContract(client, { address: p.vault, abi: netVaultAbi, functionName: 'balanceOf', args: [p.lp] }),
  ])
  return { ...account, shares }
}

export async function getPendingTotals(client: Client, p: LpParams) {
  const address = await accountantOf(client, p)
  return readContract(client, { address, abi: netAccountantAbi, functionName: 'pendingTotals', args: [p.lp] })
}

export async function getPendingNet(client: Client, p: LpParams) {
  const [netC, netF] = await readContract(client, {
    address: await accountantOf(client, p),
    abi: netAccountantAbi,
    functionName: 'pendingNet',
    args: [p.lp],
  })
  return { netC, netF }
}

export async function previewExitFee(client: Client, p: LpParams & { shares: bigint }) {
  const [fee, excess, h] = await readContract(client, {
    address: await accountantOf(client, p),
    abi: netAccountantAbi,
    functionName: 'previewExitFee',
    args: [p.lp, p.shares],
  })
  return { fee, excess, h }
}
