import { priceAtTick } from '@net-hook/sdk'
import { createFileRoute } from '@tanstack/react-router'
import { Address } from '@/components/Address.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { tokens } from '@/lib/format.ts'
import { deployment, useNetQuery, usePublicNet, useTokenSymbols } from '@/lib/net.ts'

export const Route = createFileRoute('/Vault')({ component: Vault })

function Vault() {
  const client = usePublicNet()
  const [s0, s1] = useTokenSymbols()
  const q = useNetQuery(['vault'], () => client.getVault({ vault: deployment.vault }))
  const v = q.data
  const amt = (x: bigint | undefined, sym: string) => x !== undefined && `${tokens(x)} ${sym}`

  return (
    <Screen title="Vault" onRefresh={() => q.refetch()} refreshing={q.isFetching}>
      {q.error && <p className="text-sm text-th_negative">{q.error.message}</p>}
      <Screen.Section title="Range">
        <Details>
          <Row label="Ticks" value={v && `[${v.tickLower}, ${v.tickUpper})`} />
          <Row
            label={`Price (${s1}/${s0})`}
            value={v && `${priceAtTick(v.tickLower)} – ${priceAtTick(v.tickUpper)}`}
          />
        </Details>
      </Screen.Section>
      <Screen.Section title="Holdings">
        <Details>
          <Row label="Liquidity" value={v && String(v.liquidity)} />
          <Row label={`Idle ${s0}`} value={v && amt(v.idleToken0, s0)} raw={v && String(v.idleToken0)} />
          <Row label={`Idle ${s1}`} value={v && amt(v.idleToken1, s1)} raw={v && String(v.idleToken1)} />
        </Details>
      </Screen.Section>
      <Screen.Section title="Supply">
        <Details>
          <Row label="Total shares" value={v && tokens(v.totalSupply)} raw={v && String(v.totalSupply)} />
          <Row
            label="Total value"
            value={v && amt(v.totalValueAtHat, s1)}
            raw={v && String(v.totalValueAtHat)}
          />
        </Details>
      </Screen.Section>
      <Screen.Section title="Config">
        <Details>
          <Row label="Vault" value={<Address value={deployment.vault} />} />
          <Row label="Curator" value={v && <Address value={v.curator} />} />
          <Row label="Performance fee" value={v && `${v.perfBps / 100}%`} raw={v && `${v.perfBps} bps`} />
          <Row label="Hook" value={v && <Address value={v.hook} />} />
          <Row label="Pool id" value={v && <Address value={v.poolId} kind="none" />} />
        </Details>
      </Screen.Section>
    </Screen>
  )
}
