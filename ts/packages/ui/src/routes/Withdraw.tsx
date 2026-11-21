import { useMutation } from '@tanstack/react-query'
import { createFileRoute } from '@tanstack/react-router'
import { useState } from 'react'
import { WriteGate } from '@/components/Connect.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { TokenAmountInput } from '@/components/TokenAmountInput.tsx'
import { TxSteps, useSteps } from '@/components/TxSteps.tsx'
import { Button } from '@/components/ui/button.tsx'
import { useAccount } from '@/lib/account.tsx'
import { errorMessage, tokens } from '@/lib/format.ts'
import {
  deployment,
  parseAmount,
  useDebounced,
  useInvalidateNet,
  useNetQuery,
  usePublicNet,
  useTokenSymbols,
  useWalletNet,
} from '@/lib/net.ts'

export const Route = createFileRoute('/Withdraw')({ component: Withdraw })

function Withdraw() {
  const client = usePublicNet()
  const wallet = useWalletNet()
  const invalidate = useInvalidateNet()
  const { address } = useAccount()
  const [, s1] = useTokenSymbols()
  const [value, setValue] = useState('')
  const shares = parseAmount(value)
  const debounced = useDebounced(shares)
  const { steps, reset, update, failPending } = useSteps(STEPS)

  const lp = address && { vault: deployment.vault, lp: address }
  // biome-ignore lint/style/noNonNullAssertion: enabled only when connected
  const balance = useNetQuery(['lp', address], () => client.getLp(lp!), !!lp)
  const owned = balance.data?.shares
  const tooMuch = shares !== undefined && owned !== undefined && shares > owned

  const preview = useNetQuery(
    ['exitFee', address, debounced?.toString()],
    // biome-ignore lint/style/noNonNullAssertion: enabled only with lp and shares
    () => client.previewExitFee({ ...lp!, shares: debounced! }),
    !!lp && !!debounced && !tooMuch,
  )

  const run = useMutation({
    mutationFn: async () => {
      if (!wallet || !shares) return
      reset()
      const p = { vault: deployment.vault, lp: wallet.account.address }
      const { fee } = await client.previewExitFee({ ...p, shares })
      update('withdraw', { status: 'pending' })
      const hash = await wallet.withdraw({ vault: deployment.vault, shares })
      update('withdraw', { hash })
      const r = await client.waitForTransactionReceipt({ hash })
      if (r.status !== 'success') throw new Error('withdraw reverted')
      update('withdraw', { status: 'confirmed' })
      return { shares, fee }
    },
    onError: failPending,
    onSettled: invalidate,
  })

  const p = preview.data
  const showPreview = !!lp && !!debounced && !tooMuch

  return (
    <Screen title="Withdraw" maxWidth={480}>
      <Screen.Section>
        <form
          className="flex flex-col gap-4"
          onSubmit={(e) => {
            e.preventDefault()
            run.mutate()
          }}
        >
          <TokenAmountInput
            label="Shares"
            value={value}
            onChange={setValue}
            balance={owned}
            balanceLabel="Owned"
          />
          {tooMuch && <p className="text-sm text-th_negative">More than you own</p>}
          {showPreview && (
            <Details>
              <Row label="Exit fee" value={p && `${tokens(p.fee)} ${s1}`} raw={p && String(p.fee)} />
              <Row label="Excess" value={p && `${tokens(p.excess)} ${s1}`} raw={p && String(p.excess)} />
              <Row label="HODL PnL" value={p && `${tokens(p.h)} ${s1}`} raw={p && String(p.h)} />
            </Details>
          )}
          <WriteGate>
            <Button type="submit" className="h-10 w-full" disabled={!shares || tooMuch || run.isPending}>
              {run.isPending ? 'Withdrawing…' : 'Withdraw'}
            </Button>
          </WriteGate>
          <TxSteps steps={steps} />
          {run.error && <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>}
          {run.data && (
            <Details>
              <Row label="Shares redeemed" value={tokens(run.data.shares)} raw={String(run.data.shares)} />
              <Row
                label="Exit fee charged"
                value={`${tokens(run.data.fee)} ${s1}`}
                raw={String(run.data.fee)}
              />
            </Details>
          )}
        </form>
      </Screen.Section>
    </Screen>
  )
}

const STEPS = [{ id: 'withdraw', label: 'Withdraw' }]
