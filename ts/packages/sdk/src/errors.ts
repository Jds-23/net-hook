import { BaseError, ContractFunctionRevertedError } from 'viem'

/** A readable message for a decoded `NetVault` revert, else `undefined`. */
export function vaultErrorMessage(err: unknown): string | undefined {
  if (!(err instanceof BaseError)) return undefined
  const revert = err.walk((e) => e instanceof ContractFunctionRevertedError)
  if (!(revert instanceof ContractFunctionRevertedError) || !revert.data) return undefined
  const { errorName, args = [] } = revert.data
  switch (errorName) {
    case 'Drift':
      return 'Drift: the live price is more than MAX_DRIFT_BPS from the meter price P̂. Wait for the meter window to close, or use emergency-withdraw.'
    case 'RebalCostTooHigh':
      return `RebalCostTooHigh: the rebalance swap costs ${args[0]}, above MAX_REBAL_COST_BPS of the vault value ${args[1]} (token1 at P̂)`
    case 'RebalCapTooHigh':
      return `RebalCapTooHigh: MAX_REBAL_COST_BPS ${args[0]} is above the 1000 bps limit`
    case 'DriftCapTooHigh':
      return 'DriftCapTooHigh: MAX_DRIFT_BPS is above the 1000 bps limit'
    case 'RebalTooSoon':
      return `RebalTooSoon: within MIN_REBAL_INTERVAL of the last rebalance; next allowed at ${args[0]} (unix s)`
    case 'RebalWindowCapHit':
      return `RebalWindowCapHit: this window's rebalance costs would reach ${args[0]} bps, above MAX_REBAL_WINDOW_BPS ${args[1]}`
    case 'RebalWindowBad':
      return 'RebalWindowBad: REBAL_WINDOW must be > 0 and MAX_REBAL_WINDOW_BPS between MAX_REBAL_COST_BPS and 1000'
    case 'NotCurator':
      return 'NotCurator: only the vault curator can rebalance'
    case 'Slippage':
      return 'Slippage: fewer shares than minShares'
    case 'InsufficientShares':
      return 'InsufficientShares: more shares than the LP holds'
    default:
      return undefined
  }
}
