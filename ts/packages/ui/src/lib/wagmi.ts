import { unichainSepolia } from 'viem/chains'
import { createConfig, http } from 'wagmi'

export const chain = unichainSepolia

export const rpcUrl = import.meta.env.VITE_RPC_URL || 'https://sepolia.unichain.org'

/** Reads only; writes go through the 7702 smart account (see account.tsx). */
export const config = createConfig({
  chains: [chain],
  connectors: [],
  transports: { [chain.id]: http(rpcUrl) },
})

declare module 'wagmi' {
  interface Register {
    config: typeof config
  }
}

export const explorer = chain.blockExplorers?.default.url ?? 'https://sepolia.uniscan.xyz'
