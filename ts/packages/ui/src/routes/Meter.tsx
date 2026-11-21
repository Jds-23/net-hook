import { fromX32, fromX128, priceAtTick, trimDecimals } from '@net-hook/sdk'
import { createFileRoute } from '@tanstack/react-router'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { deployment, useNetQuery, usePublicNet } from '@/lib/net.ts'

export const Route = createFileRoute('/Meter')({ component: Meter })

function Meter() {
  const client = usePublicNet()
  const p = { hook: deployment.hook, poolId: deployment.poolId }
  const q = useNetQuery(['meter'], async () => {
    const [meter, meanTick, close, growth, phiG] = await Promise.all([
      client.getMeter(p),
      client.getMeanTick(p),
      client.getCloseState(p),
      client.getGrowth(p),
      client.getPhiG(p),
    ])
    return { meter, meanTick, close, growth, phiG }
  })
  const d = q.data

  return (
    <Screen title="Meter" onRefresh={() => q.refetch()} refreshing={q.isFetching}>
      {q.error && <p className="text-sm text-th_negative">{q.error.message}</p>}
      <Screen.Section title="Window">
        <Details>
          <Row label="Length" value={d && `${d.meter.window} blocks`} />
          <Row label="Window id" value={d?.meter.windowId} />
          <Row label="Last block" value={d && String(d.meter.lastBlock)} />
          <Row label="Last tick" value={d?.meter.lastTick} />
        </Details>
      </Screen.Section>
      <Screen.Section title="Price">
        <Details>
          <Row label="Mean tick" value={d?.meanTick} />
          <Row
            label="Mean price"
            value={d && priceAtTick(d.meanTick)}
            raw={d && String(1.0001 ** d.meanTick)}
          />
        </Details>
      </Screen.Section>
      <Screen.Section title="Rates">
        <Details>
          <Row
            label="EWMA rate"
            value={d && trimDecimals(fromX32(d.close.rateX32), 8)}
            raw={d && `rateX32 ${d.close.rateX32}`}
          />
          <Row label="Φg" value={d && trimDecimals(fromX128(d.phiG), 8)} raw={d && `phiGX128 ${d.phiG}`} />
          <Row
            label="LVR global"
            value={d && trimDecimals(fromX128(d.growth.lvrGlobalX128), 8)}
            raw={d && `lvrGlobalX128 ${d.growth.lvrGlobalX128}`}
          />
          <Row label="Seconds global" value={d && String(d.growth.secondsGlobal)} />
        </Details>
      </Screen.Section>
    </Screen>
  )
}
