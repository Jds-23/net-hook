import { amount, vaultErrorMessage } from '@net-hook/sdk'
import { parseUnits } from 'viem'
import { z } from 'zod'
import { net, signerEnv } from '../context.ts'
import type { NetCli } from '../index.ts'

const tx = { hash: z.string(), status: z.string() }

/** Rethrow a decoded vault revert (Drift, RebalanceCostTooHigh, ...) as a readable message. */
async function explain<T>(send: () => Promise<T>): Promise<T> {
  try {
    return await send()
  } catch (e) {
    const msg = vaultErrorMessage(e)
    throw msg ? new Error(msg, { cause: e }) : e
  }
}

export function registerWrites(cli: NetCli) {
  cli.command('faucet', {
    description: 'Mint the mock pool tokens to the signer',
    args: z.object({ amount: z.string().default('1000').describe('Amount of each token') }),
    env: signerEnv,
    output: z.object({ to: z.string(), amount: z.string(), token0: z.string(), token1: z.string() }),
    async run(c) {
      const { client, addrs, wallet } = net(c.globals)
      const w = await wallet(c.env)
      const value = parseUnits(c.args.amount, 18)
      const hashes = []
      for (const token of [addrs.token0, addrs.token1]) {
        const hash = await w.mint({ token, amount: value })
        await client.waitForTransactionReceipt({ hash })
        hashes.push(hash)
      }
      return {
        to: w.account.address,
        amount: c.args.amount,
        token0: hashes[0] ?? '',
        token1: hashes[1] ?? '',
      }
    },
  })

  cli.command('deposit', {
    description: 'Deposit up to amount0 / amount1 into the vault (approves exactly what is missing)',
    args: z.object({
      amount0: z.string().describe('Max token0'),
      amount1: z.string().describe('Max token1'),
    }),
    options: z.object({ minShares: z.string().default('0').describe('Revert below this many shares') }),
    env: signerEnv,
    output: z.object({ ...tx, shares: z.string() }),
    async run(c) {
      const { client, addrs, fmt, wallet } = net(c.globals)
      const w = await wallet(c.env)
      const lp = { vault: addrs.vault, lp: w.account.address }
      const before = (await client.getAccount(lp)).shares
      const hash = await explain(() =>
        w.deposit({
          vault: addrs.vault,
          token0: addrs.token0,
          token1: addrs.token1,
          amount0Max: parseUnits(c.args.amount0, 18),
          amount1Max: parseUnits(c.args.amount1, 18),
          minShares: parseUnits(c.options.minShares, 18),
        }),
      )
      const r = await client.waitForTransactionReceipt({ hash })
      const after = (await client.getAccount(lp)).shares
      return { hash, status: r.status, shares: amount(fmt, after - before) }
    },
  })

  for (const emergency of [false, true])
    cli.command(emergency ? 'emergency-withdraw' : 'withdraw', {
      description: emergency
        ? 'Redeem vault shares without the drift check (exit fee: the larger of the fees at P̂ and at the live price)'
        : 'Redeem vault shares (exit fee is charged on redemption; reverts with Drift if the price is off P̂)',
      args: z.object({ shares: z.string().optional().describe('Shares to redeem') }),
      options: z.object({
        all: z.boolean().optional().describe('Redeem all shares'),
        to: z.string().optional().describe('Recipient (default: signer)'),
      }),
      env: signerEnv,
      output: z.object({ ...tx, shares: z.string(), exitFee: z.string() }),
      async run(c) {
        const { client, addrs, fmt, wallet } = net(c.globals)
        const w = await wallet(c.env)
        const lp = { vault: addrs.vault, lp: w.account.address }
        const shares = c.options.all
          ? (await client.getAccount(lp)).shares
          : c.args.shares
            ? parseUnits(c.args.shares, 18)
            : 0n
        if (shares === 0n) throw new Error('nothing to withdraw: pass <shares> or --all')
        const { fee } = await client.previewExitFee({ ...lp, shares })
        const p = { vault: addrs.vault, shares, to: c.options.to as `0x${string}` | undefined }
        const hash = await explain(() => (emergency ? w.emergencyWithdraw(p) : w.withdraw(p)))
        const r = await client.waitForTransactionReceipt({ hash })
        return { hash, status: r.status, shares: amount(fmt, shares), exitFee: amount(fmt, fee) }
      },
    })

  cli.command('rebalance', {
    description: 'Curator: move the vault to [lo, hi), optionally swapping idle tokens first',
    options: z.object({
      lo: z.coerce.number().int().describe('New lower tick'),
      hi: z.coerce.number().int().describe('New upper tick'),
      zeroForOne: z.boolean().optional().describe('Swap token0 → token1'),
      oneForZero: z.boolean().optional().describe('Swap token1 → token0'),
      amount: z.string().optional().describe('Exact input amount of the swap'),
      limitTick: z.coerce.number().int().optional().describe('Price limit tick of the swap'),
    }),
    env: signerEnv,
    output: z.object({ ...tx, tickLower: z.number(), tickUpper: z.number() }),
    async run(c) {
      const { client, addrs, wallet } = net(c.globals)
      const { zeroForOne, oneForZero, amount: amt, limitTick } = c.options
      if (zeroForOne && oneForZero) throw new Error('pick one of --zero-for-one / --one-for-zero')
      if ((zeroForOne || oneForZero) && !amt) throw new Error('a swap needs --amount')
      const w = await wallet(c.env)
      const hash = await explain(() =>
        w.rebalance({
          vault: addrs.vault,
          tickLower: c.options.lo,
          tickUpper: c.options.hi,
          swap: amt ? { zeroForOne: !oneForZero, amountIn: parseUnits(amt, 18), limitTick } : undefined,
        }),
      )
      const r = await client.waitForTransactionReceipt({ hash })
      return { hash, status: r.status, tickLower: c.options.lo, tickUpper: c.options.hi }
    },
  })
}
