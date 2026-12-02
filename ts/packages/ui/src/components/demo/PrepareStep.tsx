import { demoDeployment } from '@net-hook/sdk'
import { Address } from '@/components/Address.tsx'
import { setFlow, useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { shortAddr } from '@/lib/format.ts'
import { Bento, Cta, LiveStatus, StepFrame, Task, Tile, TxLink, useAutoRun } from './common.tsx'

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
      <Bento className="md:h-auto md:auto-rows-auto">
        <Tile title="Step 1" className="md:col-span-6">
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
        </Tile>
        <Tile title="Step 2" className="md:col-span-6">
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
        </Tile>
        <Tile variant="alt" className="md:col-span-12 md:flex-row md:items-center md:justify-between">
          <LiveStatus step="prepare" compact className="min-w-0 md:max-w-[60%]" />
          {!done && !live.errorStep && (
            <p className="text-sm text-th_base-secondary">
              {busy ? 'The curator is sending sponsored userOps.' : 'Waiting for the accounts.'}
            </p>
          )}
          {done && <p className="text-sm text-th_base-secondary">Pool and vault are ready.</p>}
          {done && (
            <Cta className="flex-none md:ml-auto" onClick={() => setFlow({ step: 'deposit' })}>
              Add your liquidity
            </Cta>
          )}
        </Tile>
      </Bento>
    </StepFrame>
  )
}
