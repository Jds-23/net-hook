import {
  approveCall,
  createPairAndPoolCall,
  createVaultCall,
  demoDeployment,
  demoPoolKey,
  depositCalls,
  getLp,
  getPendingNet,
  getPendingPnlSinceEntry,
  netHookAbi,
  parsePairCreated,
  parseVaultCreated,
  parseWithdraw,
  pokeCall,
  previewExitFee,
  rebalanceCall,
  stateViewAbi,
  swapCall,
  vaultErrorMessage,
  withdrawCall,
} from '@net-hook/sdk'
import { useSyncExternalStore } from 'react'
import {
  type Address,
  type Client,
  erc20Abi,
  type Hex,
  maxUint256,
  type TransactionReceipt,
  toHex,
} from 'viem'
import { getBlock, readContract, waitForTransactionReceipt } from 'viem/actions'
import { errorMessage } from './format.ts'
import type { SmartAccountClient } from './smartAccount.ts'
import { executeUserOp, type UserOpState } from './userOp.ts'

export const STEPS = ['name', 'intro', 'prepare', 'deposit', 'sim', 'payout', 'result'] as const
export type Step = (typeof STEPS)[number]

export type Round = {
  i: number
  tickBefore: number
  tickLow: number
  tickAfter: number
  sellTs: number
  buyTs: number
  sellTx: Hex
  buyTx: Hex
  vaultFees: bigint
  vaultLvr: bigint
}

export type Preview = {
  x0Dep: bigint
  y0Dep: bigint
  shares: bigint
  vaultFees: bigint
  vaultLvr: bigint
  rebalanceCost: bigint
  benchmarkFees: bigint
  benchmarkLvr: bigint
  netVault: bigint
  netBenchmark: bigint
  fee: bigint
  excess: bigint
  h: bigint
}

export type DemoFlow = {
  v: 1
  step: Step
  name: string
  hook?: { window: number; minHold: number }
  pair?: { token0: Address; token1: Address; poolId: Hex; sym0: string; sym1: string; tx: Hex }
  vault?: { vault: Address; accountant: Address; tx: Hex }
  deposit?: { tx: Hex; ts: number; tick: number }
  sell?: { i: number; tickBefore: number; tickLow: number; ts: number; tx: Hex }
  rounds: Round[]
  rebalance?: { tx: Hex; ts: number; afterRound: number }
  lastTs?: number
  pokes: { tx: Hex; ts: number }[]
  pending?: { label: string; userOpHash: Hex }
  preview?: Preview
  withdraw?: {
    tx: Hex
    out0: bigint
    out1: bigint
    fee0: bigint
    fee1: bigint
    excess: bigint
    hodlPnl: bigint
  }
}

const STORAGE = 'net-hook:demo-flow'
const fresh = (): DemoFlow => ({ v: 1, step: 'name', name: '', rounds: [], pokes: [] })

const serialize = (f: DemoFlow) => JSON.stringify(f, (_, v) => (typeof v === 'bigint' ? `${v}n` : v))
const deserialize = (s: string): DemoFlow =>
  JSON.parse(s, (_, v) => (typeof v === 'string' && /^-?\d+n$/.test(v) ? BigInt(v.slice(0, -1)) : v))

function load(): DemoFlow {
  try {
    const s = localStorage.getItem(STORAGE)
    if (s) {
      const f = deserialize(s)
      if (f.v === 1) return f
    }
  } catch {}
  return fresh()
}

let flow = load()
const flowListeners = new Set<() => void>()
let generation = 0

export const getFlow = () => flow

export function setFlow(patch: Partial<DemoFlow>) {
  flow = { ...flow, ...patch }
  try {
    localStorage.setItem(STORAGE, serialize(flow))
  } catch {}
  for (const l of flowListeners) l()
}

/** The persisted wizard state; survives a reload. */
export const useDemoFlow = () =>
  useSyncExternalStore(
    (l) => {
      flowListeners.add(l)
      return () => flowListeners.delete(l)
    },
    () => flow,
  )

export type Live = {
  running: Step | undefined
  label?: string
  op: UserOpState
  wait?: { label: string; remaining: number; total: number }
  error?: string
  errorStep?: Step
}

let live: Live = { running: undefined, op: { phase: 'idle' } }
const liveListeners = new Set<() => void>()

function setLive(patch: Partial<Live>) {
  live = { ...live, ...patch }
  for (const l of liveListeners) l()
}

/** What the runner is doing now: the current userOp, a countdown, or the last error. Not persisted. */
export const useDemoLive = () =>
  useSyncExternalStore(
    (l) => {
      liveListeners.add(l)
      return () => liveListeners.delete(l)
    },
    () => live,
  )

