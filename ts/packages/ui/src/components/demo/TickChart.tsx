import { demoDeployment } from '@net-hook/sdk'
import { useEffect, useId, useRef, useState } from 'react'
import type { DemoFlow } from '@/lib/demoFlow.ts'
import { cn } from '@/lib/utils.ts'

const W = 720
const H0 = 260
const PAD = { l: 52, r: 16, t: 16, b: 28 }

type Point = { ts: number; tick: number }

/** Pool tick over chain time, with the vault's range as a hatched band that narrows at the rebalance. */
export function TickChart({ flow, className }: { flow: DemoFlow; className?: string }) {
  const [box, fit] = useFitHeight(W, 200)
  const H = fit ?? H0
  const hatch = `hatch${useId().replace(/[^\w-]/g, '')}`
  const points = tickPoints(flow)
  const d = demoDeployment
  const start = flow.deposit?.ts ?? points[0]?.ts ?? 0
  const end = Math.max(start + 60, ...points.map((p) => p.ts), flow.pokes.at(-1)?.ts ?? 0)
  const ticks = points.map((p) => p.tick)
  const lo = Math.min(d.range[0], ...ticks) - 240
  const hi = Math.max(d.range[1], ...ticks) + 240
  const x = (ts: number) => PAD.l + ((ts - start) / (end - start)) * (W - PAD.l - PAD.r)
  const y = (tick: number) => PAD.t + ((hi - tick) / (hi - lo)) * (H - PAD.t - PAD.b)
  const rebalanceTs = flow.rebalance?.ts
  const bands: { from: number; to: number; range: readonly [number, number] }[] =
    rebalanceTs !== undefined
      ? [
          { from: start, to: rebalanceTs, range: d.range },
          { from: rebalanceTs, to: end, range: d.rebalanceRange },
        ]
      : [{ from: start, to: end, range: d.range }]
  const path = points.map((p, i) => `${i ? 'L' : 'M'}${x(p.ts).toFixed(1)},${y(p.tick).toFixed(1)}`).join(' ')
  const gridTicks = [d.range[0], d.rebalanceRange[0], 0, d.rebalanceRange[1], d.range[1]]

  return (
    <div
      ref={box}
      className={cn('relative aspect-[720/260] w-full border-2 border-ir_ink bg-ir_panel', className)}
    >
      <svg
        viewBox={`0 0 ${W} ${H}`}
        preserveAspectRatio="xMidYMid meet"
        className="absolute inset-0 size-full"
        role="img"
      >
        <title>Pool tick over time with the vault range</title>
        <defs>
          <pattern
            id={hatch}
            width="8"
            height="8"
            patternUnits="userSpaceOnUse"
            patternTransform="rotate(45)"
          >
            <line x1="0" y1="0" x2="0" y2="8" className="stroke-ir_ghost-soft" strokeWidth="2" />
          </pattern>
        </defs>
        {bands.map((b) => (
          <g key={b.from}>
            <rect
              x={x(b.from)}
              y={y(b.range[1])}
              width={Math.max(0, x(b.to) - x(b.from))}
              height={y(b.range[0]) - y(b.range[1])}
              fill={`url(#${hatch})`}
              className="stroke-ir_rule"
              strokeDasharray="4 3"
            />
            <text
              x={x(b.from) + 6}
              y={y(b.range[1]) + 14}
              className="fill-ir_ink-muted font-mono text-[10px]"
            >
              vault [{b.range[0]}, {b.range[1]})
            </text>
          </g>
        ))}
        {gridTicks.map((t) => (
          <g key={t}>
            <line
              x1={PAD.l}
              x2={W - PAD.r}
              y1={y(t)}
              y2={y(t)}
              className="stroke-ir_ghost-soft"
              strokeWidth="1"
            />
            <text
              x={PAD.l - 6}
              y={y(t) + 3}
              textAnchor="end"
              className="fill-ir_ink-muted font-mono text-[10px]"
            >
              {t}
            </text>
          </g>
        ))}
        {rebalanceTs !== undefined && (
          <g>
            <line
              x1={x(rebalanceTs)}
              x2={x(rebalanceTs)}
              y1={PAD.t}
              y2={H - PAD.b}
              className="stroke-ir_accent"
              strokeWidth="1.5"
              strokeDasharray="5 4"
            />
            <text
              x={x(rebalanceTs) + 4}
              y={H - PAD.b - 6}
              className="fill-ir_accent-text font-mono text-[10px]"
            >
              rebalance
            </text>
          </g>
        )}
        <line x1={PAD.l} x2={PAD.l} y1={PAD.t} y2={H - PAD.b} className="stroke-ir_ink" strokeWidth="2" />
        <line
          x1={PAD.l}
          x2={W - PAD.r}
          y1={H - PAD.b}
          y2={H - PAD.b}
          className="stroke-ir_ink"
          strokeWidth="2"
        />
        <text x={W - PAD.r} y={H - 8} textAnchor="end" className="fill-ir_ink-muted font-mono text-[10px]">
          +{end - start}s
        </text>
        <text x={PAD.l} y={H - 8} className="fill-ir_ink-muted font-mono text-[10px]">
          deposit
        </text>
        {path && (
          <path d={path} fill="none" className="stroke-ir_ink" strokeWidth="2" strokeLinejoin="round" />
        )}
        {points.map((p) => (
          <rect
            key={`${p.ts}-${p.tick}`}
            x={x(p.ts) - 3}
            y={y(p.tick) - 3}
            width="6"
            height="6"
            className="fill-ir_panel stroke-ir_ink"
            strokeWidth="1.5"
          />
        ))}
      </svg>
    </div>
  )
}

export function useFitHeight(width: number, min: number) {
  const ref = useRef<HTMLDivElement>(null)
  const [height, setHeight] = useState<number>()
  useEffect(() => {
    const el = ref.current
    if (!el) return
    const ro = new ResizeObserver(() => {
      const { clientWidth: w, clientHeight: h } = el
      if (w > 0 && h > 0) setHeight(Math.max(min, Math.round((width * h) / w)))
    })
    ro.observe(el)
    return () => ro.disconnect()
  }, [width, min])
  return [ref, height] as const
}

function tickPoints(flow: DemoFlow): Point[] {
  const out: Point[] = []
  if (flow.deposit) out.push({ ts: flow.deposit.ts, tick: flow.deposit.tick })
  for (const r of flow.rounds) {
    out.push({ ts: r.sellTs - 0.5, tick: r.tickBefore })
    out.push({ ts: r.sellTs, tick: r.tickLow })
    out.push({ ts: r.buyTs, tick: r.tickAfter })
  }
  if (flow.sell) {
    out.push({ ts: flow.sell.ts - 0.5, tick: flow.sell.tickBefore })
    out.push({ ts: flow.sell.ts, tick: flow.sell.tickLow })
  }
  return out
}
