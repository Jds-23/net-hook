import { Address } from '@/components/Address.tsx'
import { setFlow, useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { demoDeployment } from '@/lib/demoSdk.ts'
import { shortAddr } from '@/lib/format.ts'
import { Cta, LiveStatus, StepFrame, Task, TxLink, useAutoRun } from './common.tsx'

const d = demoDeployment

export function PrepareStep() {
  const flow = useDemoFlow()
  const live = useDemoLive()
  const done = !!flow.pair && !!flow.vault
  useAutoRun('prepare', done)
  const busy = live.running === 'prepare'

  return (
    <StepFrame
      index={3}
      title="Preparing your pool"
      lead={`The curator deploys ${flow.name} and x${flow.name}, opens a 0.30% pool on the Net hook with background liquidity, then deploys a vault it runs over [${d.range[0]}, ${d.range[1]}).`}
    >
      <div className="border-2 border-th_base-border bg-th_base-bg px-4 text-sm">
        <Task state={flow.pair ? 'done' : busy ? 'busy' : 'todo'} title="Token pair and pool">
          {flow.pair && (
            <>
              <span className="flex flex-wrap items-center gap-2">
                {flow.pair.sym0} <Address value={flow.pair.token0} />
              </span>
              <span className="flex flex-wrap items-center gap-2">
                {flow.pair.sym1} <Address value={flow.pair.token1} />
              </span>
              <span className="flex flex-wrap items-center gap-2">
                pool <Address value={flow.pair.poolId} kind="none" />
              </span>
              <TxLink hash={flow.pair.tx} label={`tx ${shortAddr(flow.pair.tx)}`} />
            </>
          )}
        </Task>
        <Task
          state={flow.vault ? 'done' : busy && flow.pair ? 'busy' : 'todo'}
          title="Vault run by the curator"
        >
          {flow.vault && (
            <>
              <span className="flex flex-wrap items-center gap-2">
                vault <Address value={flow.vault.vault} />
              </span>
              <span>
                range [{d.range[0]}, {d.range[1]}) · curator cut {d.perfBps / 100}% of excess
              </span>
              <TxLink hash={flow.vault.tx} label={`tx ${shortAddr(flow.vault.tx)}`} />
            </>
          )}
        </Task>
      </div>
      <LiveStatus step="prepare" />
      {done && <Cta onClick={() => setFlow({ step: 'deposit' })}>Add your liquidity</Cta>}
    </StepFrame>
  )
}
