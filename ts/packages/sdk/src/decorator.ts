import type { Client } from 'viem'
import * as events from './actions/events.ts'
import * as hook from './actions/hook.ts'
import * as vault from './actions/vault.ts'
import * as writes from './actions/writes.ts'

type Bind<fn> = fn extends (client: Client, ...args: infer rest) => infer r ? (...args: rest) => r : never

export function netActions() {
  return (client: Client) => ({
    getMeter: ((p) => hook.getMeter(client, p)) as Bind<typeof hook.getMeter>,
    getMeanTick: ((p) => hook.getMeanTick(client, p)) as Bind<typeof hook.getMeanTick>,
    getPhiG: ((p) => hook.getPhiG(client, p)) as Bind<typeof hook.getPhiG>,
    getCloseState: ((p) => hook.getCloseState(client, p)) as Bind<typeof hook.getCloseState>,
    getGrowth: ((p) => hook.getGrowth(client, p)) as Bind<typeof hook.getGrowth>,
    isRegistered: ((p) => hook.isRegistered(client, p)) as Bind<typeof hook.isRegistered>,
    getVault: ((p) => vault.getVault(client, p)) as Bind<typeof vault.getVault>,
    getAccountant: ((p) => vault.getAccountant(client, p)) as Bind<typeof vault.getAccountant>,
    getRebalGuards: ((p) => vault.getRebalGuards(client, p)) as Bind<typeof vault.getRebalGuards>,
    getLp: ((p) => vault.getLp(client, p)) as Bind<typeof vault.getLp>,
    getPendingTotals: ((p) => vault.getPendingTotals(client, p)) as Bind<typeof vault.getPendingTotals>,
    getPendingNet: ((p) => vault.getPendingNet(client, p)) as Bind<typeof vault.getPendingNet>,
    previewExitFee: ((p) => vault.previewExitFee(client, p)) as Bind<typeof vault.previewExitFee>,
    getHistory: ((p) => events.getHistory(client, p)) as Bind<typeof events.getHistory>,
    watchEvents: ((p) => events.watchEvents(client, p)) as Bind<typeof events.watchEvents>,
  })
}

type WalletClient = Parameters<typeof writes.deposit>[0]
type BindW<fn> = fn extends (client: WalletClient, ...args: infer rest) => infer r
  ? (...args: rest) => r
  : never

export function netWalletActions() {
  return (client: WalletClient) => ({
    deposit: ((p) => writes.deposit(client, p)) as BindW<typeof writes.deposit>,
    withdraw: ((p) => writes.withdraw(client, p)) as BindW<typeof writes.withdraw>,
    emergencyWithdraw: ((p) => writes.emergencyWithdraw(client, p)) as BindW<typeof writes.emergencyWithdraw>,
    rebalance: ((p) => writes.rebalance(client, p)) as BindW<typeof writes.rebalance>,
    mint: ((p) => writes.mint(client, p)) as BindW<typeof writes.mint>,
  })
}