/** Clears the wizard (the account keys stay) and stops any running step. */
export function resetFlow() {
  generation++
  try {
    localStorage.removeItem(STORAGE)
  } catch {}
  flow = fresh()
  for (const l of flowListeners) l()
  setLive({ running: undefined, label: undefined, op: { phase: 'idle' }, wait: undefined, error: undefined })
}

export type RunContext = {
  pub: Client
  lp: SmartAccountClient
  curator: SmartAccountClient
}

class Stopped extends Error {}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

let current: Promise<void> | undefined
let currentGen = -1
let activePub: Client | undefined

/**
 * Runs (or resumes) the work of `step` from the persisted state. One runner at a time: a call while
 * one is active returns the active one. Errors land in `useDemoLive().error`.
 */
export function runStep(step: Step, ctx: RunContext): Promise<void> {
  if (current) return currentGen === generation ? current : current.then(() => runStep(step, ctx))
  const gen = generation
  currentGen = gen
  activePub = ctx.pub
  const guard = () => {
    if (gen !== generation) throw new Stopped()
  }
  const runner = { prepare: runPrepare, deposit: runDeposit, sim: runSim, payout: runPayout }[
    step as 'prepare' | 'deposit' | 'sim' | 'payout'
  ]
  if (!runner) return Promise.resolve()
  setLive({ running: step, error: undefined, errorStep: undefined, wait: undefined, op: { phase: 'idle' } })
  current = runner(ctx, guard)
    .catch((e) => {
      if (e instanceof Stopped) return
      setLive({ error: vaultErrorMessage(e) ?? errorMessage(e), errorStep: step })
    })
    .finally(() => {
      current = undefined
      if (gen === generation) setLive({ running: undefined, label: undefined, wait: undefined })
    })
  return current
}

type Guard = () => void

async function op(
  client: SmartAccountClient,
  calls: Parameters<typeof executeUserOp>[1],
  label: string,
  guard: Guard,
): Promise<TransactionReceipt> {
  guard()
  setLive({ label, wait: undefined, op: { phase: 'idle' } })
  const pending = getFlow().pending
  let receipt: TransactionReceipt | undefined
  if (pending?.label === label) {
    setLive({ op: { phase: 'bundling', attempt: 1, userOpHash: pending.userOpHash } })
    const r = await client.waitForUserOperationReceipt({ hash: pending.userOpHash }).catch(() => undefined)
    if (r?.success) {
      receipt = r.receipt
      setLive({ op: { phase: 'confirmed', userOpHash: pending.userOpHash, txHash: receipt.transactionHash } })
    } else setFlow({ pending: undefined })
    guard()
  }
  if (!receipt) {
    receipt = await executeUserOp(client, calls, (s) => {
      if (s.phase === 'bundling') setFlow({ pending: { label, userOpHash: s.userOpHash } })
      setLive({ op: s })
    })
  }
  guard()
  if (activePub)
    await retry(() => waitForTransactionReceipt(activePub as Client, { hash: receipt.transactionHash }))
  guard()
  return receipt
}

async function retry<T>(fn: () => Promise<T>, tries = 5): Promise<T> {
  for (let i = 1; ; i++) {
    try {
      return await fn()
    } catch (e) {
      if (i >= tries) throw e
      await sleep(500 * i)
    }
  }
}

async function chainNow(pub: Client) {
  return Number((await retry(() => getBlock(pub))).timestamp)
}

async function blockTs(pub: Client, blockNumber: bigint) {
  return Number((await retry(() => getBlock(pub, { blockNumber }))).timestamp)
}

async function waitUntil(pub: Client, target: number, label: string, guard: Guard) {
  const total = Math.max(0, target - (await chainNow(pub)))
  for (;;) {
    guard()
    const now = await chainNow(pub)
    guard()
    const remaining = target - now
    setLive({ label, wait: { label, remaining: Math.max(0, remaining), total } })
    if (remaining <= 0) break
    await sleep(1000)
  }
  setLive({ wait: undefined })
}

async function tickAt(pub: Client, poolId: Hex, blockNumber?: bigint) {
  const [, tick] = await retry(() =>
    readContract(pub, {
      address: demoDeployment.stateView,
      abi: stateViewAbi,
      functionName: 'getSlot0',
      args: [poolId],
      blockNumber,
    }),
  )
  return tick
}

/** The hook's price window W (`WINDOW_HIGH_FEE`) and `minHold(W)`. */
export async function readHookParams(pub: Client) {
  const window = await readContract(pub, {
    address: demoDeployment.hook,
    abi: netHookAbi,
    functionName: 'WINDOW_HIGH_FEE',
  })
  const minHold = await readContract(pub, {
    address: demoDeployment.hook,
    abi: netHookAbi,
    functionName: 'minHold',
    args: [BigInt(window)],
  })
  return { window: Number(window), minHold: Number(minHold) }
}

