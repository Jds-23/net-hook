import { demoDeployment } from '@net-hook/sdk'
import { Fragment } from 'react'
import { useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { tokens } from '@/lib/format.ts'
import { Bento, LiveStatus, StepFrame, Tile, TxLink, useAutoRun } from './common.tsx'
import { TickChart } from './TickChart.tsx'

const d = demoDeployment
const COLS =
  'grid grid-cols-[2.5rem_minmax(0,1fr)_auto] gap-x-3 @lg:grid-cols-[2.5rem_minmax(0,1fr)_4.5rem_4.5rem_auto]'

export function SimStep() {
  const flow = useDemoFlow()
  const live = useDemoLive()
  useAutoRun('sim', false)
  const sym0 = flow.pair?.sym0 ?? 'token0'

  return (
    <StepFrame
      index={5}
      title="Market simulation"
      lead={`Each round sells ${tokens(d.roundAmount)} ${sym0} and buys it back: the vault earns fees, the hook meters LVR. After round ${d.rebalanceAfter} the curator narrows to [${d.rebalanceRange[0]}, ${d.rebalanceRange[1]}).`}
    >
      <Bento>
        <Tile title="Pool tick and vault range" className="md:col-span-6 lg:col-span-7">
          <TickChart flow={flow} className="md:aspect-auto md:min-h-0 md:flex-1" />
          <LiveStatus step="sim" compact className="flex-none" />
        </Tile>
        <Tile
          title="Rounds"
          className="md:col-span-6 lg:col-span-5"
          footer={
            <>
              <div className="flex flex-wrap items-center justify-between gap-x-4 gap-y-1 border-ir_ink border-t-2 pt-2">
                <span className={flow.pokes.length === 2 ? '' : 'text-th_base-secondary'}>
                  Price window closed ({flow.pokes.length}/2 pokes)
                </span>
                <span className="flex gap-3 text-xs">
                  {flow.pokes.map((p, k) => (
                    <TxLink key={p.tx} hash={p.tx} label={`poke ${k + 1}`} />
                  ))}
                </span>
              </div>
              <p className="text-th_base-secondary text-xs">
                Fees and LVR: your share since entry, in {sym0} at the pool's mean price.
              </p>
            </>
          }
        >
          <div className="@container flex min-h-0 flex-1 flex-col">
            <div
              className={`${COLS} flex-none border-ir_ink border-b-2 pb-1 font-display font-bold text-xs uppercase tracking-[0.06em]`}
            >
              <span>#</span>
              <span>Tick before → low → after</span>
              <span className="hidden text-right @lg:block">Fees</span>
              <span className="hidden text-right @lg:block">LVR</span>
              <span className="text-right">Txs</span>
            </div>
            {Array.from({ length: d.rounds }, (_, k) => k + 1).map((i) => {
              const r = flow.rounds[i - 1]
              const half = flow.sell?.i === i ? flow.sell : undefined
              const active = !r && (half || (live.running === 'sim' && flow.rounds.length === i - 1))
              return (
                <Fragment key={i}>
                  <div
                    className={`${COLS} flex-1 content-center items-center border-th_separator border-b border-dashed py-1 ${
                      r ? '' : active ? 'bg-ir_accent-tint' : 'text-th_base-secondary'
                    }`}
                  >
                    <span className="font-mono text-xs">
                      {i}/{d.rounds}
                    </span>
                    <span className="truncate font-mono tabular-nums">
                      {r
                        ? `${r.tickBefore} → ${r.tickLow} → ${r.tickAfter}`
                        : half
                          ? `${half.tickBefore} → ${half.tickLow} → …`
                          : active
                            ? 'trading…'
                            : '—'}
                    </span>
                    <span className="hidden text-right font-mono text-xs tabular-nums @lg:block">
                      {r ? tokens(r.vaultFees, 4) : ''}
                    </span>
                    <span className="hidden text-right font-mono text-xs tabular-nums @lg:block">
                      {r ? tokens(r.vaultLvr, 4) : ''}
                    </span>
                    <span className="flex justify-end gap-2 text-xs">
                      {(r?.sellTx ?? half?.tx) && (
                        <TxLink hash={(r?.sellTx ?? half?.tx) as string} label="sell" />
                      )}
                      {r && <TxLink hash={r.buyTx} label="buy" />}
                    </span>
                    {r && (
                      <span className="col-span-2 col-start-2 font-mono text-th_base-secondary text-xs @lg:hidden">
                        fees {tokens(r.vaultFees, 4)} · LVR {tokens(r.vaultLvr, 4)}
                      </span>
                    )}
                  </div>
                  {flow.rebalance && flow.rebalance.afterRound === i && (
                    <div className="flex flex-none items-center justify-between gap-4 border-th_separator border-b border-dashed bg-th_base-alt px-2 py-1 text-xs">
                      <span>
                        Curator rebalanced to [{d.rebalanceRange[0]}, {d.rebalanceRange[1]})
                      </span>
                      <TxLink hash={flow.rebalance.tx} label="rebalance" />
                    </div>
                  )}
                </Fragment>
              )
            })}
          </div>
        </Tile>
      </Bento>
    </StepFrame>
  )
}
