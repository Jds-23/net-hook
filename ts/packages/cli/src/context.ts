import { getDeployment, netActions, netWalletActions } from '@net-hook/sdk'
import { type Address, createPublicClient, createWalletClient, http, isAddress } from 'viem'
import { unichainSepolia } from 'viem/chains'
import { z } from 'zod'
import { resolveSigner, type SignerSource } from './signer.ts'

export const address = z
  .string()
  .refine(isAddress, 'expected an address')
  .transform((a) => a as Address)

export const globals = z.object({
  rpcUrl: z.string().optional().describe('JSON-RPC URL (default: Unichain Sepolia public RPC)'),
  hook: address.optional().describe('NetHook address override'),
  vault: address.optional().describe('NetVault address override'),
  privateKey: z.string().optional().describe('Signer private key (else PRIVATE_KEY env)'),
  account: z.string().optional().describe('Foundry keystore name in ~/.foundry/keystores'),
  raw: z.boolean().optional().describe('Print raw integers instead of decimals'),
})

export const signerEnv = z.object({
  PRIVATE_KEY: z.string().optional().describe('Signer private key'),
  ETH_PASSWORD: z.string().optional().describe('Keystore password'),
})

export type Globals = z.output<typeof globals>

export function net(g: Globals) {
  const d = getDeployment(unichainSepolia.id)
  const transport = http(g.rpcUrl, { timeout: 120_000 })
  const client = createPublicClient({ chain: unichainSepolia, transport }).extend(netActions())
  const addrs = { ...d, hook: g.hook ?? d.hook, vault: g.vault ?? d.vault }
  const fmt = { raw: g.raw ?? false }
  const wallet = async (env: SignerSource['env']) => {
    const account = await resolveSigner({ privateKey: g.privateKey, account: g.account, env })
    return createWalletClient({ chain: unichainSepolia, transport, account }).extend(netWalletActions())
  }
  return { client, addrs, fmt, wallet }
}
