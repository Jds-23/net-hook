import type { DepositStep } from '@net-hook/sdk'
import { useMutation } from '@tanstack/react-query'
import { createFileRoute } from '@tanstack/react-router'
import { ChevronRight } from 'lucide-react'
import { useState } from 'react'
import { WriteGate } from '@/components/Connect.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { TokenAmountInput } from '@/components/TokenAmountInput.tsx'
import { TxSteps, useSteps } from '@/components/TxSteps.tsx'
import { Button } from '@/components/ui/button.tsx'
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from '@/components/ui/collapsible.tsx'
import { errorMessage, tokens } from '@/lib/format.ts'
import {
  deployment,
  parseAmount,
  useInvalidateNet,
  usePublicNet,
  useTokenBalances,
  useTokenSymbols,
  useWalletNet,
} from '@/lib/net.ts'

export const Route = createFileRoute('/Deposit')({ component: Deposit })

function Deposit() {
  const client = usePublicNet()
  const wallet = useWalletNet()
  const invalidate = useInvalidateNet()
  const [s0, s1] = useTokenSymbols()
  const balances = useTokenBalances()
  const [v0, setV0] = useState('')
  const [v1, setV1] = useState('')
  const [vMin, setVMin] = useState('0')
  const a0 = parseAmount(v0)
  const a1 = parseAmount(v1)
  const minShares = parseAmount(vMin || '0')
  const { steps, reset, update, failPending } = useSteps(STEPS)

  const run = useMutation({
    mutationFn: async () => {
      if (!wallet || a0 === undefined || a1 === undefined || minShares === undefined) return
      reset()
      const lp = { vault: deployment.vault, lp: wallet.account.address }
      const before = (await client.getLp(lp)).shares
      const onStep = ({ step, status, hash }: DepositStep) =>
        update(step, status === 'skipped' ? { status, note: 'allowance ok' } : { status, hash })
      const hash = await wallet.deposit({
        vault: deployment.vault,
        token0: deployment.token0,
        token1: deployment.token1,
        amount0Max: a0,
        amount1Max: a1,
        minShares,
        onStep,
      })
      const r = await client.waitForTransactionReceipt({ hash })
      if (r.status !== 'success') throw new Error('deposit reverted')
      update('deposit', { status: 'confirmed' })
      return (await client.getLp(lp)).shares - before
    },
    onError: failPending,
    onSettled: invalidate,
  })

  const labels = { approve0: `Approve ${s0}`, approve1: `Approve ${s1}`, deposit: 'Deposit' }
  const valid = a0 !== undefined && a1 !== undefined && minShares !== undefined && (a0 > 0n || a1 > 0n)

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
          <WriteGate>
            <Button type="submit" className="h-10 w-full" disabled={!valid || run.isPending}>
              {run.isPending ? 'Depositing…' : 'Deposit'}
            </Button>
          </WriteGate>
          <TxSteps steps={steps.map((s) => ({ ...s, label: labels[s.id as keyof typeof labels] }))} />
          {run.error && <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>}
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

const STEPS = [
  { id: 'approve0', label: 'Approve token0' },
  { id: 'approve1', label: 'Approve token1' },
  { id: 'deposit', label: 'Deposit' },
]
