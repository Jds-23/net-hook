import { demoDeployment } from '@net-hook/sdk'
import { zeroAddress } from 'viem'
import { Address } from '@/components/Address.tsx'
import { Row } from '@/components/Details.tsx'
import { useAccount, useCurator } from '@/lib/account.tsx'
import { readHookParams, setFlow, useDemoFlow } from '@/lib/demoFlow.ts'
import { tokens } from '@/lib/format.ts'
import { useNetQuery, usePublicNet } from '@/lib/net.ts'
import { Bento, Cta, StepFrame, Tile } from './common.tsx'

const d = demoDeployment

export function IntroStep() {
  const flow = useDemoFlow()
  const pub = usePublicNet()
  const lp = useAccount()
  const curator = useCurator()
  const hook = useNetQuery(['demoHook'], () => readHookParams(pub))
  const factoryMissing = d.demoPoolFactory === zeroAddress
  const ready = !!lp.client && !!curator.client && !!hook.data && !factoryMissing

  return (
    <StepFrame
      index={2}
      title={`Hello ${flow.name}`}
      lead="Two burner accounts run this demo. You are the LP. The curator deploys your pool and vault, plays the trader, and rebalances once. Every transaction is a sponsored userOp: no wallet, no gas."
    >
      <Bento className="md:h-auto md:auto-rows-auto">
        <Tile title="Accounts" className="md:col-span-4">
          <div className="flex flex-col divide-y divide-th_separator">
            <Row label="You (LP)" value={accountValue(lp)} />
            <Row label="Curator and trader" value={accountValue(curator)} />
          </div>
        </Tile>
        <Tile title="Hook and pool" className="md:col-span-8">
          <div className="grid grid-cols-1 gap-x-6 md:grid-cols-2 [&>*]:border-th_separator [&>*]:border-b">
            <Row label="Hook" value={<Address value={d.hook} />} />
            <Row label="Price window W" value={hook.data && `${hook.data.window}s`} />
            <Row label="Minimum hold" value={hook.data && `${hook.data.minHold}s`} />
            <Row label="Pool fee" value={`${d.fee / 10_000}%`} />
            <Row label="Vault range" value={`[${d.range[0]}, ${d.range[1]})`} />
            <Row label="Curator cut" value={`${d.perfBps / 100}% of the excess`} />
            <Row label="Your deposit" value={`${tokens(d.lpAmount)} + ${tokens(d.lpAmount)}`} />
            <Row label="Market" value={`${d.rounds} rounds of ${tokens(d.roundAmount)} each way`} />
          </div>
        </Tile>
        <Tile variant="alt" className="md:col-span-12 md:flex-row md:items-center md:justify-between">
          <div className="flex min-w-0 flex-col gap-1">
            {hook.error && (
              <p title={String(hook.error)} className="line-clamp-3 break-all text-sm text-th_negative">
                {String(hook.error)}
              </p>
            )}
            {factoryMissing && (
              <p className="text-sm text-th_negative">
                The demo pool factory is not deployed on this chain yet.
              </p>
            )}
            {!hook.error && !factoryMissing && (
              <p className="text-sm text-th_base-secondary">
                Next, the curator deploys {flow.name} and x{flow.name} and opens your pool.
              </p>
            )}
          </div>
          <Cta
            className="flex-none"
            onClick={() => hook.data && setFlow({ hook: hook.data, step: 'prepare' })}
            disabled={!ready}
          >
            Create your pool
          </Cta>
        </Tile>
      </Bento>
    </StepFrame>
  )
}

function accountValue(a: ReturnType<typeof useAccount>) {
  if (a.address) return <Address value={a.address} />
  if (a.status === 'error') return <span className="text-th_negative">{a.error ?? 'unavailable'}</span>
  return undefined
}
