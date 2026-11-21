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
    hook: '0xB1697325daA6cc13Ac615d1Dbfc4919fd8f71f81',
    vault: '0xBeBc79EdD968d3C12ba24CeAA204174dA24dF197',
    token0: '0x2cEF51aFEF3DCEbBb14f1a19Ab0a5d8416bEa67f',
    token1: '0xC810A6Ee786c4afC611cb09a10D751c9b0943714',
    poolId: '0xfacff2b2db4bec4521fae499c8d5122db43721d588371b74c8fb70e72e74251b',
    fee: 500,
    tickSpacing: 10,
    swapRouter: '0x17F0648dECb48b3ACc509211c8C1e5f72De788b1',
    quoter: '0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472',
    stateView: '0xc199f1072a74d4e905aba1a84d9a45e2546b6222',
    deployBlock: 68412949n,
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
