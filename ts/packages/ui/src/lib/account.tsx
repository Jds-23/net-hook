import { useQueryClient } from '@tanstack/react-query'
import { createContext, type ReactNode, useCallback, useContext, useEffect, useMemo, useState } from 'react'
import type { Address } from 'viem'
import { errorMessage } from './format.ts'
import {
  CURATOR_KEY,
  clearPrivateKey,
  createSmartAccountClient,
  getOrCreatePrivateKey,
  LP_KEY,
  type SmartAccountClient,
} from './smartAccount.ts'

export type AccountState = {
  address: Address | undefined
  client: SmartAccountClient | undefined
  status: 'init' | 'ready' | 'error'
  error: string | undefined
  reset: () => void
}

const initial: AccountState = {
  address: undefined,
  client: undefined,
  status: 'init',
  error: undefined,
  reset: () => {},
}

const LpContext = createContext<AccountState>(initial)
const CuratorContext = createContext<AccountState>(initial)

function SmartAccountProvider({
  storageKey,
  context: Context,
  children,
}: {
  storageKey: string
  context: typeof LpContext
  children: ReactNode
}) {
  const queryClient = useQueryClient()
  const [client, setClient] = useState<SmartAccountClient>()
  const [status, setStatus] = useState<AccountState['status']>('init')
  const [error, setError] = useState<string>()

  const init = useCallback(async () => {
    setStatus('init')
    setError(undefined)
    try {
      setClient(await createSmartAccountClient(getOrCreatePrivateKey(storageKey)))
      setStatus('ready')
    } catch (e) {
      setClient(undefined)
      setError(errorMessage(e))
      setStatus('error')
    }
  }, [storageKey])

  useEffect(() => {
    init()
  }, [init])

  const reset = useCallback(() => {
    clearPrivateKey(storageKey)
    queryClient.clear()
    init()
  }, [init, queryClient, storageKey])

  const value = useMemo(
    () => ({ address: client?.account.address, client, status, error, reset }),
    [client, status, error, reset],
  )
  return <Context.Provider value={value}>{children}</Context.Provider>
}

/** The LP's 7702 account. */
export function AccountProvider({ children }: { children: ReactNode }) {
  return (
    <SmartAccountProvider storageKey={LP_KEY} context={LpContext}>
      {children}
    </SmartAccountProvider>
  )
}

export const useAccount = () => useContext(LpContext)

/** The curator's 7702 account: creates the demo pool and vault, trades and rebalances. */
export function CuratorProvider({ children }: { children: ReactNode }) {
  return (
    <SmartAccountProvider storageKey={CURATOR_KEY} context={CuratorContext}>
      {children}
    </SmartAccountProvider>
  )
}

export const useCurator = () => useContext(CuratorContext)
