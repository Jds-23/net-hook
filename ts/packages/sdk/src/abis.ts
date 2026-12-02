import { parseAbi } from 'viem'

const poolKey =
  'struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }'

/** v4-core `PoolSwapTest`. */
export const poolSwapTestAbi = parseAbi([
  poolKey,
  'struct SwapParams { bool zeroForOne; int256 amountSpecified; uint160 sqrtPriceLimitX96; }',
  'struct TestSettings { bool takeClaims; bool settleUsingBurn; }',
  'function swap(PoolKey key, SwapParams params, TestSettings testSettings, bytes hookData) payable returns (int256 delta)',
])

/** v4-core `PoolModifyLiquidityTest`. */
export const poolModifyLiquidityTestAbi = parseAbi([
  poolKey,
  'struct ModifyLiquidityParams { int24 tickLower; int24 tickUpper; int256 liquidityDelta; bytes32 salt; }',
  'function modifyLiquidity(PoolKey key, ModifyLiquidityParams params, bytes hookData) payable returns (int256 delta)',
])

/** `DemoPoolFactory`: deploys a mock token pair and initializes its pool on the demo hook. */
export const demoPoolFactoryAbi = parseAbi([
  poolKey,
  'function createPairAndPool(string name, address hook, address lp, address curator) returns (PoolKey key)',
  'event PairCreated(address indexed sender, string name, address token0, address token1, bytes32 poolId)',
  'error BadName()',
])

/** v4-periphery `V4Quoter` (exact-input single hop). */
export const v4QuoterAbi = parseAbi([
  poolKey,
  'struct QuoteExactSingleParams { PoolKey poolKey; bool zeroForOne; uint128 exactAmount; bytes hookData; }',
  'function quoteExactInputSingle(QuoteExactSingleParams params) returns (uint256 amountOut, uint256 gasEstimate)',
])

/** v4-periphery `StateView`. */
export const stateViewAbi = parseAbi([
  'function getSlot0(bytes32 poolId) view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)',
])
