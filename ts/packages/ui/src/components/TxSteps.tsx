import { Check, CircleDashed, ExternalLink, Loader2, Minus, X } from 'lucide-react'
import { useCallback, useState } from 'react'
import type { Hex } from 'viem'
import { explorer } from '@/lib/wagmi.ts'

export type StepStatus = 'waiting' | 'pending' | 'confirmed' | 'skipped' | 'failed'
export type Step = { id: string; label: string; status: StepStatus; hash?: Hex; note?: string }

export function useSteps(initial: readonly { id: string; label: string }[]) {
  const fresh = useCallback(() => initial.map((s) => ({ ...s, status: 'waiting' as const })), [initial])
  const [steps, setSteps] = useState<Step[]>([])
  const reset = useCallback(() => setSteps(fresh()), [fresh])
  const update = useCallback(
    (id: string, patch: Partial<Step>) =>
      setSteps((ss) => ss.map((s) => (s.id === id ? { ...s, ...patch } : s))),
    [],
  )
  const failPending = useCallback(
    () => setSteps((ss) => ss.map((s) => (s.status === 'pending' ? { ...s, status: 'failed' as const } : s))),
    [],
  )
  const clear = useCallback(() => setSteps([]), [])
  return { steps, reset, update, failPending, clear }
}

const icon: Record<StepStatus, React.ReactNode> = {
  waiting: <CircleDashed className="size-4 text-th_base-tertiary" />,
  pending: <Loader2 className="size-4 animate-spin text-th_accent" />,
  confirmed: <Check className="size-4 text-th_positive" />,
  skipped: <Minus className="size-4 text-th_base-secondary" />,
  failed: <X className="size-4 text-th_negative" />,
}

const text: Record<StepStatus, string> = {
  waiting: 'waiting',
  pending: 'pending',
  confirmed: 'confirmed',
  skipped: 'skipped',
  failed: 'failed',
}

export function TxSteps({ steps }: { steps: Step[] }) {
  if (steps.length === 0) return null
  return (
    <ol className="flex flex-col divide-y divide-th_separator rounded-th_medium border border-th_base-border bg-th_base-bg px-3 text-sm">
      {steps.map((s) => (
        <li key={s.id} className="flex min-h-10 items-center gap-3 py-2">
          {icon[s.status]}
          <span className="flex-1">{s.label}</span>
          <span className="text-th_base-secondary">{s.note ?? text[s.status]}</span>
          {s.hash && (
            <a
              href={`${explorer}/tx/${s.hash}`}
              target="_blank"
              rel="noreferrer"
              aria-label="View transaction"
              className="text-th_base-secondary hover:text-th_accent"
            >
              <ExternalLink className="size-3.5" />
            </a>
          )}
        </li>
      ))}
    </ol>
  )
}
