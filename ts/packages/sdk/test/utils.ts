import { type Address, createTestClient, createWalletClient, http, publicActions, walletActions } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'
import { unichainSepolia } from 'viem/chains'
import { netActions, netWalletActions } from '../src/index.ts'
import { FORK_PORT } from './setup.ts'

const transport = http(`http://127.0.0.1:${FORK_PORT}`, { timeout: 120_000 })

export const client = createTestClient({ mode: 'anvil', chain: unichainSepolia, transport })
  .extend(publicActions)
  .extend(walletActions)
  .extend(netActions())

export const lp = createWalletClient({
  chain: unichainSepolia,
  transport,
  account: privateKeyToAccount('0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80'),
}).extend(netWalletActions())

export async function impersonate(address: Address) {
  await client.impersonateAccount({ address })
  await client.setBalance({ address, value: 10n ** 18n })
  return createWalletClient({ chain: unichainSepolia, transport, account: address }).extend(
    netWalletActions(),
  )
}
