import { type Address, encodeAbiParameters, type Hex, keccak256 } from 'viem'
import { unichainSepolia } from 'viem/chains'

export type Deployment = {
  chainId: number
  poolManager: Address
  hook: Address
  vault: Address
  /** `NetAccountant` of the vault (CREATE from the vault, nonce 1): per-LP accounts and exit fee. */
  accountant: Address
  /** `NetVaultFactory` that created the vault as a clone of `vaultImpl`. */
  vaultFactory: Address
  /** `NetVault` implementation the vault clones. */
  vaultImpl: Address
  /** `NetAccountant` implementation the accountant clones. */
  accountantImpl: Address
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
    hook: '0xD1B868F1B6e08617712e0E9679b57D7b97B81f80',
    vault: '0x9FF5Fa4DD2eFd4caf55f857D4d02b77ade013934',
    accountant: '0xeDB2EDE5008A7Aa5Bc3b97ed802e3a9f31DE9D7A',
    vaultFactory: '0x383A1DB80B88b5C2E70E011B47536de0fEe2630F',
    vaultImpl: '0xc603879721A78d3E2A9820bF605f440201792b61',
    accountantImpl: '0xcfE26b20271eba7a5E82e54B15e6294a3977cD43',
    token0: '0x12546E8fAc640881f5E1bA783Dc0f46b69541D76',
    token1: '0xFaAfD49aDE444981A23052b428e14fFe3e986328',
    poolId: '0x3981b8bf2934f6608a43df63d68d3f2c0db696044f45c364011d89096ee9edf7',
    fee: 500,
    tickSpacing: 10,
    swapRouter: '0x7d7AC71d302c291C1b9c64f6156Ef87560911375',
    quoter: '0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472',
    stateView: '0xc199f1072a74d4e905aba1a84d9a45e2546b6222',
    deployBlock: 69379635n,
  },
} as const satisfies Record<number, Deployment>

/**
 * Earlier Unichain Sepolia deployments, kept for reading old events only. The 2026-12-02 entry shares
 * the current hook and pool (only its vault was replaced); the older hooks carry other permission bits
 * and ABIs (per-position accounts, `ExitFeeCharged`) that the SDK ABIs do not match.
 */
export const superseded = [
  {
    date: '2026-12-02',
    hook: '0xD1B868F1B6e08617712e0E9679b57D7b97B81f80',
    vault: '0x9dea821952c621DA225D33400345f72110c4671e',
    poolId: '0x3981b8bf2934f6608a43df63d68d3f2c0db696044f45c364011d89096ee9edf7',
    deployBlock: 69364106n,
    reason: 'vault side moved to NetVaultFactory + clones; hook and pool unchanged',
  },
  {
    date: '2026-11-28',
    hook: '0x0220956e1ef24B75d55d7f29Ab37E0fd1d0d9F80',
    vault: '0x6E2B0fEDf1e6dEfBe3A5d9eF170819dc71221f4e',
    poolId: '0xec27831776b82010fc15d64e2f24341ddf6afdaa1b47b8a0d27386f336014e30',
    deployBlock: 68946994n,
    reason:
      'time parameters were constants; new hook takes them and an admin for setFeeWindow in its constructor',
  },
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

/** `DemoPoolFactory` on Unichain Sepolia; zero until deployed. */
export const DEMO_POOL_FACTORY: Address = '0xc9c229C1da46cD7117cAfAEcf3384B49b9aA7c1F'

/** Contracts and parameters of the browser demo (mirrors `script/Demo.s.sol`). */
export type DemoDeployment = {
  chainId: number
  poolManager: Address
  /** Fast demo `NetHook` (30 s windows, 60 s min hold). */
  hook: Address
  vaultFactory: Address
  /** v4 `PoolModifyLiquidityTest`. */
  lpRouter: Address
  /** v4 `PoolSwapTest`. */
  swapRouter: Address
  stateView: Address
  quoter: Address
  demoPoolFactory: Address
  fee: number
  tickSpacing: number
  perfBps: number
  range: readonly [number, number]
  rebalanceRange: readonly [number, number]
  maxRebalCostBps: number
  maxDriftBps: number
  lpAmount: bigint
  roundAmount: bigint
  rounds: number
  /** Rounds played before the curator rebalances. */
  rebalanceAfter: number
}

export const demoDeployments = {
  [unichainSepolia.id]: {
    chainId: unichainSepolia.id,
    poolManager: '0x00B036B58a818B1BC34d502D3fE730Db729e62AC',
    hook: '0xfAbB22D16e426bD5eD882f9eFA9F00EF15a29f80',
    vaultFactory: '0x0A97FfFd978478af76CcE3Ecd512653101AC047b',
    lpRouter: '0xFe49fdA2164B9715a79c2313502c328630cE1f17',
    swapRouter: '0xc222F72a2B318C668eCb00B194bF2D2d9FEb95B3',
    stateView: deployments[unichainSepolia.id].stateView,
    quoter: deployments[unichainSepolia.id].quoter,
    demoPoolFactory: DEMO_POOL_FACTORY,
    fee: 3000,
    tickSpacing: 60,
    perfBps: 2000,
    range: [-1980, 1980],
    rebalanceRange: [-960, 960],
    maxRebalCostBps: 50,
    maxDriftBps: 50,
    lpAmount: 1000n * 10n ** 18n,
    roundAmount: 150n * 10n ** 18n,
    rounds: 8,
    rebalanceAfter: 4,
  },
} as const satisfies Record<number, DemoDeployment>

/** The Unichain Sepolia demo deployment. */
export const demoDeployment: DemoDeployment = demoDeployments[unichainSepolia.id]

export function getDemoDeployment(chainId: number): DemoDeployment {
  const d = (demoDeployments as Record<number, DemoDeployment>)[chainId]
  if (!d) throw new Error(`no Net demo deployment on chain ${chainId}`)
  return d
}

/** The demo pool key of a token pair (`token0` must sort below `token1`). */
export function demoPoolKey(token0: Address, token1: Address, d: DemoDeployment = demoDeployment): PoolKey {
  return { currency0: token0, currency1: token1, fee: d.fee, tickSpacing: d.tickSpacing, hooks: d.hook }
}

/** v4 `PoolId`: keccak256 of the abi-encoded key. */
export function poolIdOf(key: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: 'address' }, { type: 'address' }, { type: 'uint24' }, { type: 'int24' }, { type: 'address' }],
      [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
    ),
  )
}
