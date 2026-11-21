import { createTestClient, http, publicActions, walletActions } from 'viem'
import { unichainSepolia } from 'viem/chains'
import { netActions } from '../src/index.ts'
import { FORK_PORT } from './setup.ts'

export const client = createTestClient({
  mode: 'anvil',
  chain: unichainSepolia,
  transport: http(`http://127.0.0.1:${FORK_PORT}`),
})
  .extend(publicActions)
  .extend(walletActions)
  .extend(netActions())
