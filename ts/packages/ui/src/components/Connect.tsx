import { mintCall } from '@net-hook/sdk'
import { Loader2, RotateCcw } from 'lucide-react'
import type { ReactNode } from 'react'
import { parseUnits } from 'viem'
import { Button } from '@/components/ui/button.tsx'
import { useAccount } from '@/lib/account.tsx'
import { errorMessage } from '@/lib/format.ts'
import { deployment, useTokenBalances } from '@/lib/net.ts'
import { useUserOp } from '@/lib/userOp.ts'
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
      <div className="text-th_base">
        <Address value={address} />
      </div>
      <GetTokens />
      <div className="flex items-center justify-between gap-1 text-th_base-secondary text-xs">
        <span>7702 account · {chain.name}</span>
        <Button
          variant="ghost"
          size="icon-xs"
          aria-label="Reset account"
          title="Reset account"
          className="shrink-0 text-th_base-secondary"
          onClick={() => {
            if (window.confirm('Reset the demo account? A new key and address are generated.')) reset()
          }}
        >
          <RotateCcw />
        </Button>
      </div>
    </div>
  )
}

const FAUCET_AMOUNT = parseUnits('1000', 18)

/** One-click faucet while the account holds neither mock token. */
function GetTokens() {
  const { address } = useAccount()
  const balances = useTokenBalances()
  const op = useUserOp()
  const busy = op.state.phase === 'sending' || op.state.phase === 'bundling' || op.state.phase === 'retrying'
  const empty = balances.data?.every((b) => b === 0n)
  if (!address || (!empty && !busy)) return null
  return (
    <div className="flex flex-col gap-1">
      <Button
        size="sm"
        disabled={busy}
        onClick={() =>
          op
            .send([
              mintCall({ token: deployment.token0, amount: FAUCET_AMOUNT, to: address }),
              mintCall({ token: deployment.token1, amount: FAUCET_AMOUNT, to: address }),
            ])
            .catch(() => {})
        }
      >
        {busy ? <Loader2 className="animate-spin" /> : null}
        {busy ? 'Minting…' : 'Get tokens'}
      </Button>
      {op.state.phase === 'failed' && (
        <p className="break-words text-th_negative text-xs">{errorMessage(op.state.error)}</p>
      )}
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
