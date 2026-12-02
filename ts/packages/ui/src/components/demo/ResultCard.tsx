import { demoDeployment } from '@net-hook/sdk'
import { RotateCcw } from 'lucide-react'
import { type ReactNode, useId } from 'react'
import { Button } from '@/components/ui/button.tsx'
import { type DemoFlow, fixed, type Preview, resetFlow, signed, useDemoFlow } from '@/lib/demoFlow.ts'
import { cn } from '@/lib/utils.ts'
import { Bento, StepFrame, Tile, TxLink } from './common.tsx'
import { useFitHeight } from './TickChart.tsx'

export function ResultCard() {
  const flow = useDemoFlow()
  const p = flow.preview
  const w = flow.withdraw
  if (!p || !w)
    return <p className="text-sm text-th_negative">No payout recorded. Start over to run the demo again.</p>
  const s0 = flow.pair?.sym0 ?? 'token0'
  const s1 = flow.pair?.sym1 ?? 'token1'

  return (
    <StepFrame index={7} title="Result">
      <Bento className="md:auto-rows-auto md:grid-rows-[minmax(0,1fr)_auto]">
        <div className="flex min-h-0 flex-col overflow-hidden border-[3px] border-ir_ink bg-ir_panel p-2 outline outline-1 outline-ir_ink outline-offset-[-7px] md:col-span-6 md:row-span-2">
          <div className="flex-none border-ir_ink border-b-2 px-4 py-3 font-display font-bold text-xl uppercase tracking-[0.04em]">
            {flow.name}, here is how your liquidity did
          </div>
          <div className="flex min-h-0 flex-1 flex-col px-4 py-2 text-sm md:justify-evenly md:text-base">
            <Line label="You deposited" value={`${fixed(p.x0Dep)} ${s0} + ${fixed(p.y0Dep)} ${s1}`} />
            <Line label="You withdrew" value={`${fixed(w.out0)} ${s0} + ${fixed(w.out1)} ${s1}`} />
            <Gap />
            <Line label="Fees earned by the vault" value={`+${fixed(p.vaultFees)}`} />
            <Line label="LVR (lost to arbitrage)" value={`-${fixed(p.vaultLvr)}`} tone="accent" />
            <Line label="Rebalance cost" value={`-${fixed(p.rebalanceCost)}`} tone="accent" />
            <Line label="Vault net" value={fixed(p.netVault)} />
            <Line label="Full-range benchmark net" value={fixed(p.netBenchmark)} tone="muted" />
            <Line label="Excess over the benchmark" value={fixed(p.excess)} tone="bold" />
            <Gap />
            <Line
              label={`Curator cut (${demoDeployment.perfBps / 100}% of excess)`}
              value={`${fixed(w.fee0)} ${s0} + ${fixed(w.fee1)} ${s1}`}
              tone="accent"
            />
            <Line label="Your profit after the cut" value={signed(p.h - p.fee)} tone="bold" />
          </div>
        </div>
        <Tile
          title="Fees vs LVR"
          className="md:col-span-6"
          footer={
            <p className="text-th_base-secondary text-xs">
              values in {s0} (token0) units at the pool's mean price
            </p>
          }
        >
          <FeesVsLvr p={p} />
        </Tile>
        <Tile title="Your transactions" variant="alt" className="md:col-span-6">
          <Txs flow={flow} />
          <Button variant="secondary" size="lg" className="self-start" onClick={resetFlow}>
            <RotateCcw /> Start over
          </Button>
        </Tile>
      </Bento>
    </StepFrame>
  )
}

function Line({
  label,
  value,
  tone,
}: {
  label: string
  value: ReactNode
  tone?: 'accent' | 'muted' | 'bold'
}) {
  return (
    <div className="flex items-baseline justify-between gap-4 py-1">
      <span className="text-th_base-secondary">{label}</span>
      <span
        className={cn(
          'text-right font-mono tabular-nums',
          tone === 'accent' && 'text-th_accent',
          tone === 'muted' && 'text-th_base-secondary',
          tone === 'bold' && 'font-bold',
        )}
      >
        {value}
      </span>
    </div>
  )
}

const Gap = () => <div className="my-1 border-th_separator border-t border-dashed" />

