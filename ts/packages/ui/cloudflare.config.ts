import { bindings, defineConfig } from 'cf/config'
import * as entrypoint from './worker/index.ts' with { type: 'cf-worker' }

const ALLOWED_ORIGINS = 'https://net-hook-demo.joydeepsingha68.workers.dev'

export default defineConfig({
  worker: {
    name: 'net-hook-demo',
    entrypoint,
    compatibilityDate: '2026-11-29',
    workersDev: true,
    observability: { enabled: true },
    assets: {
      notFoundHandling: 'single-page-application',
      runWorkerFirst: ['/api/*'],
    },
    env: {
      ZERODEV_PROJECT_IDS: bindings.secret(),
      ALLOWED_ORIGINS: bindings.text(ALLOWED_ORIGINS),
      RATE_LIMITER: bindings.rateLimit({ namespace: '1301', simple: { limit: 300, period: 60 } }),
    },
  },
})
