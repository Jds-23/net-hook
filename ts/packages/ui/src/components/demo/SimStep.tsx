import { useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { demoDeployment } from '@/lib/demoSdk.ts'
import { tokens } from '@/lib/format.ts'
import { LiveStatus, StepFrame, TxLink, useAutoRun } from './common.tsx'
import { TickChart } from './TickChart.tsx'

const d = demoDeployment

export function SimStep() {
  const flow = useDemoFlow()
  const live = useDemoLive()
  useAutoRun('sim', false)
  const sym0 = flow.pair?.sym0 ?? 'token0'

  return (
    <StepFrame
      index={5}
      title="Market simulation"
      lead={`Each round the trader sells ${tokens(d.roundAmount)} ${sym0}, then buys it back in a separate userOp: the vault earns fees and the hook meters the LVR. After round ${d.rebalanceAfter} the curator narrows the range to [${d.rebalanceRange[0]}, ${d.rebalanceRange[1]}). Then the price window closes.`}
    >
      <TickChart flow={flow} />
      <LiveStatus step="sim" />
      <div className="border-2 border-th_base-border bg-th_base-bg text-sm">
        <div className="grid grid-cols-[3rem_1fr_auto] gap-x-4 border-ir_ink border-b-2 px-4 py-2 font-display font-bold text-xs uppercase tracking-[0.06em] md:grid-cols-[3rem_1fr_8rem_8rem_auto]">
          <span>Round</span>
          <span>Tick before → low → after</span>
          <span className="hidden text-right md:block">Vault fees</span>
          <span className="hidden text-right md:block">LVR</span>
          <span className="text-right">Txs</span>
        </div>
        {Array.from({ length: d.rounds }, (_, k) => k + 1).map((i) => {
          const r = flow.rounds[i - 1]
          const half = flow.sell?.i === i ? flow.sell : undefined
          const active = !r && (half || (live.running === 'sim' && flow.rounds.length === i - 1))
          return (
            <div key={i}>
              <div
                className={`grid grid-cols-[3rem_1fr_auto] items-center gap-x-4 border-th_separator border-b border-dashed px-4 py-2 md:grid-cols-[3rem_1fr_8rem_8rem_auto] ${
                  r ? '' : active ? 'bg-ir_accent-tint' : 'text-th_base-secondary'
                }`}
              >
                <span className="font-mono">
                  {i}/{d.rounds}
                </span>
                <span className="font-mono tabular-nums">
                  {r
                    ? `${r.tickBefore} → ${r.tickLow} → ${r.tickAfter}`
                    : half
                      ? `${half.tickBefore} → ${half.tickLow} → …`
                      : active
                        ? 'trading…'
                        : '—'}
                </span>
                <span className="hidden text-right font-mono tabular-nums md:block">
                  {r ? tokens(r.vaultFees, 4) : ''}
                </span>
                <span className="hidden text-right font-mono tabular-nums md:block">
                  {r ? tokens(r.vaultLvr, 4) : ''}
                </span>
                <span className="flex justify-end gap-3 text-xs">
                  {(r?.sellTx ?? half?.tx) && (
                    <TxLink hash={(r?.sellTx ?? half?.tx) as string} label="sell" />
                  )}
                  {r && <TxLink hash={r.buyTx} label="buy" />}
                </span>
                {r && (
                  <span className="col-span-2 col-start-2 font-mono text-th_base-secondary text-xs md:hidden">
                    fees {tokens(r.vaultFees, 4)} · LVR {tokens(r.vaultLvr, 4)}
                  </span>
                )}
              </div>
              {flow.rebalance && flow.rebalance.afterRound === i && (
                <div className="flex items-center justify-between gap-4 border-th_separator border-b border-dashed bg-th_base-alt px-4 py-2">
                  <span>
                    Curator rebalanced to [{d.rebalanceRange[0]}, {d.rebalanceRange[1]})
                  </span>
                  <TxLink hash={flow.rebalance.tx} label="rebalance" />
                </div>
              )}
            </div>
          )
        })}
        <div className="flex flex-wrap items-center justify-between gap-4 px-4 py-2">
          <span className={flow.pokes.length === 2 ? '' : 'text-th_base-secondary'}>
            Price window closed ({flow.pokes.length}/2 pokes)
          </span>
          <span className="flex gap-3 text-xs">
            {flow.pokes.map((p, k) => (
              <TxLink key={p.tx} hash={p.tx} label={`poke ${k + 1}`} />
            ))}
          </span>
        </div>
      </div>
      <p className="text-th_base-secondary text-xs">
        Fees and LVR are your share since entry, in {sym0} at the pool's mean price.
      </p>
    </StepFrame>
  )
}