function Txs({ flow }: { flow: DemoFlow }) {
  return (
    <div className="flex flex-col gap-1 text-sm">
      {flow.deposit && (
        <span className="flex min-w-0 gap-4 break-all">
          <span className="w-20 flex-none text-th_base-secondary">deposit</span>
          <TxLink hash={flow.deposit.tx} label={`${TX_LABEL}${flow.deposit.tx.slice(0, 10)}…`} />
        </span>
      )}
      {flow.withdraw && (
        <span className="flex min-w-0 gap-4 break-all">
          <span className="w-20 flex-none text-th_base-secondary">withdraw</span>
          <TxLink hash={flow.withdraw.tx} label={`${TX_LABEL}${flow.withdraw.tx.slice(0, 10)}…`} />
        </span>
      )}
    </div>
  )
}

const TX_LABEL = 'sepolia.uniscan.xyz/tx/'

const CW = 520

/** Fees against LVR, for the vault and for the full-range benchmark. */
function FeesVsLvr({ p }: { p: Preview }) {
  const [box, fit] = useFitHeight(CW, 180)
  const CH = fit ?? 220
  const BASE = CH - 36
  const hatch = `lvr${useId().replace(/[^\w-]/g, '')}`
  const groups = [
    { label: 'Vault', fees: p.vaultFees, lvr: p.vaultLvr },
    { label: 'Full-range benchmark', fees: p.benchmarkFees, lvr: p.benchmarkLvr },
  ]
  const max = Math.max(1, ...groups.flatMap((g) => [Number(g.fees), Number(g.lvr)]))
  const h = (v: bigint) => (Number(v) / max) * (BASE - 24)
  const bw = 64

  return (
    <div
      ref={box}
      className="relative aspect-[520/220] w-full border-2 border-ir_ink bg-ir_panel md:aspect-auto md:min-h-0 md:flex-1"
    >
      <svg
        viewBox={`0 0 ${CW} ${CH}`}
        preserveAspectRatio="xMidYMid meet"
        className="absolute inset-0 size-full"
        role="img"
      >
        <title>Fees earned against LVR, vault and full-range benchmark</title>
        <defs>
          <pattern
            id={hatch}
            width="6"
            height="6"
            patternUnits="userSpaceOnUse"
            patternTransform="rotate(45)"
          >
            <rect width="6" height="6" className="fill-ir_accent-tint" />
            <line x1="0" y1="0" x2="0" y2="6" className="stroke-ir_accent" strokeWidth="2" />
          </pattern>
        </defs>
        <line x1="24" x2={CW - 24} y1={BASE} y2={BASE} className="stroke-ir_ink" strokeWidth="2" />
        {groups.map((g, k) => {
          const cx = 140 + k * 240
          const bars = [
            { kind: 'fees', v: g.fees, x: cx - bw - 4 },
            { kind: 'LVR', v: g.lvr, x: cx + 4 },
          ]
          return (
            <g key={g.label}>
              {bars.map((b) => (
                <g key={b.kind}>
                  <rect
                    x={b.x}
                    y={BASE - h(b.v)}
                    width={bw}
                    height={h(b.v)}
                    fill={b.kind === 'LVR' ? `url(#${hatch})` : undefined}
                    className={b.kind === 'LVR' ? 'stroke-ir_accent' : 'fill-ir_ink stroke-ir_ink'}
                    strokeWidth="2"
                  />
                  <text
                    x={b.x + bw / 2}
                    y={BASE - h(b.v) - 6}
                    textAnchor="middle"
                    className="fill-ir_ink font-mono text-[11px]"
                  >
                    {fixed(b.v)}
                  </text>
                  <text
                    x={b.x + bw / 2}
                    y={BASE + 14}
                    textAnchor="middle"
                    className="fill-ir_ink-muted font-mono text-[10px]"
                  >
                    {b.kind}
                  </text>
                </g>
              ))}
              <text
                x={cx}
                y={BASE + 30}
                textAnchor="middle"
                className="fill-ir_ink font-display font-bold text-[12px] uppercase"
              >
                {g.label}
              </text>
            </g>
          )
        })}
      </svg>
    </div>
  )
}
