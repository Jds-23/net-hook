import { formatUnits } from 'viem'

export type Fmt = { raw: boolean }

/** Token amount: decimal string, or the raw integer with `--raw`. */
export const amount = (f: Fmt, v: bigint, decimals = 18) => (f.raw ? v.toString() : formatUnits(v, decimals))

/** token1 per token0 at `tick`. */
export const priceAtTick = (tick: number) => (1.0001 ** tick).toPrecision(8)

export const big = (v: bigint) => v.toString()
