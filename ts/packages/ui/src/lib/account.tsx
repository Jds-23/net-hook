import { useQueryClient } from '@tanstack/react-query'
import { createContext, type ReactNode, useCallback, useContext, useEffect, useMemo, useState } from 'react'
import type { Address } from 'viem'
import { errorMessage } from './format.ts'
import {
  clearPrivateKey,
  createSmartAccountClient,
  getOrCreatePrivateKey,
  type SmartAccountClient,
} from './smartAccount.ts'

type AccountState = {
  address: Address | undefined
  client: SmartAccountClient | undefined
  status: 'init' | 'ready' | 'error'
  error: string | undefined
  reset: () => void
}

const AccountContext = createContext<AccountState>({
  address: undefined,
  client: undefined,
  status: 'init',
  error: undefined,
  reset: () => {},
})

export function AccountProvider({ children }: { children: ReactNode }) {
  const queryClient = useQueryClient()
  const [client, setClient] = useState<SmartAccountClient>()
  const [status, setStatus] = useState<AccountState['status']>('init')
  const [error, setError] = useState<string>()

  const init = useCallback(async () => {
    setStatus('init')
    setError(undefined)
    try {
      setClient(await createSmartAccountClient(getOrCreatePrivateKey()))
      setStatus('ready')
    } catch (e) {
      setClient(undefined)
      setError(errorMessage(e))
      setStatus('error')
    }
  }, [])

  useEffect(() => {
    init()
  }, [init])

  const reset = useCallback(() => {
    clearPrivateKey()
    queryClient.clear()
    init()
  }, [init, queryClient])

  const value = useMemo(
    () => ({ address: client?.account.address, client, status, error, reset }),
    [client, status, error, reset],
  )
  return <AccountContext.Provider value={value}>{children}</AccountContext.Provider>
}

export const useAccount = () => useContext(AccountContext)
