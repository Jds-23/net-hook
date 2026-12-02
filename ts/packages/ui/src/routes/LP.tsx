import { createFileRoute } from '@tanstack/react-router'
import { useState } from 'react'
import { isAddress } from 'viem'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { Input } from '@/components/ui/input.tsx'
import { Label } from '@/components/ui/label.tsx'
import { useAccount } from '@/lib/account.tsx'
import { tokens } from '@/lib/format.ts'
import { deployment, useNetQuery, usePublicNet, useTokenSymbols } from '@/lib/net.ts'

export const Route = createFileRoute('/LP')({ component: LP })

function LP() {
  const client = usePublicNet()
  const { address: connected } = useAccount()
  const [s0, s1] = useTokenSymbols()
  const [input, setInput] = useState('')
  const lp = input ? (isAddress(input) ? input : undefined) : connected

  const q = useNetQuery(
    ['lp', lp],
    async () => {
      // biome-ignore lint/style/noNonNullAssertion: enabled only with an address
      const p = { vault: deployment.vault, lp: lp! }
      const account = await client.getLp(p)
      const [net, exit] = await Promise.all([
        client.getPendingNet(p),
        client.previewExitFee({ ...p, shares: account.shares }),
      ])
      return { account, net, exit }
    },
    !!lp,
  )
  const d = q.data
  const amt = (x: bigint | undefined, sym: string) => x !== undefined && `${tokens(x)} ${sym}`

  return (
    <Screen title="LP" onRefresh={lp ? () => q.refetch() : undefined} refreshing={q.isFetching}>
      <Screen.Section>
        <div className="flex flex-col gap-1.5">
          <Label htmlFor="lp">Address</Label>
          <Input
            id="lp"
            className="h-10 bg-th_field font-mono"
            placeholder={connected ?? '0x…'}
            value={input}
            onChange={(e) => setInput(e.target.value.trim())}
          />
          {input && !lp && <p className="text-sm text-th_negative">Not an address</p>}
        </div>
      </Screen.Section>
      {!lp ? (
        !input && <p className="text-sm text-th_base-secondary">Paste an LP address.</p>
      ) : (
        <>
          {q.error && <p className="text-sm text-th_negative">{q.error.message}</p>}
          <Screen.Section title="Position">
            <Details>
              <Row label="Shares" value={d && tokens(d.account.shares)} raw={d && String(d.account.shares)} />
              <Row
                label="Entered"
                value={d && (d.account.entryTs ? new Date(d.account.entryTs * 1000).toLocaleString() : '—')}
              />
              <Row
                label={`Deposited ${s0}`}
                value={d && amt(d.account.x0Dep, s0)}
                raw={d && String(d.account.x0Dep)}
              />
              <Row
                label={`Deposited ${s1}`}
                value={d && amt(d.account.y0Dep, s1)}
                raw={d && String(d.account.y0Dep)}
              />
            </Details>
          </Screen.Section>
          <Screen.Section title="Pending net">
            <Details>
              <Row
                label="Curator side"
                value={d && amt(d.net.netVault, s1)}
                raw={d && String(d.net.netVault)}
              />
              <Row
                label="Benchmark"
                value={d && amt(d.net.netBenchmark, s1)}
                raw={d && String(d.net.netBenchmark)}
              />
            </Details>
          </Screen.Section>
          <Screen.Section title="Exit (all shares)">
            <Details>
              <Row label="Exit fee" value={d && amt(d.exit.fee, s1)} raw={d && String(d.exit.fee)} />
              <Row label="Excess" value={d && amt(d.exit.excess, s1)} raw={d && String(d.exit.excess)} />
              <Row label="HODL PnL" value={d && amt(d.exit.h, s1)} raw={d && String(d.exit.h)} />
            </Details>
          </Screen.Section>
        </>
      )}
    </Screen>
  )
}
