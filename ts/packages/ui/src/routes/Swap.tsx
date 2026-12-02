import {
  getSlot0,
  poolKey,
  priceAtTick,
  quoteExactInput,
  slippageLimit,
  swapCalls,
  trimDecimals,
} from '@net-hook/sdk'
import { useMutation } from '@tanstack/react-query'
import { createFileRoute } from '@tanstack/react-router'
import { ArrowDownUp, ChevronRight } from 'lucide-react'
import { useState } from 'react'
import { type Address, erc20Abi } from 'viem'
import { WriteGate } from '@/components/Connect.tsx'
import { Details, Row } from '@/components/Details.tsx'
import { Screen } from '@/components/Screen.tsx'
import { TokenAmountInput } from '@/components/TokenAmountInput.tsx'
import { UserOpStatus } from '@/components/UserOpStatus.tsx'
import { Button } from '@/components/ui/button.tsx'
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from '@/components/ui/collapsible.tsx'
import { Input } from '@/components/ui/input.tsx'
import { useAccount } from '@/lib/account.tsx'
import { errorMessage, tokens } from '@/lib/format.ts'
import {
  deployment,
  parseAmount,
  useAllowances,
  useDebounced,
  useNetQuery,
  usePublicNet,
  useTokenBalances,
  useTokenSymbols,
} from '@/lib/net.ts'
import { useUserOp } from '@/lib/userOp.ts'
import { cn } from '@/lib/utils.ts'

export const Route = createFileRoute('/Swap')({ component: Swap })

const key = poolKey(deployment)
const Q96 = 2 ** 96
const SLIPPAGE_PRESETS = [10, 50, 100]

/** token1 per token0 at a sqrt price. */
const priceAtSqrt = (sqrtPriceX96: bigint) => ((Number(sqrtPriceX96) / Q96) ** 2).toPrecision(8)

type Snapshot = {
  tick: number
  sqrtPriceX96: bigint
  meanTick: number
  totalValue: bigint
  balances: readonly [bigint, bigint]
}

