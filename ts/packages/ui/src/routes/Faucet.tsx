import { mintCall } from '@net-hook/sdk'
import { useMutation } from '@tanstack/react-query'
import { createFileRoute } from '@tanstack/react-router'
import { useState } from 'react'
import { WriteGate } from '@/components/Connect.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { TokenAmountInput } from '@/components/TokenAmountInput.tsx'
import { UserOpStatus } from '@/components/UserOpStatus.tsx'
import { Button } from '@/components/ui/button.tsx'
import { useAccount } from '@/lib/account.tsx'
import { errorMessage, tokens } from '@/lib/format.ts'
import { deployment, parseAmount, useTokenBalances, useTokenSymbols } from '@/lib/net.ts'
import { useUserOp } from '@/lib/userOp.ts'

export const Route = createFileRoute('/Faucet')({ component: Faucet })

function Faucet() {
  const { address } = useAccount()
  const [s0, s1] = useTokenSymbols()
  const balances = useTokenBalances()
  const op = useUserOp()
  const [value, setValue] = useState('1000')
  const amount = parseAmount(value)

  const run = useMutation({
    mutationFn: async () => {
      if (!address || !amount) return
      await op.send([
        mintCall({ token: deployment.token0, amount, to: address }),
        mintCall({ token: deployment.token1, amount, to: address }),
      ])
    },
  })

  const bal = (i: 0 | 1) => (balances.data ? tokens(balances.data[i] ?? 0n) : undefined)

  return (
    <Screen title="Faucet" maxWidth={480}>
      <Screen.Section title="Account">
        <Details>
          <Row label={s0} value={bal(0)} />
          <Row label={s1} value={bal(1)} />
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
          {run.error && op.state.phase === 'idle' && (
            <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>
          )}
          <UserOpStatus title="Mint" calls={[`mint ${s0}`, `mint ${s1}`]} state={op.state} />
        </form>
      </Screen.Section>
    </Screen>
  )
}
