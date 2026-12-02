import type { Call } from '@net-hook/sdk'
import { useCallback, useState } from 'react'
import type { Hex, TransactionReceipt } from 'viem'
import { useAccount } from './account.tsx'
import { errorMessage } from './format.ts'
import { useInvalidateNet } from './net.ts'
import type { SmartAccountClient } from './smartAccount.ts'

export type UserOpState =
  | { phase: 'idle' }
  | { phase: 'sending'; attempt: number }
  | { phase: 'bundling'; attempt: number; userOpHash: Hex }
  | { phase: 'retrying'; attempt: number; retryIn: number; error: string }
  | { phase: 'confirmed'; userOpHash: Hex; txHash: Hex }
  | { phase: 'failed'; error: string; userOpHash?: Hex; txHash?: Hex }

const MAX_RETRIES = 3
const RETRY_DELAY_S = 3
const CALL_GAS_MULTIPLIER = 2n
const RETRYABLE = [
  'Invalid Smart Account nonce used for User Operation.',
  'The Paymaster contract has not been deployed.',
  "rejected by EntryPoint's `simulateValidation`",
]
const retryable = (e: unknown) => RETRYABLE.some((m) => String((e as Error)?.message ?? e).includes(m))
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

/**
 * Sends `calls` as one sponsored userOp from `client`, retrying transient bundler errors.
 * Reports progress through `onState`; resolves with the bundle transaction's receipt.
 */
export async function executeUserOp(
  client: SmartAccountClient,
  calls: Call[],
  onState: (s: UserOpState) => void = () => {},
): Promise<TransactionReceipt> {
  let userOpHash: Hex | undefined
  let failed = false
  try {
    for (let attempt = 1; ; attempt++) {
      try {
        onState({ phase: 'sending', attempt })
        const callData = await client.account.encodeCalls(calls)
        const gas = await client.estimateUserOperationGas({ callData })
        userOpHash = await client.sendUserOperation({
          callData,
          callGasLimit: gas.callGasLimit * CALL_GAS_MULTIPLIER,
          verificationGasLimit: gas.verificationGasLimit,
          preVerificationGas: gas.preVerificationGas,
        })
        onState({ phase: 'bundling', attempt, userOpHash })
        const r = await client.waitForUserOperationReceipt({ hash: userOpHash })
        const txHash = r.receipt.transactionHash
        if (!r.success) {
          failed = true
          onState({ phase: 'failed', error: 'userOp reverted', userOpHash, txHash })
          throw new Error('userOp reverted')
        }
        onState({ phase: 'confirmed', userOpHash, txHash })
        return r.receipt
      } catch (e) {
        if (failed || attempt > MAX_RETRIES || !retryable(e)) throw e
        for (let s = RETRY_DELAY_S; s > 0; s--) {
          onState({ phase: 'retrying', attempt, retryIn: s, error: errorMessage(e) })
          await sleep(1000)
        }
      }
    }
  } catch (e) {
    if (!failed) onState({ phase: 'failed', error: errorMessage(e), userOpHash })
    throw e
  }
}

/**
 * Sends a batch as one sponsored userOp from the 7702 account (the LP's unless `client` is given),
 * retrying transient bundler errors.
 */
export function useUserOp(client?: SmartAccountClient) {
  const { client: lp } = useAccount()
  const sender = client ?? lp
  const invalidate = useInvalidateNet()
  const [state, setState] = useState<UserOpState>({ phase: 'idle' })

  const sendForReceipt = useCallback(
    async (calls: Call[]) => {
      if (!sender) throw new Error('Account not ready')
      try {
        return await executeUserOp(sender, calls, setState)
      } finally {
        invalidate()
      }
    },
    [sender, invalidate],
  )

  const send = useCallback(
    async (calls: Call[]): Promise<Hex> => (await sendForReceipt(calls)).transactionHash,
    [sendForReceipt],
  )

  const reset = useCallback(() => setState({ phase: 'idle' }), [])
  return { state, send, sendForReceipt, reset }
}
