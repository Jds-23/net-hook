import type { Address, Hex } from 'viem'
import { unichainSepolia } from 'viem/chains'

export type Deployment = {
  chainId: number
  poolManager: Address
  hook: Address
  vault: Address
  /** `NetAccountant` of the vault (CREATE from the vault, nonce 1): per-LP accounts and exit fee. */
  accountant: Address
  token0: Address
  token1: Address
  poolId: Hex
  fee: number
  tickSpacing: number
  /** v4 `PoolSwapTest` for this pool. */
  swapRouter: Address
  /** Uniswap `V4Quoter`. */
  quoter: Address
  /** Uniswap `StateView`. */
  stateView: Address
  deployBlock: bigint
}

export const deployments = {
  [unichainSepolia.id]: {
    chainId: unichainSepolia.id,
    poolManager: '0x00B036B58a818B1BC34d502D3fE730Db729e62AC',
    hook: '0x0220956e1ef24B75d55d7f29Ab37E0fd1d0d9F80',
    vault: '0x64390Af2eE998E3A08BFE3e762A98a0a0dbea339',
    accountant: '0x9C82F878b0DA97657d3b9A5B188f06def3BF56B2',
    token0: '0x12546E8fAc640881f5E1bA783Dc0f46b69541D76',
    token1: '0xFaAfD49aDE444981A23052b428e14fFe3e986328',
    poolId: '0xec27831776b82010fc15d64e2f24341ddf6afdaa1b47b8a0d27386f336014e30',
    fee: 500,
    tickSpacing: 10,
    swapRouter: '0x7d7AC71d302c291C1b9c64f6156Ef87560911375',
    quoter: '0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472',
    stateView: '0xc199f1072a74d4e905aba1a84d9a45e2546b6222',
    // Lower bound (chain head when the #18 batches were built); set to the batch B block after the broadcast.
    deployBlock: 68941007n,
  },
} as const satisfies Record<number, Deployment>

/**
 * Earlier Unichain Sepolia deployments, kept for reading old events only. Their hooks carry other
 * permission bits and ABIs (per-position accounts, `ExitFeeCharged`); the SDK ABIs do not match them.
 */
export const superseded = [
  {
    date: '2026-11-23',
    hook: '0x196cC4B275F7D9778C504C5c815C1Da3aC231F81',
    vault: '0x76057C0a2D75c43B5e1Ee1A9B08e685126C593cF',
    poolId: '0x178c7ee7946ac68474d70342eeb592aa8b9d09c3e668c059c1356dbf04f64c02',
    deployBlock: 68496985n,
    reason: 'phase-2 hook: per-position accounts and exit fee via afterRemoveLiquidityReturnDelta (#17, #18)',
  },
  {
    date: '2026-11-21',
    hook: '0xB1697325daA6cc13Ac615d1Dbfc4919fd8f71f81',
    vault: '0xBeBc79EdD968d3C12ba24CeAA204174dA24dF197',
    reason: 'old ExitFee event',
  },
] as const

export function getDeployment(chainId: number): Deployment {
  const d = (deployments as Record<number, Deployment>)[chainId]
  if (!d) throw new Error(`no Net deployment on chain ${chainId}`)
  return d
}

export type PoolKey = {
  currency0: Address
  currency1: Address
  fee: number
  tickSpacing: number
  hooks: Address
}

/** The v4 pool key of the deployment's pool. */
export function poolKey(d: Deployment): PoolKey {
  return { currency0: d.token0, currency1: d.token1, fee: d.fee, tickSpacing: d.tickSpacing, hooks: d.hook }
}
