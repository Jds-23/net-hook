import { withdrawCall } from '@net-hook/sdk'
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
import {
  deployment,
  parseAmount,
  useDebounced,
  useNetQuery,
  usePublicNet,
  useTokenSymbols,
} from '@/lib/net.ts'
import { useUserOp } from '@/lib/userOp.ts'

export const Route = createFileRoute('/Withdraw')({ component: Withdraw })

function Withdraw() {
  const client = usePublicNet()
  const { address } = useAccount()
  const [, s1] = useTokenSymbols()
  const [value, setValue] = useState('')
  const shares = parseAmount(value)
  const debounced = useDebounced(shares)
  const op = useUserOp()

  const lp = address && { vault: deployment.vault, lp: address }
  // biome-ignore lint/style/noNonNullAssertion: enabled only when connected
  const balance = useNetQuery(['lp', address], () => client.getAccount(lp!), !!lp)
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
      if (!address || !shares) return
      const { fee } = await client.previewExitFee({ vault: deployment.vault, lp: address, shares })
      await op.send([withdrawCall({ vault: deployment.vault, shares, to: address })])
      return { shares, fee }
    },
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
              <Row
                label="Excess E′ (over benchmark and carry)"
                value={p && `${tokens(p.excessOverHurdle)} ${s1}`}
                raw={p && String(p.excessOverHurdle)}
              />
              <Row
                label="HODL PnL"
                value={p && `${tokens(p.pnlVsHodl)} ${s1}`}
                raw={p && String(p.pnlVsHodl)}
              />
            </Details>
          )}
          <WriteGate>
            <Button type="submit" className="h-10 w-full" disabled={!shares || tooMuch || run.isPending}>
              {run.isPending ? 'Withdrawing…' : 'Withdraw'}
            </Button>
          </WriteGate>
          {run.error && op.state.phase === 'idle' && (
            <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>
          )}
          <UserOpStatus title="Withdraw" calls={['withdraw']} state={op.state} />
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
