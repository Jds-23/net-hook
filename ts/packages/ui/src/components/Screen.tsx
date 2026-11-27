import { RefreshCw } from 'lucide-react'
import type { ReactNode } from 'react'
import { Button } from '@/components/ui/button.tsx'
import { cn } from '@/lib/utils.ts'

/** Port of Porto's ComponentScreen: a titled column of sections. */
export function Screen({
  title,
  children,
  maxWidth = 600,
  onRefresh,
  refreshing,
}: {
  title: ReactNode
  children: ReactNode
  maxWidth?: number
  onRefresh?: () => void
  refreshing?: boolean
}) {
  return (
    <div className="flex flex-col gap-4 py-4" style={{ maxWidth }}>
      <h1 className="mb-4 flex items-center gap-2 text-2xl text-th_base">
        {title}
        {onRefresh && (
          <Button
            variant="ghost"
            size="icon-sm"
            className="text-th_base-secondary"
            onClick={onRefresh}
            aria-label="Refresh"
          >
            <RefreshCw className={cn(refreshing && 'animate-spin')} />
          </Button>
        )}
      </h1>
      <div className="w-full space-y-6">{children}</div>
    </div>
  )
}

Screen.Section = function Section({
  title,
  children,
  surface = 'plane',
}: {
  title?: ReactNode
  children: ReactNode
  surface?: 'plane' | 'base' | 'base-alt'
}) {
  return (
    <section className="w-full">
      {title && <h2 className="mb-3 flex items-center gap-2 text-lg text-th_base">{title}</h2>}
      <div
        className={cn(
          surface !== 'plane' && 'rounded-th_medium border border-th_base-border p-4',
          surface === 'base' && 'bg-th_base-bg',
          surface === 'base-alt' && 'bg-th_base-alt',
        )}
      >
        {children}
      </div>
    </section>
  )
}
