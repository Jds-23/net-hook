import { formatUnits } from 'viem'

export type Fmt = { raw: boolean }

/** Token amount: decimal string, or the raw integer with `raw`. */
export const amount = (f: Fmt, v: bigint, decimals = 18) => (f.raw ? v.toString() : formatUnits(v, decimals))

/** token1 per token0 at `tick`. */
export const priceAtTick = (tick: number) => (1.0001 ** tick).toPrecision(8)

export const big = (v: bigint) => v.toString()

/** Fixed-point `v / 2^bits` as a decimal string with `dp` fractional digits (trailing zeros trimmed). */
export function fromFixed(v: bigint, bits: number, dp = 18) {
  const neg = v < 0n
  const a = neg ? -v : v
  const int = a >> BigInt(bits)
  const frac = ((a & ((1n << BigInt(bits)) - 1n)) * 10n ** BigInt(dp)) >> BigInt(bits)
  const fracStr = frac.toString().padStart(dp, '0').replace(/0+$/, '')
  return `${neg ? '-' : ''}${int}${fracStr ? `.${fracStr}` : ''}`
}

export const fromX32 = (v: bigint, dp?: number) => fromFixed(v, 32, dp)
export const fromX128 = (v: bigint, dp?: number) => fromFixed(v, 128, dp)

/** Cut a decimal string to at most `dp` fractional digits, dropping trailing zeros. */
export function trimDecimals(s: string, dp = 6) {
  const [int, frac = ''] = s.split('.')
  const f = frac.slice(0, dp).replace(/0+$/, '')
  return f ? `${int}.${f}` : (int ?? '0')
}
