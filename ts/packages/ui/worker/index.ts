import type { WorkerEnv } from './env.ts'
import { handleRequest } from './handler.ts'

export default {
  fetch: (request, env) => handleRequest(request, env),
} satisfies ExportedHandler<WorkerEnv>
