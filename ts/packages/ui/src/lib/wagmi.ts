import { unichainSepolia } from 'viem/chains'
import { createConfig, http, injected } from 'wagmi'

export const chain = unichainSepolia

export const config = createConfig({
  chains: [chain],
  connectors: [injected()],
  transports: { [chain.id]: http(import.meta.env.VITE_RPC_URL || 'https://sepolia.unichain.org') },
})

declare module 'wagmi' {
  interface Register {
    config: typeof config
  }
}

export const explorer = chain.blockExplorers?.default.url ?? 'https://sepolia.uniscan.xyz'
