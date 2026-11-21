import { create7702KernelAccount, create7702KernelAccountClient } from '@zerodev/ecdsa-validator'
import { createZeroDevPaymasterClient } from '@zerodev/sdk'
import { createPublicClient, type Hex, http } from 'viem'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { chain, rpcUrl } from './wagmi.ts'
import { ENTRY_POINT, KERNEL_ADDRESSES, KERNEL_VERSION, zerodevRpc } from './zerodev.ts'

const KEY = 'net-hook:demo-key'

/** Demo only: the account key lives in localStorage. */
export function getOrCreatePrivateKey(): Hex {
  try {
    const stored = localStorage.getItem(KEY)
    if (stored) return stored as Hex
  } catch {}
  const key = generatePrivateKey()
  try {
    localStorage.setItem(KEY, key)
  } catch {}
  return key
}

export function clearPrivateKey() {
  try {
    localStorage.removeItem(KEY)
  } catch {}
}

/** The EOA of `privateKey`, delegated to Kernel v3.3 via EIP-7702, with ZeroDev bundler and paymaster. */
export async function createSmartAccountClient(privateKey: Hex) {
  const rpc = zerodevRpc(chain.id)
  const publicClient = createPublicClient({ chain, transport: http(rpcUrl) })
  const account = await create7702KernelAccount(publicClient, {
    signer: privateKeyToAccount(privateKey),
    entryPoint: ENTRY_POINT,
    kernelVersion: KERNEL_VERSION,
    accountImplementationAddress: KERNEL_ADDRESSES.accountImplementationAddress,
  })
  return create7702KernelAccountClient({
    account,
    chain,
    bundlerTransport: http(rpc),
    paymaster: createZeroDevPaymasterClient({ chain, transport: http(rpc) }),
    client: publicClient,
  })
}

export type SmartAccountClient = Awaited<ReturnType<typeof createSmartAccountClient>>
