import { defineConfig } from '@wagmi/cli'
import { foundry } from '@wagmi/cli/plugins'

export default defineConfig({
  out: 'src/generated.ts',
  plugins: [
    foundry({
      project: '../../..',
      include: [
        'NetHook.sol/**',
        'NetVault.sol/**',
        'NetVaultFactory.sol/**',
        'NetAccountant.sol/NetAccountant.json',
      ],
    }),
  ],
})
