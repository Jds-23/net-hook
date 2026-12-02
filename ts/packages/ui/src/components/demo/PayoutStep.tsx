import { Row } from '@/components/Details.tsx'
import { fixed, runStep, signed, useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { Bento, Cta, LiveStatus, StepFrame, Tile, useRunContext } from './common.tsx'

const COL = 'flex flex-col divide-y divide-th_separator'

export function PayoutStep() {
  const flow = useDemoFlow()
  const live = useDemoLive()
  const ctx = useRunContext()
  const busy = live.running !== undefined
  const last = flow.rounds.at(-1)
  const p = flow.preview

  return (
    <StepFrame
      index={6}
      title="Payout"
      lead="The price window has closed. Withdraw every share: the vault pays you out and the curator takes its cut of the excess over the full-range benchmark."
    >
      <Bento className="md:h-auto md:auto-rows-auto">
        {p ? (
          <Tile title="Preview" className="md:col-span-8">
            <div className="grid grid-cols-1 gap-x-6 md:grid-cols-2">
              <div className={COL}>
                <Row label="Fees earned by the vault" value={`+${fixed(p.vaultFees)}`} />
                <Row label="LVR (lost to arbitrage)" value={`-${fixed(p.vaultLvr)}`} />
                <Row label="Rebalance cost" value={`-${fixed(p.rebalanceCost)}`} />
                <Row label="Vault net" value={signed(p.netVault)} />
              </div>
              <div className={COL}>
                <Row label="Full-range benchmark net" value={signed(p.netBenchmark)} />
                <Row label="Excess over the benchmark" value={signed(p.excess)} />
                <Row label="Curator fee" value={fixed(p.fee)} />
              </div>
            </div>
          </Tile>
        ) : (
          last && (
            <Tile title="So far" className="md:col-span-8">
              <div className="grid grid-cols-1 gap-x-6 md:grid-cols-2">
                <Row label="Vault fees so far" value={fixed(last.vaultFees)} />
                <Row label="LVR so far" value={fixed(last.vaultLvr)} />
              </div>
            </Tile>
          )
        )}
        <Tile variant="alt" title="Withdraw" className={p || last ? 'md:col-span-4' : 'md:col-span-12'}>
          <LiveStatus step="payout" compact />
          {!(live.errorStep === 'payout') && (
            <Cta
              className="w-full self-stretch px-4"
              onClick={() => ctx && runStep('payout', ctx)}
              disabled={!ctx || busy}
            >
              {busy ? 'Withdrawing…' : 'Withdraw and see your fees'}
            </Cta>
          )}
        </Tile>
      </Bento>
    </StepFrame>
  )
}
