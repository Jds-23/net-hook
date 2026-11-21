import { LogOut } from 'lucide-react'
import type { ReactNode } from 'react'
import { useConnect, useConnection, useConnectors, useDisconnect, useSwitchChain } from 'wagmi'
import { Button } from '@/components/ui/button.tsx'
import { errorMessage, shortAddr } from '@/lib/format.ts'
import { chain } from '@/lib/wagmi.ts'

/** Sidebar footer: connect, show the account, or ask to switch chain. */
export function ConnectButton() {
  const { address, chainId, status } = useConnection()
  const connect = useConnect()
  const connectors = useConnectors()
  const disconnect = useDisconnect()
  const switchChain = useSwitchChain()

  if (status !== 'connected' || !address) {
    const connector = connectors[0]
    return (
      <div className="flex flex-col gap-2">
        <Button
          className="w-full"
          disabled={!connector || connect.isPending}
          onClick={() => connector && connect.mutate({ connector })}
        >
          {connect.isPending ? 'Connecting…' : 'Connect wallet'}
        </Button>
        {connect.error && <p className="text-th_negative text-xs">{errorMessage(connect.error)}</p>}
      </div>
    )
  }

  return (
    <div className="flex flex-col gap-2">
      <div className="flex items-center justify-between gap-2">
        <span className="font-mono text-th_base" title={address}>
          {shortAddr(address)}
        </span>
        <Button
          variant="ghost"
          size="icon-sm"
          aria-label="Disconnect"
          className="text-th_base-secondary"
          onClick={() => disconnect.mutate()}
        >
          <LogOut />
        </Button>
      </div>
      {chainId !== chain.id ? (
        <Button
          variant="secondary"
          className="w-full"
          disabled={switchChain.isPending}
          onClick={() => switchChain.mutate({ chainId: chain.id })}
        >
          Switch to {chain.name}
        </Button>
      ) : (
        <span className="text-th_base-secondary text-xs">{chain.name}</span>
      )}
    </div>
  )
}

/** Renders `children` (the submit button) only when a write can go through; otherwise says why. */
export function WriteGate({ children }: { children: ReactNode }) {
  const { status, chainId } = useConnection()
  if (status !== 'connected')
    return (
      <Button disabled variant="secondary" className="h-10 w-full">
        Connect a wallet in the sidebar
      </Button>
    )
  if (chainId !== chain.id)
    return (
      <Button disabled variant="secondary" className="h-10 w-full">
        Switch to {chain.name}
      </Button>
    )
  return children
}