function Swap() {
  const client = usePublicNet()
  const { address } = useAccount()
  const [s0, s1] = useTokenSymbols()
  const balances = useTokenBalances()
  const allowances = useAllowances(deployment.swapRouter)
  const op = useUserOp()

  const [zeroForOne, setZeroForOne] = useState(true)
  const [value, setValue] = useState('')
  const [slippageBps, setSlippageBps] = useState(50)
  const amountIn = parseAmount(value)
  const debounced = useDebounced(amountIn)
  const [inSym, outSym] = zeroForOne ? [s0, s1] : [s1, s0]
  const [inIdx, outIdx] = zeroForOne ? ([0, 1] as const) : ([1, 0] as const)

  const slot0 = useNetQuery(['slot0'], () =>
    getSlot0(client, { stateView: deployment.stateView, poolId: deployment.poolId }),
  )
  const quote = useNetQuery(
    ['quote', zeroForOne, debounced?.toString()],
    // biome-ignore lint/style/noNonNullAssertion: enabled only with an amount
    () => quoteExactInput(client, { quoter: deployment.quoter, key, zeroForOne, amountIn: debounced! }),
    !!debounced,
  )

  const limit = slot0.data && slippageLimit(slot0.data.sqrtPriceX96, zeroForOne, slippageBps)
  const calls =
    amountIn && limit
      ? swapCalls({
          router: deployment.swapRouter,
          key,
          zeroForOne,
          amountIn,
          sqrtPriceLimitX96: limit,
          allowance: allowances.data?.[inIdx],
        })
      : undefined
  const callLabels = calls?.map((c) => (c.to === deployment.swapRouter ? 'swap' : `approve ${inSym}`))
  const tooMuch =
    amountIn !== undefined && balances.data !== undefined && amountIn > (balances.data[inIdx] ?? 0n)
  const quoteFresh = quote.data && debounced === amountIn
  // End-of-swap price move ≈ 2 × the average shortfall vs spot after the LP fee (constant liquidity).
  const impactBps =
    quoteFresh && quote.data && amountIn && slot0.data
      ? (() => {
          const p = (Number(slot0.data.sqrtPriceX96) / Q96) ** 2
          const spot = zeroForOne ? p : 1 / p
          const rate = Number(quote.data.amountOut) / Number(amountIn)
          return Math.max(0, 2 * (1 - rate / (spot * (1 - deployment.fee / 1e6))) * 10_000)
        })()
      : undefined
  const partial = impactBps !== undefined && impactBps > slippageBps

  const snapshot = async (lp: Address): Promise<Snapshot> => {
    const bal = (token: Address) =>
      client.readContract({ address: token, abi: erc20Abi, functionName: 'balanceOf', args: [lp] })
    const [s, meanTick, vault, b0, b1] = await Promise.all([
      getSlot0(client, { stateView: deployment.stateView, poolId: deployment.poolId }),
      client.getMeanTick({ hook: deployment.hook, poolId: deployment.poolId }),
      client.getVault({ vault: deployment.vault }),
      bal(deployment.token0),
      bal(deployment.token1),
    ])
    return { ...s, meanTick, totalValue: vault.totalValueAtHat, balances: [b0, b1] }
  }

  const [sent, setSent] = useState<string[]>([])
  const run = useMutation({
    mutationFn: async () => {
      if (!address || !amountIn || !callLabels) return
      const before = await snapshot(address)
      const batch = swapCalls({
        router: deployment.swapRouter,
        key,
        zeroForOne,
        amountIn,
        sqrtPriceLimitX96: slippageLimit(before.sqrtPriceX96, zeroForOne, slippageBps),
        allowance: allowances.data?.[inIdx],
      })
      setSent(batch.map((c) => (c.to === deployment.swapRouter ? 'swap' : `approve ${inSym}`)))
      await op.send(batch)
      const after = await snapshot(address)
      return {
        before,
        after,
        inSym,
        outSym,
        amountIn,
        spent: before.balances[inIdx] - after.balances[inIdx],
        received: after.balances[outIdx] - before.balances[outIdx],
      }
    },
  })

  const r = run.data

  return (
    <Screen title="Swap" maxWidth={480}>
      <Screen.Section>
        <form
          className="flex flex-col gap-4"
          onSubmit={(e) => {
            e.preventDefault()
            run.mutate()
          }}
        >
          <TokenAmountInput
            label={`From ${inSym}`}
            value={value}
            onChange={setValue}
            balance={balances.data?.[inIdx]}
          />
          <div className="-my-2 flex justify-center">
            <Button
              type="button"
              variant="secondary"
              size="icon-sm"
              aria-label="Flip direction"
              onClick={() => setZeroForOne((z) => !z)}
            >
              <ArrowDownUp />
            </Button>
          </div>
          <div className="flex flex-col gap-1.5">
            <div className="flex items-baseline justify-between text-sm">
              <span className="font-medium">To {outSym} (quote)</span>
              {balances.data && (
                <span className="text-th_base-secondary">
                  Balance{' '}
                  <span className="font-mono tabular-nums">{tokens(balances.data[outIdx] ?? 0n)}</span>
                </span>
              )}
            </div>
            <div
              className={cn(
                'flex h-10 items-center rounded-md border border-input bg-th_base-alt px-3 font-mono text-sm tabular-nums',
                !quoteFresh && 'text-th_base-secondary',
              )}
            >
              {quote.data && debounced ? tokens(quote.data.amountOut) : '0.0'}
            </div>
          </div>

          <Collapsible>
            <CollapsibleTrigger className="group flex items-center gap-1 text-sm text-th_base-secondary hover:text-th_base">
              <ChevronRight className="size-4 transition-transform group-data-[state=open]:rotate-90" />
              Slippage {slippageBps / 100}%
            </CollapsibleTrigger>
            <CollapsibleContent className="flex items-center gap-2 pt-3">
              {SLIPPAGE_PRESETS.map((bps) => (
                <Button
                  key={bps}
                  type="button"
                  size="sm"
                  variant={bps === slippageBps ? 'default' : 'secondary'}
                  onClick={() => setSlippageBps(bps)}
                >
                  {bps / 100}%
                </Button>
              ))}
              <Input
                aria-label="Custom slippage percent"
                inputMode="decimal"
                className="h-8 w-20 bg-th_field font-mono"
                placeholder="%"
                onChange={(e) => {
                  const pct = Number.parseFloat(e.target.value)
                  if (pct > 0 && pct < 100) setSlippageBps(Math.round(pct * 100))
                }}
              />
            </CollapsibleContent>
          </Collapsible>

          {amountIn ? (
            <Details>
              <Row
                label="Rate"
                value={
                  quoteFresh && quote.data
                    ? `1 ${inSym} = ${trimDecimals(String(Number(quote.data.amountOut) / Number(amountIn)), 6)} ${outSym}`
                    : undefined
                }
              />
              <Row
                label="Pool price"
                value={slot0.data && `${priceAtSqrt(slot0.data.sqrtPriceX96)} ${s1}/${s0}`}
              />
              <Row
                label={`Price limit (${slippageBps / 100}%)`}
                value={limit === undefined ? undefined : `${priceAtSqrt(limit)} ${s1}/${s0}`}
                raw={limit === undefined ? undefined : `sqrtPriceLimitX96 ${limit}`}
              />
              <Row
                label="Price impact"
                value={impactBps === undefined ? undefined : `≈ ${(impactBps / 100).toFixed(2)}%`}
              />
              <Row label="LP fee" value={`${deployment.fee / 10_000}%`} />
            </Details>
          ) : null}
          {tooMuch && <p className="text-sm text-th_negative">More than your {inSym} balance</p>}
          {partial && !tooMuch && (
            <p className="text-sm text-th_warning">
              Price impact exceeds the {slippageBps / 100}% limit; the swap will fill partially. Raise
              slippage or swap less.
            </p>
          )}
          {callLabels && !tooMuch && (
            <p className="text-th_base-secondary text-xs">
              One userOp: {callLabels.join(' · ')}. Fills partially if the price hits the limit.
            </p>
          )}
          <WriteGate>
            <Button type="submit" className="h-10 w-full" disabled={!calls || tooMuch || run.isPending}>
              {run.isPending ? 'Swapping…' : `Swap ${inSym} → ${outSym}`}
            </Button>
          </WriteGate>
          {run.error && op.state.phase === 'idle' && (
            <p className="text-sm text-th_negative">{errorMessage(run.error)}</p>
          )}
          <UserOpStatus title="Swap" calls={sent} state={op.state} />
        </form>
      </Screen.Section>

      {r && (
        <>
          <Screen.Section title="Result">
            <Details>
              <Row label={`Spent ${r.inSym}`} value={tokens(r.spent)} raw={String(r.spent)} />
              <Row label={`Received ${r.outSym}`} value={tokens(r.received)} raw={String(r.received)} />
              {r.spent < r.amountIn && (
                <Row
                  label="Fill"
                  value={`partial: hit the price limit (${tokens(r.amountIn - r.spent)} unspent)`}
                />
              )}
            </Details>
          </Screen.Section>
          <Screen.Section title="Hook, before → after">
            <Details>
              <Row label="Pool tick" value={`${r.before.tick} → ${r.after.tick}`} />
              <Row
                label={`Pool price (${s1}/${s0})`}
                value={`${priceAtSqrt(r.before.sqrtPriceX96)} → ${priceAtSqrt(r.after.sqrtPriceX96)}`}
              />
              <Row
                label="Meter mean tick"
                value={`${r.before.meanTick} → ${r.after.meanTick} (${priceAtTick(r.after.meanTick)})`}
              />
              <Row
                label={`Vault value (${s1})`}
                value={`${tokens(r.before.totalValue)} → ${tokens(r.after.totalValue)}`}
                raw={`Δ ${r.after.totalValue - r.before.totalValue}`}
              />
            </Details>
          </Screen.Section>
        </>
      )}
    </Screen>
  )
}
