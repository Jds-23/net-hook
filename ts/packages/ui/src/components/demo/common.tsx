import { ArrowRight, ExternalLink, RotateCw } from 'lucide-react'
import { type ReactNode, useEffect, useMemo } from 'react'
import { UserOpStatus } from '@/components/UserOpStatus.tsx'
import { Button } from '@/components/ui/button.tsx'
import { useAccount, useCurator } from '@/lib/account.tsx'
import { type RunContext, runStep, type Step, useDemoLive } from '@/lib/demoFlow.ts'
import { shortAddr } from '@/lib/format.ts'
import { usePublicNet } from '@/lib/net.ts'
import { Countdown } from './Countdown.tsx'

export const TX_URL = 'https://sepolia.uniscan.xyz/tx/'

/** Both 7702 accounts plus a public client, once the accounts are ready. */
export function useRunContext(): RunContext | undefined {
  const pub = usePublicNet()
  const { client: lp } = useAccount()
  const { client: curator } = useCurator()
  return useMemo(() => (lp && curator ? { pub, lp, curator } : undefined), [pub, lp, curator])
}

/** Starts `step`'s runner when the step is entered, not done, and not stopped by an error. */
export function useAutoRun(step: Step, done: boolean) {
  const ctx = useRunContext()
  const live = useDemoLive()
  const blocked = live.running !== undefined || live.errorStep === step
  useEffect(() => {
    if (ctx && !done && !blocked) runStep(step, ctx)
  }, [ctx, done, blocked, step])
  return ctx
}

export function StepFrame({
  index,
  title,
  lead,
  children,
}: {
  index: number
  title: string
  lead?: ReactNode
  children: ReactNode
}) {
  return (
    <section className="flex flex-col gap-6">
      <header className="flex flex-col gap-3 border-th_base-border border-b-[3px] pb-4">
        <span className="font-display font-bold text-th_accent text-xs uppercase tracking-[0.12em]">
          Step {index}
        </span>
        <h1 className="font-display font-bold text-4xl text-th_base uppercase leading-none tracking-[0.02em] md:text-5xl">
          {title}
        </h1>
        {lead && <p className="max-w-[60ch] text-sm text-th_base-secondary">{lead}</p>}
      </header>
      {children}
    </section>
  )
}

export function Cta({
  children,
  onClick,
  disabled,
}: {
  children: ReactNode
  onClick: () => void
  disabled?: boolean
}) {
  return (
    <Button
      type="button"
      size="lg"
      className="h-12 self-start px-8 text-base"
      onClick={onClick}
      disabled={disabled}
    >
      {children}
      <ArrowRight />
    </Button>
  )
}

/** The runner's current userOp or countdown, and the step's error with a retry. */
export function LiveStatus({ step, onRetry }: { step: Step; onRetry?: () => void }) {
  const live = useDemoLive()
  const ctx = useRunContext()
  const retry = onRetry ?? (() => ctx && runStep(step, ctx))
  return (
    <div className="flex flex-col gap-3">
      {live.running === step && live.wait && (
        <Countdown label={live.wait.label} remaining={live.wait.remaining} total={live.wait.total} />
      )}
      {live.running === step && !live.wait && live.label && (
        <UserOpStatus title={live.label} calls={[]} state={live.op} />
      )}
      {live.errorStep === step && live.error && (
        <div className="flex flex-col gap-3 border-2 border-th_base-border bg-th_negative-bg p-4">
          <p className="break-words text-sm text-th_negative">{live.error}</p>
          <Button variant="secondary" size="sm" className="self-start" onClick={retry} disabled={!ctx}>
            <RotateCw /> Retry
          </Button>
        </div>
      )}
    </div>
  )
}

export function TxLink({ hash, label }: { hash: string; label?: string }) {
  return (
    <a
      href={`${TX_URL}${hash}`}
      target="_blank"
      rel="noreferrer"
      className="inline-flex items-center gap-1 font-mono text-th_accent underline-offset-4 hover:underline"
    >
      {label ?? shortAddr(hash)}
      <ExternalLink className="size-3" />
    </a>
  )
}

/** A checklist line: done, running or waiting. */
export function Task({
  state,
  title,
  children,
}: {
  state: 'todo' | 'busy' | 'done'
  title: string
  children?: ReactNode
}) {
  return (
    <div className="flex gap-3 border-th_separator border-b border-dashed py-3 last:border-b-0">
      <span
        className={
          state === 'done'
            ? 'mt-1 size-3 shrink-0 border-2 border-ir_ink bg-ir_ink'
            : state === 'busy'
              ? 'mt-1 size-3 shrink-0 animate-pulse border-2 border-ir_accent bg-ir_accent'
              : 'mt-1 size-3 shrink-0 border-2 border-ir_ghost'
        }
      />
      <div className="flex min-w-0 flex-1 flex-col gap-1">
        <span className={state === 'todo' ? 'text-th_base-secondary' : 'text-th_base'}>{title}</span>
        {children && <div className="flex flex-col gap-1 text-th_base-secondary text-xs">{children}</div>}
      </div>
    </div>
  )
}

export function Panel({ children }: { children: ReactNode }) {
  return <div className="border-2 border-th_base-border bg-th_base-bg px-4 py-1 text-sm">{children}</div>
}
