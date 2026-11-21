import { useMutation } from '@tanstack/react-query'
import { createFileRoute } from '@tanstack/react-router'
import { useState } from 'react'
import { WriteGate } from '@/components/Connect.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { TokenAmountInput } from '@/components/TokenAmountInput.tsx'
import { TxSteps, useSteps } from '@/components/TxSteps.tsx'
import { Button } from '@/components/ui/button.tsx'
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

export const Route = createFileRoute('/Faucet')({ component: Faucet })

function Faucet() {
  const client = usePublicNet()
  const wallet = useWalletNet()
  const invalidate = useInvalidateNet()
  const [s0, s1] = useTokenSymbols()
  const balances = useTokenBalances()
  const [value, setValue] = useState('1000')
  const amount = parseAmount(value)
  const { steps, reset, update, failPending } = useSteps(STEPS)

  const run = useMutation({
    mutationFn: async () => {
      if (!wallet || !amount) return
      reset()
      for (const [id, token] of [
        ['mint0', deployment.token0],
        ['mint1', deployment.token1],
      ] as const) {
        update(id, { status: 'pending' })
        const hash = await wallet.mint({ token, amount })
        update(id, { hash })
        await client.waitForTransactionReceipt({ hash })
        update(id, { status: 'confirmed' })
      }
    },
    onError: failPending,
    onSettled: invalidate,
  })

  const labels = { mint0: `Mint ${s0}`, mint1: `Mint ${s1}` }

  return (
    <Screen title="Faucet" maxWidth={480}>
      <Screen.Section title="Wallet">
        <Details>
          <Row label={s0} value={balances.data ? tokens(balances.data[0] ?? 0n) : wallet ? undefined : '—'} />
          <Row label={s1} value={balances.data ? tokens(balances.data[1] ?? 0n) : wallet ? undefined : '—'} />
        </Details>
      </Screen.Section>
      <Screen.Section title="Mint">
        <form
          className="flex flex-col gap-4"
          onSubmit={(e) => {
            e.preventDefault()
            run.mutate()
          }}
        >
          <TokenAmountInput label={`Amount of ${s0} and ${s1}`} value={value} onChange={setValue} />
          <WriteGate>
            <Button type="submit" className="h-10 w-full" disabled={!amount || run.isPending}>
              {run.isPending ? 'Minting…' : 'Mint both tokens'}
            </Button>
          </WriteGate>
          <TxSteps steps={steps.map((s) => ({ ...s, label: labels[s.id as keyof typeof labels] }))} />
          {run.error && <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>}
        </form>
      </Screen.Section>
    </Screen>
  )
}

const STEPS = [
  { id: 'mint0', label: 'Mint token0' },
  { id: 'mint1', label: 'Mint token1' },
]
