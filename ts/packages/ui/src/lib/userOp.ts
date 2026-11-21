import type { Call } from '@net-hook/sdk'
import { useCallback, useState } from 'react'
import type { Hex } from 'viem'
import { useAccount } from './account.tsx'
import { errorMessage } from './format.ts'
import { useInvalidateNet } from './net.ts'

export type UserOpState =
  | { phase: 'idle' }
  | { phase: 'sending'; attempt: number }
  | { phase: 'bundling'; attempt: number; userOpHash: Hex }
  | { phase: 'retrying'; attempt: number; retryIn: number; error: string }
  | { phase: 'confirmed'; userOpHash: Hex; txHash: Hex }
  | { phase: 'failed'; error: string; userOpHash?: Hex; txHash?: Hex }

const MAX_RETRIES = 3
const RETRY_DELAY_S = 3
const RETRYABLE = [
  'Invalid Smart Account nonce used for User Operation.',
  'The Paymaster contract has not been deployed.',
]
const retryable = (e: unknown) => RETRYABLE.some((m) => String((e as Error)?.message ?? e).includes(m))
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

/** Sends a batch as one sponsored userOp from the 7702 account, retrying transient bundler errors. */
export function useUserOp() {
  const { client } = useAccount()
  const invalidate = useInvalidateNet()
  const [state, setState] = useState<UserOpState>({ phase: 'idle' })

  const send = useCallback(
    async (calls: Call[]): Promise<Hex> => {
      if (!client) throw new Error('Account not ready')
      let userOpHash: Hex | undefined
      try {
        for (let attempt = 1; ; attempt++) {
          try {
            setState({ phase: 'sending', attempt })
            userOpHash = await client.sendUserOperation({ callData: await client.account.encodeCalls(calls) })
            setState({ phase: 'bundling', attempt, userOpHash })
            const r = await client.waitForUserOperationReceipt({ hash: userOpHash })
            const txHash = r.receipt.transactionHash
            if (!r.success) {
              setState({ phase: 'failed', error: 'userOp reverted', userOpHash, txHash })
              throw new Error('userOp reverted')
            }
            setState({ phase: 'confirmed', userOpHash, txHash })
            return txHash
          } catch (e) {
            if (attempt > MAX_RETRIES || !retryable(e)) throw e
            for (let s = RETRY_DELAY_S; s > 0; s--) {
              setState({ phase: 'retrying', attempt, retryIn: s, error: errorMessage(e) })
              await sleep(1000)
            }
          }
        }
      } catch (e) {
        setState((prev) =>
          prev.phase === 'failed' ? prev : { phase: 'failed', error: errorMessage(e), userOpHash },
        )
        throw e
      } finally {
        invalidate()
      }
    },
    [client, invalidate],
  )

  const reset = useCallback(() => setState({ phase: 'idle' }), [])
  return { state, send, reset }
}
