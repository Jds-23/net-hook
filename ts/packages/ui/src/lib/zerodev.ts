import { getEntryPoint, KERNEL_V3_3, KernelVersionToAddressesMap } from '@zerodev/sdk/constants'
import type { Address } from 'viem'

const PROJECT_ID = import.meta.env.VITE_ZERODEV_PROJECT_ID as string | undefined

/**
 * ZeroDev bundler and paymaster RPC for `chainId`. With `VITE_ZERODEV_PROJECT_ID` set (local dev
 * only) it calls ZeroDev directly; otherwise it goes through the hosting Worker's same-origin
 * proxy, which holds the project IDs and is told the smart `account` address.
 */
export function zerodevRpc(chainId: number, account: Address) {
  if (PROJECT_ID) return `https://rpc.zerodev.app/api/v3/${PROJECT_ID}/chain/${chainId}`
  if (typeof location === 'undefined' || !location.origin.startsWith('http')) {
    throw new Error(
      'No ZeroDev RPC: set VITE_ZERODEV_PROJECT_ID in packages/ui/.env.development.local for local dev, or serve the UI from the Worker that proxies /api/zerodev',
    )
  }
  return `${location.origin}/api/zerodev/${chainId}?a=${account}`
}

export const KERNEL_VERSION = KERNEL_V3_3
export const KERNEL_ADDRESSES = KernelVersionToAddressesMap[KERNEL_V3_3]
export const ENTRY_POINT = getEntryPoint('0.7')