const keyOf = (f: DemoFlow) => {
  if (!f.pair) throw new Error('no pool yet')
  return demoPoolKey(f.pair.token0, f.pair.token1)
}

function need<T>(v: T | undefined, what: string): T {
  if (v === undefined) throw new Error(`missing ${what}; start over`)
  return v
}

async function runPrepare({ pub, curator, lp }: RunContext, guard: Guard) {
  const d = demoDeployment
  if (!getFlow().pair) {
    const r = await op(
      curator,
      [
        createPairAndPoolCall({
          factory: d.demoPoolFactory,
          name: getFlow().name,
          hook: d.hook,
          lp: lp.account.address,
          curator: curator.account.address,
        }),
      ],
      `Deploying ${getFlow().name} tokens and pool`,
      guard,
    )
    const p = parsePairCreated(r)
    const key = demoPoolKey(p.token0, p.token1)
    const [sym0, sym1] = await Promise.all(
      [key.currency0, key.currency1].map((address) =>
        retry(() =>
          readContract(pub, { address, abi: erc20Abi, functionName: 'symbol', blockNumber: r.blockNumber }),
        ),
      ),
    )
    guard()
    setFlow({
      pair: {
        token0: key.currency0,
        token1: key.currency1,
        poolId: p.poolId,
        sym0: sym0 ?? 'token0',
        sym1: sym1 ?? 'token1',
        tx: r.transactionHash,
      },
    })
  }
  if (!getFlow().vault) {
    const key = keyOf(getFlow())
    const salt = toHex(crypto.getRandomValues(new Uint8Array(32)))
    const r = await op(
      curator,
      [
        approveCall({ token: key.currency0, spender: d.swapRouter, amount: maxUint256 }),
        approveCall({ token: key.currency1, spender: d.swapRouter, amount: maxUint256 }),
        createVaultCall({
          factory: d.vaultFactory,
          key,
          curator: curator.account.address,
          perfBps: d.perfBps,
          tickLower: d.range[0],
          tickUpper: d.range[1],
          maxRebalCostBps: d.maxRebalCostBps,
          maxDriftBps: d.maxDriftBps,
          salt,
        }),
      ],
      'Deploying the vault',
      guard,
    )
    const v = parseVaultCreated(r)
    setFlow({ vault: { vault: v.vault, accountant: v.accountant, tx: r.transactionHash } })
  }
}

async function runDeposit({ pub, lp }: RunContext, guard: Guard) {
  const f = getFlow()
  if (f.deposit) return
  const pair = need(f.pair, 'pool')
  const vault = need(f.vault, 'vault')
  const d = demoDeployment
  const r = await op(
    lp,
    depositCalls({
      vault: vault.vault,
      token0: pair.token0,
      token1: pair.token1,
      amount0Max: d.lpAmount,
      amount1Max: d.lpAmount,
      minShares: 0n,
    }),
    'Depositing into the vault',
    guard,
  )
  const [ts, tick] = await Promise.all([blockTs(pub, r.blockNumber), tickAt(pub, pair.poolId, r.blockNumber)])
  guard()
  setFlow({ deposit: { tx: r.transactionHash, ts, tick } })
}

/** Pause between rounds, in seconds of chain time. */
export const ROUND_GAP_S = 8

