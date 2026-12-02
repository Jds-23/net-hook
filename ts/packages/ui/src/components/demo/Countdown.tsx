import { Hourglass } from 'lucide-react'

/** A chain-time wait: label, seconds left and a filling bar. */
export function Countdown({ label, remaining, total }: { label: string; remaining: number; total: number }) {
  const done = total > 0 ? Math.min(1, Math.max(0, 1 - remaining / total)) : 1
  return (
    <div className="flex flex-col gap-2 border-2 border-th_base-border bg-th_base-bg px-3 py-2.5 text-sm">
      <div className="flex items-center gap-3">
        <Hourglass className="size-4 text-th_accent" />
        <span className="flex-1">{label}</span>
        <span className="font-mono tabular-nums">{remaining}s</span>
      </div>
      <div className="h-2 border border-ir_ink bg-ir_panel">
        <div
          className="ir-hatch h-full bg-ir_accent-tint transition-[width] duration-1000 ease-linear"
          style={{ width: `${done * 100}%` }}
        />
      </div>
    </div>
  )
}
