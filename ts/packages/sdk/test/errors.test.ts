import { ContractFunctionRevertedError, encodeErrorResult } from 'viem'
import { expect, test } from 'vitest'
import { netVaultAbi, vaultErrorMessage } from '../src/index.ts'

const revert = (errorName: 'RebalTooSoon' | 'RebalWindowCapHit', args: readonly bigint[]) =>
  new ContractFunctionRevertedError({
    abi: netVaultAbi,
    functionName: 'rebalance',
    // biome-ignore lint/suspicious/noExplicitAny: the error's args are typed per name
    data: encodeErrorResult({ abi: netVaultAbi, errorName, args } as any),
  })

test('rebalance guard reverts read as messages', () => {
  expect(vaultErrorMessage(revert('RebalTooSoon', [1_700_003_723n]))).toMatch(/^RebalTooSoon: .* 1700003723/)
  expect(vaultErrorMessage(revert('RebalWindowCapHit', [216n, 200n]))).toMatch(
    /^RebalWindowCapHit: .* 216 bps, above MAX_REBAL_WINDOW_BPS 200/,
  )
})
