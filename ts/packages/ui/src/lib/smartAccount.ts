import { create7702KernelAccount, create7702KernelAccountClient } from '@zerodev/ecdsa-validator'
import { createZeroDevPaymasterClient } from '@zerodev/sdk'
import { createPublicClient, type Hex, http } from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { chain, rpcUrl } from './wagmi.ts'
import { ENTRY_POINT, KERNEL_ADDRESSES, KERNEL_VERSION, zerodevRpc } from './zerodev.ts'

/** localStorage key of the LP account. */
export const LP_KEY = 'net-hook:demo-key'
/** localStorage key of the curator (and trader) account. */
export const CURATOR_KEY = 'net-hook:curator-key'

/** Demo only: the account key lives in localStorage under `storageKey`. */
export function getOrCreatePrivateKey(storageKey = LP_KEY): Hex {
  try {
    const stored = localStorage.getItem(storageKey)
    if (stored) return stored as Hex
  } catch {}
  const key = generatePrivateKey()
  try {
    localStorage.setItem(storageKey, key)
  } catch {}
  return key
}

export function clearPrivateKey(storageKey = LP_KEY) {
  try {
    localStorage.removeItem(storageKey)
  } catch {}
}

/** The EOA of `privateKey`, delegated to Kernel v3.3 via EIP-7702, with ZeroDev bundler and paymaster. */
export async function createSmartAccountClient(privateKey: Hex) {
  const publicClient = createPublicClient({ chain, transport: http(rpcUrl) })
  const account = await create7702KernelAccount(publicClient, {
    signer: privateKeyToAccount(privateKey),
    entryPoint: ENTRY_POINT,
    kernelVersion: KERNEL_VERSION,
    accountImplementationAddress: KERNEL_ADDRESSES.accountImplementationAddress,
  })
  const rpc = zerodevRpc(chain.id, account.address)
  return create7702KernelAccountClient({
    account,
    chain,
    bundlerTransport: http(rpc),
    paymaster: createZeroDevPaymasterClient({ chain, transport: http(rpc) }),
    client: publicClient,
  })
}

export type SmartAccountClient = Awaited<ReturnType<typeof createSmartAccountClient>>
