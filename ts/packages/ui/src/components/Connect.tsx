import { Loader2, RotateCcw } from 'lucide-react'
import type { ReactNode } from 'react'
import { Button } from '@/components/ui/button.tsx'
import { useAccount } from '@/lib/account.tsx'
import { chain } from '@/lib/wagmi.ts'
import { Address } from './Address.tsx'

/** Sidebar footer: the 7702 demo account. */
export function AccountFooter() {
  const { address, status, error, reset } = useAccount()

  if (status === 'init')
    return (
      <span className="flex items-center gap-2 text-th_base-secondary">
        <Loader2 className="size-3.5 animate-spin" /> Creating account…
      </span>
    )

  if (status === 'error' || !address)
    return (
      <div className="flex flex-col gap-2">
        <p className="break-words text-th_negative text-xs">{error ?? 'No account'}</p>
        <Button variant="secondary" size="sm" onClick={reset}>
          Retry
        </Button>
      </div>
    )

  return (
    <div className="flex flex-col gap-2">
      <div className="flex items-center justify-between gap-1 text-th_base">
        <Address value={address} />
        <Button
          variant="ghost"
          size="icon-sm"
          aria-label="Reset account"
          title="Reset account"
          className="text-th_base-secondary"
          onClick={() => {
            if (window.confirm('Reset the demo account? A new key and address are generated.')) reset()
          }}
        >
          <RotateCcw />
        </Button>
      </div>
      <span className="text-th_base-secondary text-xs">7702 account · {chain.name}</span>
    </div>
  )
}

/** Renders `children` (the submit button) only when the account is ready. */
export function WriteGate({ children }: { children: ReactNode }) {
  const { status } = useAccount()
  if (status !== 'ready')
    return (
      <Button disabled variant="secondary" className="h-10 w-full">
        {status === 'init' ? 'Creating account…' : 'Account unavailable'}
      </Button>
    )
  return children
}
