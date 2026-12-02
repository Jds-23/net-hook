import { Row } from '@/components/Details.tsx'
import { fixed, runStep, signed, useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { Cta, LiveStatus, Panel, StepFrame, useRunContext } from './common.tsx'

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
      {p ? (
        <Panel>
          <Row label="Fees earned by the vault" value={`+${fixed(p.vaultFees)}`} />
          <Row label="LVR (lost to arbitrage)" value={`-${fixed(p.vaultLvr)}`} />
          <Row label="Rebalance cost" value={`-${fixed(p.rebalanceCost)}`} />
          <Row label="Vault net" value={signed(p.netVault)} />
          <Row label="Full-range benchmark net" value={signed(p.netBenchmark)} />
          <Row label="Excess over the benchmark" value={signed(p.excess)} />
          <Row label="Curator fee" value={fixed(p.fee)} />
        </Panel>
      ) : (
        last && (
          <Panel>
            <Row label="Vault fees so far" value={fixed(last.vaultFees)} />
            <Row label="LVR so far" value={fixed(last.vaultLvr)} />
          </Panel>
        )
      )}
      <LiveStatus step="payout" />
      {!(live.errorStep === 'payout') && (
        <Cta onClick={() => ctx && runStep('payout', ctx)} disabled={!ctx || busy}>
          {busy ? 'Withdrawing…' : 'Withdraw and see your fees'}
        </Cta>
      )}
    </StepFrame>
  )
}
