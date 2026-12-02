import {
  type Abi,
  type Address,
  type ContractEventName,
  isAddressEqual,
  type Log,
  parseEventLogs,
} from 'viem'
import { demoPoolFactoryAbi } from '../abis.ts'
import { netVaultAbi, netVaultFactoryAbi } from '../generated.ts'

type Receipt = { logs: Log[] }

function findEvent<const abi extends Abi, name extends ContractEventName<abi>>(
  receipt: Receipt,
  abi: abi,
  eventName: name,
  address?: Address,
) {
  const logs = parseEventLogs({ abi, eventName, logs: receipt.logs })
  const log = logs.find((l) => !address || isAddressEqual(l.address, address))
  if (!log) throw new Error(`no ${eventName} event in receipt`)
  return log
}

/** The pair and pool from a `createPairAndPool` receipt; throws without a `PairCreated` log. */
export function parsePairCreated(receipt: Receipt, factory?: Address) {
  const { token0, token1, poolId, name } = findEvent(receipt, demoPoolFactoryAbi, 'PairCreated', factory).args
  return { token0, token1, poolId, name }
}

/** The vault from a `createVault` receipt; throws without a `VaultCreated` log. */
export function parseVaultCreated(receipt: Receipt, factory?: Address) {
  const { vault, accountant, id, curator } = findEvent(
    receipt,
    netVaultFactoryAbi,
    'VaultCreated',
    factory,
  ).args
  return { vault, accountant, id, curator }
}

/** Amounts paid out and the exit fee from a vault `withdraw` receipt; throws without its logs. */
export function parseWithdraw(receipt: Receipt, vault?: Address) {
  const { shares, amount0, amount1 } = findEvent(receipt, netVaultAbi, 'Withdrawn', vault).args
  const { fee0, fee1, excess, hodlPnl } = findEvent(receipt, netVaultAbi, 'ExitFee', vault).args
  return { shares, out0: amount0, out1: amount1, fee0, fee1, excess, hodlPnl }
}