async function runSim({ pub, curator, lp }: RunContext, guard: Guard) {
  const d = demoDeployment
  if (!getFlow().hook) {
    const hook = await readHookParams(pub)
    guard()
    setFlow({ hook })
  }
  for (;;) {
    guard()
    const f = getFlow()
    const pair = need(f.pair, 'pool')
    const vault = need(f.vault, 'vault')
    const dep = need(f.deposit, 'deposit')
    const hook = need(f.hook, 'hook parameters')
    const key = keyOf(f)
    const done = f.rounds.length

    if (done >= d.rebalanceAfter && !f.rebalance) {
      const r = await op(
        curator,
        [
          rebalanceCall({
            vault: vault.vault,
            tickLower: d.rebalanceRange[0],
            tickUpper: d.rebalanceRange[1],
          }),
        ],
        `Curator rebalancing to [${d.rebalanceRange[0]}, ${d.rebalanceRange[1]})`,
        guard,
      )
      const ts = await blockTs(pub, r.blockNumber)
      guard()
      setFlow({ rebalance: { tx: r.transactionHash, ts, afterRound: done }, lastTs: ts })
      continue
    }

    if (done < d.rounds) {
      const i = done + 1
      if (!f.sell) {
        if (f.lastTs !== undefined) await waitUntil(pub, f.lastTs + ROUND_GAP_S, 'Market pause', guard)
        const tickBefore = await tickAt(pub, pair.poolId)
        const r = await op(
          curator,
          [swapCall({ router: d.swapRouter, key, zeroForOne: true, amountSpecified: -d.roundAmount })],
          `Round ${i}/${d.rounds}: trader sells ${pair.sym0}`,
          guard,
        )
        const [tickLow, ts] = await Promise.all([
          tickAt(pub, pair.poolId, r.blockNumber),
          blockTs(pub, r.blockNumber),
        ])
        guard()
        setFlow({ sell: { i, tickBefore, tickLow, ts, tx: r.transactionHash } })
        continue
      }
      const r = await op(
        curator,
        [swapCall({ router: d.swapRouter, key, zeroForOne: false, amountSpecified: d.roundAmount })],
        `Round ${i}/${d.rounds}: trader buys ${pair.sym0} back`,
        guard,
      )
      const [tickAfter, ts, pnl] = await Promise.all([
        tickAt(pub, pair.poolId, r.blockNumber),
        blockTs(pub, r.blockNumber),
        getPendingPnlSinceEntry(pub, {
          vault: vault.vault,
          accountant: vault.accountant,
          lp: lp.account.address,
        }),
      ])
      guard()
      const sell = f.sell
      setFlow({
        rounds: [
          ...f.rounds,
          {
            i,
            tickBefore: sell.tickBefore,
            tickLow: sell.tickLow,
            tickAfter,
            sellTs: sell.ts,
            buyTs: ts,
            sellTx: sell.tx,
            buyTx: r.transactionHash,
            vaultFees: pnl.vaultFees,
            vaultLvr: pnl.vaultLvr,
          },
        ],
        sell: undefined,
        lastTs: ts,
      })
      continue
    }

    const holdEnd = dep.ts + hook.minHold + 1
    const quietEnd = Math.max(holdEnd, f.lastTs ?? 0) + hook.window + 1
    if (f.pokes.length === 0) {
      await waitUntil(pub, holdEnd, `Minimum hold (${hook.minHold}s)`, guard)
      await waitUntil(pub, quietEnd, 'Quiet window so the mean price settles', guard)
    } else if (f.pokes[0] && f.pokes.length === 1) {
      await waitUntil(pub, f.pokes[0].ts + 2, 'Next block', guard)
    } else {
      setFlow({ step: 'payout' })
      return
    }
    const r = await op(
      curator,
      [pokeCall({ router: d.lpRouter, key })],
      `Closing the price window (${f.pokes.length + 1}/2)`,
      guard,
    )
    const ts = await blockTs(pub, r.blockNumber)
    guard()
    setFlow({ pokes: [...getFlow().pokes, { tx: r.transactionHash, ts }] })
  }
}

async function runPayout({ pub, lp }: RunContext, guard: Guard) {
  const f = getFlow()
  if (f.withdraw) return
  const vault = need(f.vault, 'vault')
  const p = { vault: vault.vault, accountant: vault.accountant, lp: lp.account.address }
  setLive({ label: 'Reading your account' })
  const [account, pnl, net] = await Promise.all([
    getLp(pub, p),
    getPendingPnlSinceEntry(pub, p),
    getPendingNet(pub, p),
  ])
  if (account.shares === 0n) throw new Error('No vault shares to withdraw')
  const exit = await previewExitFee(pub, { ...p, shares: account.shares })
  guard()
  setFlow({
    preview: {
      x0Dep: account.x0Dep,
      y0Dep: account.y0Dep,
      shares: account.shares,
      vaultFees: pnl.vaultFees,
      vaultLvr: pnl.vaultLvr,
      rebalanceCost: pnl.rebalanceCost,
      benchmarkFees: pnl.benchmarkFees,
      benchmarkLvr: pnl.benchmarkLvr,
      netVault: net.netVault,
      netBenchmark: net.netBenchmark,
      fee: exit.fee,
      excess: exit.excess,
      h: exit.h,
    },
  })
  const r = await op(
    lp,
    [withdrawCall({ vault: vault.vault, shares: account.shares, to: lp.account.address })],
    'Withdrawing your liquidity',
    guard,
  )
  const w = parseWithdraw(r)
  setFlow({ withdraw: { tx: r.transactionHash, ...w }, step: 'result' })
}

/** Signed fixed-point view of an 18-decimal amount, cut (not rounded) to `dp` digits. */
export function fixed(v: bigint, dp = 4) {
  const neg = v < 0n
  const a = neg ? -v : v
  const unit = 10n ** 18n
  const frac = ((a % unit) / 10n ** BigInt(18 - dp)).toString().padStart(dp, '0')
  return `${neg ? '-' : ''}${a / unit}.${frac}`
}

export const signed = (v: bigint, dp = 4) => (v > 0n ? `+${fixed(v, dp)}` : fixed(v, dp))
