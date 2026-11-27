import type { Address, Hex } from 'viem'
import { unichainSepolia } from 'viem/chains'

export type Deployment = {
  chainId: number
  poolManager: Address
  hook: Address
  vault: Address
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
    hook: '0x196cC4B275F7D9778C504C5c815C1Da3aC231F81',
    vault: '0x76057C0a2D75c43B5e1Ee1A9B08e685126C593cF',
    token0: '0x12546E8fAc640881f5E1bA783Dc0f46b69541D76',
    token1: '0xFaAfD49aDE444981A23052b428e14fFe3e986328',
    poolId: '0x178c7ee7946ac68474d70342eeb592aa8b9d09c3e668c059c1356dbf04f64c02',
    fee: 500,
    tickSpacing: 10,
    swapRouter: '0x7d7AC71d302c291C1b9c64f6156Ef87560911375',
    quoter: '0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472',
    stateView: '0xc199f1072a74d4e905aba1a84d9a45e2546b6222',
    deployBlock: 68496985n,
  },
} as const satisfies Record<number, Deployment>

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
