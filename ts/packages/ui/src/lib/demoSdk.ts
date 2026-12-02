import {
  type Call,
  MAX_SQRT_PRICE,
  MIN_SQRT_PRICE,
  netVaultAbi,
  netVaultFactoryAbi,
  type PoolKey,
  poolSwapTestAbi,
} from '@net-hook/sdk'
import {
  type Address,
  encodeAbiParameters,
  encodeFunctionData,
  type Hex,
  keccak256,
  type Log,
  parseAbi,
  parseEventLogs,
  zeroAddress,
  zeroHash,
} from 'viem'

export * from '@net-hook/sdk'

/** Temporary stand-in for the SDK's demo exports; delete this file and import from '@net-hook/sdk'. */
export const demoDeployment = {
  poolManager: '0x00B036B58a818B1BC34d502D3fE730Db729e62AC',
  hook: '0xfAbB22D16e426bD5eD882f9eFA9F00EF15a29f80',
  vaultFactory: '0x0A97FfFd978478af76CcE3Ecd512653101AC047b',
  lpRouter: '0x4B19b8933D13710F36E058b656862776a450186B',
  swapRouter: '0x7d7AC71d302c291C1b9c64f6156Ef87560911375',
  stateView: '0xc199f1072a74d4e905aba1a84d9a45e2546b6222',
  quoter: '0x56dcd40a3f2d466f48e7f48bdbe5cc9b92ae4472',
  demoPoolFactory: zeroAddress as Address,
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
} as const

const demoPoolFactoryAbi = parseAbi([
  'function createPairAndPool(string name, address hook, address lp, address curator) returns (address token0, address token1, bytes32 poolId)',
  'event PairCreated(address indexed token0, address indexed token1, bytes32 indexed poolId, string name)',
])

const lpRouterAbi = parseAbi([
  'struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }',
  'struct ModifyLiquidityParams { int24 tickLower; int24 tickUpper; int256 liquidityDelta; bytes32 salt; }',
  'function modifyLiquidity(PoolKey key, ModifyLiquidityParams params, bytes hookData) payable returns (int256 delta)',
])

const FULL_RANGE = 887220

type ReceiptLike = { logs: Log[] }

export function createPairAndPoolCall({
  factory,
  name,
  hook,
  lp,
  curator,
}: {
  factory: Address
  name: string
  hook: Address
  lp: Address
  curator: Address
}): Call {
  return {
    to: factory,
    data: encodeFunctionData({
      abi: demoPoolFactoryAbi,
      functionName: 'createPairAndPool',
      args: [name, hook, lp, curator],
    }),
  }
}

export function createVaultCall({
  factory,
  key,
  curator,
  perfBps,
  tickLower,
  tickUpper,
  maxRebalCostBps,
  maxDriftBps,
  salt,
}: {
  factory: Address
  key: PoolKey
  curator: Address
  perfBps: number
  tickLower: number
  tickUpper: number
  maxRebalCostBps: number
  maxDriftBps: number
  salt: Hex
}): Call {
  return {
    to: factory,
    data: encodeFunctionData({
      abi: netVaultFactoryAbi,
      functionName: 'createVault',
      args: [key, curator, perfBps, tickLower, tickUpper, maxRebalCostBps, maxDriftBps, salt],
    }),
  }
}

export function rebalanceCall({
  vault,
  tickLower,
  tickUpper,
}: {
  vault: Address
  tickLower: number
  tickUpper: number
}): Call {
  return {
    to: vault,
    data: encodeFunctionData({
      abi: netVaultAbi,
      functionName: 'rebalance',
      args: [tickLower, tickUpper, { zeroForOne: true, amountSpecified: 0n, sqrtPriceLimitX96: 0n }],
    }),
  }
}

export function pokeCall({ router, key }: { router: Address; key: PoolKey }): Call {
  return {
    to: router,
    data: encodeFunctionData({
      abi: lpRouterAbi,
      functionName: 'modifyLiquidity',
      args: [
        key,
        { tickLower: -FULL_RANGE, tickUpper: FULL_RANGE, liquidityDelta: 0n, salt: zeroHash },
        '0x',
      ],
    }),
  }
}

/** Swap through `PoolSwapTest` without an approval: exact-in with `amountIn`, exact-out with `amountOut`. */
export function swapCall({
  router,
  key,
  zeroForOne,
  amountIn,
  amountOut,
}: {
  router: Address
  key: PoolKey
  zeroForOne: boolean
  amountIn?: bigint
  amountOut?: bigint
}): Call {
  const amountSpecified = amountOut !== undefined ? amountOut : -(amountIn ?? 0n)
  return {
    to: router,
    data: encodeFunctionData({
      abi: poolSwapTestAbi,
      functionName: 'swap',
      args: [
        key,
        {
          zeroForOne,
          amountSpecified,
          sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE + 1n : MAX_SQRT_PRICE - 1n,
        },
        { takeClaims: false, settleUsingBurn: false },
        '0x',
      ],
    }),
  }
}

export function demoPoolKey(token0: Address, token1: Address): PoolKey {
  const [currency0, currency1] = BigInt(token0) < BigInt(token1) ? [token0, token1] : [token1, token0]
  return {
    currency0,
    currency1,
    fee: demoDeployment.fee,
    tickSpacing: demoDeployment.tickSpacing,
    hooks: demoDeployment.hook,
  }
}

export function poolIdOf(key: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: 'address' }, { type: 'address' }, { type: 'uint24' }, { type: 'int24' }, { type: 'address' }],
      [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
    ),
  )
}

export function parsePairCreated(receipt: ReceiptLike) {
  const [log] = parseEventLogs({ abi: demoPoolFactoryAbi, eventName: 'PairCreated', logs: receipt.logs })
  if (!log) throw new Error('no PairCreated event in the receipt')
  const { token0, token1, poolId, name } = log.args
  return { token0, token1, poolId, name }
}

export function parseVaultCreated(receipt: ReceiptLike) {
  const [log] = parseEventLogs({ abi: netVaultFactoryAbi, eventName: 'VaultCreated', logs: receipt.logs })
  if (!log) throw new Error('no VaultCreated event in the receipt')
  return { vault: log.args.vault, accountant: log.args.accountant }
}

export function parseWithdraw(receipt: ReceiptLike) {
  const logs = parseEventLogs({ abi: netVaultAbi, logs: receipt.logs })
  const withdrawn = logs.find((l) => l.eventName === 'Withdrawn')
  const exit = logs.find((l) => l.eventName === 'ExitFee')
  if (withdrawn?.eventName !== 'Withdrawn') throw new Error('no Withdrawn event in the receipt')
  const fee = exit?.eventName === 'ExitFee' ? exit.args : undefined
  return {
    out0: withdrawn.args.amount0,
    out1: withdrawn.args.amount1,
    fee0: fee?.fee0 ?? 0n,
    fee1: fee?.fee1 ?? 0n,
    excess: fee?.excess ?? 0n,
    hodlPnl: fee?.hodlPnl ?? 0n,
  }
}
