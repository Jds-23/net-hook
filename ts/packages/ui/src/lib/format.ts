import { amount, trimDecimals } from '@net-hook/sdk'
import type { Address } from 'viem'

/** 18-decimal token amount, trimmed for display. */
export const tokens = (v: bigint, dp = 6) => trimDecimals(amount({ raw: false }, v), dp)

export const shortAddr = (a: Address | string) => `${a.slice(0, 6)}…${a.slice(-4)}`

export function errorMessage(e: unknown) {
  if (e && typeof e === 'object' && 'shortMessage' in e) return String(e.shortMessage)
  return e instanceof Error ? e.message : String(e)
}
