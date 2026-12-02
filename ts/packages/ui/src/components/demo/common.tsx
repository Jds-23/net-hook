import { ArrowRight, ChevronDown, ExternalLink, RotateCw } from 'lucide-react'
import { type ReactNode, useEffect, useMemo } from 'react'
import { UserOpStatus } from '@/components/UserOpStatus.tsx'
import { Button } from '@/components/ui/button.tsx'
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from '@/components/ui/collapsible.tsx'
import { useAccount, useCurator } from '@/lib/account.tsx'
import { type RunContext, runStep, type Step, useDemoLive } from '@/lib/demoFlow.ts'
import { shortAddr } from '@/lib/format.ts'
import { usePublicNet } from '@/lib/net.ts'
import { cn } from '@/lib/utils.ts'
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
    <section className="flex h-full min-h-0 flex-col gap-3">
      <header className="flex flex-col gap-1 border-th_base-border border-b-2 pb-2 md:flex-row md:items-end md:gap-6">
        <div className="flex min-w-0 items-baseline gap-3 md:flex-none">
          <span className="flex-none whitespace-nowrap font-display font-bold text-th_accent text-xs uppercase tracking-[0.12em]">
            Step {index}
          </span>
          <h1 className="font-display font-bold text-2xl text-th_base uppercase leading-none tracking-[0.02em] md:text-3xl">
            {title}
          </h1>
        </div>
        {lead && <p className="max-w-[80ch] md:line-clamp-2 text-sm text-th_base-secondary">{lead}</p>}
      </header>
      <div className="flex min-h-0 flex-1 flex-col gap-3">{children}</div>
    </section>
  )
}

export function Bento({ children, className }: { children: ReactNode; className?: string }) {
  return (
    <div className={cn('grid h-full min-h-0 grid-cols-1 gap-3 md:auto-rows-fr md:grid-cols-12', className)}>
      {children}
    </div>
  )
}

export function Tile({
  title,
  footer,
  variant,
  className,
  children,
}: {
  title?: ReactNode
  footer?: ReactNode
  variant?: 'accent' | 'alt'
  className?: string
  children?: ReactNode
}) {
  return (
    <div
      className={cn(
        'flex min-h-0 flex-col gap-2 overflow-hidden border-2 border-th_base-border bg-th_base-bg p-3 text-sm md:p-4',
        variant === 'alt' && 'bg-th_base-alt',
        variant === 'accent' && 'border-ir_accent bg-ir_accent-tint',
        className,
      )}
    >
      {title && (
        <h2 className="flex-none font-display font-bold text-th_base-secondary text-xs uppercase tracking-[0.06em]">
          {title}
        </h2>
      )}
      {children}
      {footer && <div className="mt-auto flex flex-none flex-col gap-2 pt-1">{footer}</div>}
    </div>
  )
}

export function Detail({
  children,
  label = 'details',
  className,
}: {
  children: ReactNode
  label?: ReactNode
  className?: string
}) {
  return (
    <Collapsible className={cn('relative', className)}>
      <CollapsibleTrigger className="group inline-flex items-center gap-1 text-th_base-secondary text-xs underline-offset-4 outline-none hover:text-th_accent hover:underline focus-visible:ring-2 focus-visible:ring-th_focus">
        {label}
        <ChevronDown className="size-3 transition-transform group-data-[state=open]:rotate-180" />
      </CollapsibleTrigger>
      <CollapsibleContent className="absolute top-full left-0 z-10 mt-1 flex w-max max-w-[min(32rem,80vw)] flex-col gap-1 border-2 border-th_base-border bg-th_base-bg p-3 text-xs shadow-md">
        {children}
      </CollapsibleContent>
    </Collapsible>
  )
}

export function Cta({
  children,
  onClick,
  disabled,
  className,
}: {
  children: ReactNode
  onClick: () => void
  disabled?: boolean
  className?: string
}) {
  return (
    <Button
      type="button"
      size="lg"
      className={cn('h-12 self-start px-8 text-base', className)}
      onClick={onClick}
      disabled={disabled}
    >
      {children}
      <ArrowRight />
    </Button>
  )
}

/** The runner's current userOp or countdown, and the step's error with a retry. */
export function LiveStatus({
  step,
  onRetry,
  compact,
  className,
}: {
  step: Step
  onRetry?: () => void
  compact?: boolean
  className?: string
}) {
  const live = useDemoLive()
  const ctx = useRunContext()
  const retry = onRetry ?? (() => ctx && runStep(step, ctx))
  const waiting = live.running === step && live.wait
  const sending = live.running === step && !live.wait && live.label
  const failed = live.errorStep === step && live.error
  if (!waiting && !sending && !failed) return null
  return (
    <div className={cn('flex flex-col', compact ? 'gap-2' : 'gap-3', className)}>
      {live.running === step && live.wait && (
        <Countdown label={live.wait.label} remaining={live.wait.remaining} total={live.wait.total} />
      )}
      {live.running === step && !live.wait && live.label && (
        <UserOpStatus title={live.label} calls={[]} state={live.op} />
      )}
      {live.errorStep === step && live.error && (
        <div
          className={cn(
            'flex flex-col border-2 border-th_base-border bg-th_negative-bg',
            compact ? 'gap-2 p-2' : 'gap-3 p-4',
          )}
        >
          <p className={cn('break-words text-th_negative', compact ? 'line-clamp-3 text-xs' : 'text-sm')}>
            {live.error}
          </p>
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
