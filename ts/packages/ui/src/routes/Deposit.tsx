import { depositCalls } from '@net-hook/sdk'
import { useMutation } from '@tanstack/react-query'
import { createFileRoute } from '@tanstack/react-router'
import { ChevronRight } from 'lucide-react'
import { useState } from 'react'
import { WriteGate } from '@/components/Connect.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { TokenAmountInput } from '@/components/TokenAmountInput.tsx'
import { UserOpStatus } from '@/components/UserOpStatus.tsx'
import { Button } from '@/components/ui/button.tsx'
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from '@/components/ui/collapsible.tsx'
import { useAccount } from '@/lib/account.tsx'
import { errorMessage, tokens } from '@/lib/format.ts'
import {
  deployment,
  parseAmount,
  useAllowances,
  usePublicNet,
  useTokenBalances,
  useTokenSymbols,
} from '@/lib/net.ts'
import { useUserOp } from '@/lib/userOp.ts'

export const Route = createFileRoute('/Deposit')({ component: Deposit })

function Deposit() {
  const client = usePublicNet()
  const { address } = useAccount()
  const [s0, s1] = useTokenSymbols()
  const balances = useTokenBalances()
  const allowances = useAllowances(deployment.vault)
  const op = useUserOp()
  const [v0, setV0] = useState('')
  const [v1, setV1] = useState('')
  const [vMin, setVMin] = useState('0')
  const a0 = parseAmount(v0)
  const a1 = parseAmount(v1)
  const minShares = parseAmount(vMin || '0')

  const calls =
    a0 !== undefined && a1 !== undefined && minShares !== undefined
      ? depositCalls({
          vault: deployment.vault,
          token0: deployment.token0,
          token1: deployment.token1,
          amount0Max: a0,
          amount1Max: a1,
          minShares,
          allowance0: allowances.data?.[0],
          allowance1: allowances.data?.[1],
        })
      : undefined
  const callLabels = calls?.map((c) =>
    c.to === deployment.token0 ? `approve ${s0}` : c.to === deployment.token1 ? `approve ${s1}` : 'deposit',
  )

  const [sent, setSent] = useState<string[]>([])
  const run = useMutation({
    mutationFn: async () => {
      if (!address || !calls || !callLabels) return
      setSent(callLabels)
      const lp = { vault: deployment.vault, lp: address }
      const before = (await client.getAccount(lp)).shares
      await op.send(calls)
      return (await client.getAccount(lp)).shares - before
    },
  })

  const valid = calls !== undefined && ((a0 ?? 0n) > 0n || (a1 ?? 0n) > 0n)

  return (
    <Screen title="Deposit" maxWidth={480}>
      <Screen.Section>
        <form
          className="flex flex-col gap-4"
          onSubmit={(e) => {
            e.preventDefault()
            run.mutate()
          }}
        >
          <TokenAmountInput label={`Max ${s0}`} value={v0} onChange={setV0} balance={balances.data?.[0]} />
          <TokenAmountInput label={`Max ${s1}`} value={v1} onChange={setV1} balance={balances.data?.[1]} />
          <Collapsible>
            <CollapsibleTrigger className="group flex items-center gap-1 text-sm text-th_base-secondary hover:text-th_base">
              <ChevronRight className="size-4 transition-transform group-data-[state=open]:rotate-90" />
              Advanced
            </CollapsibleTrigger>
            <CollapsibleContent className="pt-3">
              <TokenAmountInput label="Minimum shares (reverts below)" value={vMin} onChange={setVMin} />
            </CollapsibleContent>
          </Collapsible>
          {valid && callLabels && (
            <p className="text-th_base-secondary text-xs">One userOp: {callLabels.join(' · ')}</p>
          )}
          <WriteGate>
            <Button type="submit" className="h-10 w-full" disabled={!valid || run.isPending}>
              {run.isPending ? 'Depositing…' : 'Deposit'}
            </Button>
          </WriteGate>
          {run.error && op.state.phase === 'idle' && (
            <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>
          )}
          <UserOpStatus title="Deposit" calls={sent} state={op.state} />
          {run.data !== undefined && (
            <Details>
              <Row label="Shares minted" value={tokens(run.data)} raw={String(run.data)} />
            </Details>
          )}
        </form>
      </Screen.Section>
    </Screen>
  )
}
