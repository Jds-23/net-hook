import { createFileRoute, Link } from '@tanstack/react-router'
import { RotateCcw } from 'lucide-react'
import { DepositStep } from '@/components/demo/DepositStep.tsx'
import { IntroStep } from '@/components/demo/IntroStep.tsx'
import { NameStep } from '@/components/demo/NameStep.tsx'
import { PayoutStep } from '@/components/demo/PayoutStep.tsx'
import { PrepareStep } from '@/components/demo/PrepareStep.tsx'
import { ResultCard } from '@/components/demo/ResultCard.tsx'
import { SimStep } from '@/components/demo/SimStep.tsx'
import { Button } from '@/components/ui/button.tsx'
import { resetFlow, STEPS, type Step, useDemoFlow } from '@/lib/demoFlow.ts'
import { cn } from '@/lib/utils.ts'

export const Route = createFileRoute('/')({ component: Home })

const LABELS: Record<Step, string> = {
  name: 'Name',
  intro: 'Accounts',
  prepare: 'Pool',
  deposit: 'Deposit',
  sim: 'Market',
  payout: 'Payout',
  result: 'Result',
}

const SCREENS = {
  name: NameStep,
  intro: IntroStep,
  prepare: PrepareStep,
  deposit: DepositStep,
  sim: SimStep,
  payout: PayoutStep,
  result: ResultCard,
} satisfies Record<Step, () => unknown>

function Home() {
  const flow = useDemoFlow()
  const current = STEPS.indexOf(flow.step)
  const Screen = SCREENS[flow.step]

  return (
    <div className="grid min-h-dvh grid-cols-[minmax(0,1fr)] grid-rows-[auto_1fr] md:h-dvh">
      <header className="flex flex-wrap items-center justify-between gap-x-4 gap-y-2 border-ir_ink border-b-2 bg-th_frame px-4 py-2 md:px-6">
        <span className="ir-plaque text-sm">net-hook demo</span>
        <ol className="order-3 flex w-full gap-1 overflow-x-auto md:order-none md:w-auto">
          {STEPS.map((s, i) => (
            <li
              key={s}
              className={cn(
                'flex-none border-2 px-2 py-1 text-center font-display font-bold text-[11px] uppercase tracking-[0.06em]',
                i < current && 'border-ir_ink bg-ir_ink text-ir_panel',
                i === current && 'border-ir_accent bg-ir_accent-tint text-th_accent',
                i > current && 'border-ir_ghost text-ir_ghost',
              )}
            >
              {LABELS[s]}
            </li>
          ))}
        </ol>
        <div className="flex items-center gap-2 text-xs">
          {flow.step !== 'name' && (
            <Button
              variant="ghost"
              size="sm"
              onClick={() => {
                if (window.confirm('Start over? The demo state is cleared; your accounts stay.')) resetFlow()
              }}
            >
              <RotateCcw /> Start over
            </Button>
          )}
          <Link
            to="/Meter"
            className="text-th_base-secondary underline-offset-4 hover:text-th_accent hover:underline"
          >
            Other screens →
          </Link>
        </div>
      </header>
      <main className="mx-auto flex min-h-0 w-full max-w-[1360px] flex-col px-4 py-4 md:overflow-hidden md:px-6 md:py-5">
        <div className="min-h-0 flex-1">
          <Screen />
        </div>
      </main>
    </div>
  )
}
