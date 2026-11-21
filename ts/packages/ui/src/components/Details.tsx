import { Check, Copy } from 'lucide-react'
import { type ReactNode, useState } from 'react'
import { Skeleton } from '@/components/ui/skeleton.tsx'
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip.tsx'

/** Label / value rows, like Porto's Details. */
export function Details({ children }: { children: ReactNode }) {
  return (
    <div className="flex flex-col divide-y divide-th_separator rounded-th_medium border border-th_base-border bg-th_base-bg px-3 text-sm">
      {children}
    </div>
  )
}

/** One row. `raw` shows on hover and is what the copy button copies. */
export function Row({ label, value, raw }: { label: ReactNode; value: ReactNode | undefined; raw?: string }) {
  return (
    <div className="flex min-h-10 items-center justify-between gap-4 py-2">
      <span className="shrink-0 text-th_base-secondary">{label}</span>
      {value === undefined ? (
        <Skeleton className="h-4 w-24" />
      ) : raw === undefined ? (
        <span className="min-w-0 truncate text-right font-mono tabular-nums">{value}</span>
      ) : (
        <span className="flex min-w-0 items-center gap-1">
          <Tooltip>
            <TooltipTrigger asChild>
              <span className="min-w-0 cursor-default truncate text-right font-mono tabular-nums">
                {value}
              </span>
            </TooltipTrigger>
            <TooltipContent className="max-w-[420px] font-mono break-all">{raw}</TooltipContent>
          </Tooltip>
          <CopyButton text={raw} />
        </span>
      )}
    </div>
  )
}

export function CopyButton({ text }: { text: string }) {
  const [done, setDone] = useState(false)
  return (
    <button
      type="button"
      aria-label="Copy"
      className="shrink-0 rounded-th_small p-1 text-th_base-secondary hover:text-th_base"
      onClick={() => {
        navigator.clipboard.writeText(text).then(() => {
          setDone(true)
          setTimeout(() => setDone(false), 1200)
        })
      }}
    >
      {done ? <Check className="size-3.5" /> : <Copy className="size-3.5" />}
    </button>
  )
}
