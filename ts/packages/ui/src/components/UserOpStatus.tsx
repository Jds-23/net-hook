import { Check, ExternalLink, Loader2, RotateCw, X } from 'lucide-react'
import type { UserOpState } from '@/lib/userOp.ts'
import { explorer } from '@/lib/wagmi.ts'

/** One row per userOp: what the batch holds, its phase, and the transaction once it lands. */
export function UserOpStatus({
  title,
  calls,
  state,
}: {
  title: string
  calls: string[]
  state: UserOpState
}) {
  if (state.phase === 'idle') return null
  const txHash = 'txHash' in state ? state.txHash : undefined
  const userOpHash = 'userOpHash' in state ? state.userOpHash : undefined
  return (
    <div className="flex flex-col gap-1 rounded-th_medium border border-th_base-border bg-th_base-bg px-3 py-2.5 text-sm">
      <div className="flex items-center gap-3">
        {icon(state)}
        <span className="flex-1">{title}</span>
        <span className="text-th_base-secondary">{label(state)}</span>
        {txHash && (
          <a
            href={`${explorer}/tx/${txHash}`}
            target="_blank"
            rel="noreferrer"
            aria-label="View transaction"
            className="text-th_base-secondary hover:text-th_accent"
          >
            <ExternalLink className="size-3.5" />
          </a>
        )}
      </div>
      <div className="pl-7 text-th_base-secondary text-xs">{calls.join(' · ')}</div>
      {userOpHash && (
        <div className="truncate pl-7 font-mono text-th_base-tertiary text-xs" title={userOpHash}>
          userOp {userOpHash}
        </div>
      )}
      {(state.phase === 'failed' || state.phase === 'retrying') && (
        <div className="break-words pl-7 text-th_negative text-xs">{state.error}</div>
      )}
    </div>
  )
}

function icon(s: UserOpState) {
  switch (s.phase) {
    case 'confirmed':
      return <Check className="size-4 text-th_positive" />
    case 'failed':
      return <X className="size-4 text-th_negative" />
    case 'retrying':
      return <RotateCw className="size-4 text-th_warning" />
    default:
      return <Loader2 className="size-4 animate-spin text-th_accent" />
  }
}

function label(s: UserOpState) {
  switch (s.phase) {
    case 'sending':
      return s.attempt > 1 ? `signing (try ${s.attempt})` : 'signing'
    case 'bundling':
      return 'bundling'
    case 'retrying':
      return `retry in ${s.retryIn}s (${s.attempt}/3)`
    case 'confirmed':
      return 'confirmed'
    case 'failed':
      return 'failed'
    default:
      return ''
  }
}
