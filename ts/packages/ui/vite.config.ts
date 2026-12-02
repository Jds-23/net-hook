import { fileURLToPath } from 'node:url'
import { cloudflare } from '@cloudflare/vite-plugin'
import tailwindcss from '@tailwindcss/vite'
import { tanstackRouter } from '@tanstack/router-plugin/vite'
import react from '@vitejs/plugin-react'
import { defineConfig, loadEnv } from 'vite'

export default defineConfig(({ command, mode }) => {
  if (
    command === 'build' &&
    mode === 'production' &&
    loadEnv(mode, fileURLToPath(new URL('.', import.meta.url)), 'VITE_').VITE_ZERODEV_PROJECT_ID
  ) {
    throw new Error(
      'VITE_ZERODEV_PROJECT_ID is set for a production build and would be embedded in the public JS. ' +
        'Keep it only in packages/ui/.env.development.local (dev only) and unset it in the shell; ' +
        'the deployed Worker holds the project IDs as the ZERODEV_PROJECT_IDS secret.',
    )
  }
  return {
    plugins: [
      tanstackRouter({ target: 'react', autoCodeSplitting: true }),
      react(),
      tailwindcss(),
      cloudflare(),
    ],
    resolve: { alias: { '@': fileURLToPath(new URL('./src', import.meta.url)) } },
  }
})
