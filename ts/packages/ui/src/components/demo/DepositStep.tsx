import { demoDeployment } from '@net-hook/sdk'
import { setFlow, useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { shortAddr, tokens } from '@/lib/format.ts'
import { Bento, Cta, LiveStatus, StepFrame, Task, Tile, TxLink, useAutoRun } from './common.tsx'

const d = demoDeployment

export function DepositStep() {
  const flow = useDemoFlow()
  const live = useDemoLive()
  useAutoRun('deposit', !!flow.deposit)
  const busy = live.running === 'deposit'
  const amount = tokens(d.lpAmount)
  const sym0 = flow.pair?.sym0 ?? 'token0'
  const sym1 = flow.pair?.sym1 ?? 'token1'

  return (
    <StepFrame
      index={4}
      title="Adding your liquidity"
      lead={`You approve the vault and deposit up to ${amount} ${sym0} and ${amount} ${sym1}, in one userOp.`}
    >
      <Bento className="md:h-auto md:auto-rows-auto">
        <Tile title="Your deposit" className="md:col-span-7">
          <Task
            state={flow.deposit ? 'done' : busy ? 'busy' : 'todo'}
            title={`Deposit ${amount} ${sym0} + ${amount} ${sym1}`}
          >
            {flow.deposit && (
              <>
                <span>
                  entered at {new Date(flow.deposit.ts * 1000).toLocaleTimeString()} · tick{' '}
                  {flow.deposit.tick}
                </span>
                {flow.hook && <span>minimum hold {flow.hook.minHold}s from entry</span>}
                <TxLink hash={flow.deposit.tx} label={`tx ${shortAddr(flow.deposit.tx)}`} />
              </>
            )}
          </Task>
        </Tile>
        <Tile variant="alt" title="Status" className="md:col-span-5">
          <LiveStatus step="deposit" compact />
          {!flow.deposit && live.errorStep !== 'deposit' && !busy && (
            <p className="text-sm text-th_base-secondary">Waiting for the accounts.</p>
          )}
          {flow.deposit && (
            <>
              <p className="text-sm text-th_base-secondary">Deposited. Next, the trader moves the price.</p>
              <Cta onClick={() => setFlow({ step: 'sim' })}>Start the market simulation</Cta>
            </>
          )}
        </Tile>
      </Bento>
    </StepFrame>
  )
}
