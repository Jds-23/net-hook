import { setFlow, useDemoFlow, useDemoLive } from '@/lib/demoFlow.ts'
import { demoDeployment } from '@/lib/demoSdk.ts'
import { shortAddr, tokens } from '@/lib/format.ts'
import { Cta, LiveStatus, StepFrame, Task, TxLink, useAutoRun } from './common.tsx'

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
      <div className="border-2 border-th_base-border bg-th_base-bg px-4 text-sm">
        <Task
          state={flow.deposit ? 'done' : busy ? 'busy' : 'todo'}
          title={`Deposit ${amount} ${sym0} + ${amount} ${sym1}`}
        >
          {flow.deposit && (
            <>
              <span>
                entered at {new Date(flow.deposit.ts * 1000).toLocaleTimeString()} · tick {flow.deposit.tick}
              </span>
              {flow.hook && <span>minimum hold {flow.hook.minHold}s from entry</span>}
              <TxLink hash={flow.deposit.tx} label={`tx ${shortAddr(flow.deposit.tx)}`} />
            </>
          )}
        </Task>
      </div>
      <LiveStatus step="deposit" />
      {flow.deposit && <Cta onClick={() => setFlow({ step: 'sim' })}>Start the market simulation</Cta>}
    </StepFrame>
  )
}
