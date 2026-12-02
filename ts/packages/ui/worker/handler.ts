import { corsHeaders, isAllowedOrigin } from './cors.ts'
import type { WorkerEnv } from './env.ts'
import { parseProjectIds, proxyZerodev, rpcError, SUPPORTED_CHAIN_IDS } from './zerodev.ts'

const ROUTE = /^\/api\/zerodev\/([^/]+)\/?$/
const ADDRESS = /^0x[0-9a-fA-F]{40}$/
const MAX_BODY_BYTES = 256 * 1024

function parseBody(text: string): unknown {
  if (text.length > MAX_BODY_BYTES) return undefined
  try {
    const body: unknown = JSON.parse(text)
    const isRpc = (v: unknown) => typeof v === 'object' && v !== null && !Array.isArray(v)
    if (Array.isArray(body)) return body.length > 0 && body.every(isRpc) ? body : undefined
    return isRpc(body) ? body : undefined
  } catch {
    return undefined
  }
}

/** Handles `/api/*` requests; everything else is served by static assets before reaching the Worker. */
export async function handleRequest(request: Request, env: WorkerEnv): Promise<Response> {
  const url = new URL(request.url)
  const route = ROUTE.exec(url.pathname)
  if (!route) return rpcError(404, 'not found')

  const origin = request.headers.get('origin')
  if (!isAllowedOrigin(origin, env.ALLOWED_ORIGINS)) return rpcError(403, 'origin not allowed')
  const cors = corsHeaders(origin)

  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: cors })
  if (request.method !== 'POST')
    return rpcError(405, 'method not allowed', { ...cors, allow: 'POST, OPTIONS' })

  const ip = request.headers.get('cf-connecting-ip') ?? 'unknown'
  const { success } = await env.RATE_LIMITER.limit({ key: ip })
  if (!success) return rpcError(429, 'rate limited', cors)

  const chainId = route[1] as string
  if (!SUPPORTED_CHAIN_IDS.has(chainId)) return rpcError(400, 'unsupported chain', cors)
  const address = url.searchParams.get('a')
  if (!address || !ADDRESS.test(address)) return rpcError(400, 'invalid account address', cors)

  const body = parseBody(await request.text())
  if (body === undefined) return rpcError(400, 'invalid JSON-RPC body', cors)

  const ids = parseProjectIds(env.ZERODEV_PROJECT_IDS)
  if (ids.length === 0) return rpcError(503, 'proxy not configured', cors)

  const res = await proxyZerodev({ ids, chainId, address, body })
  for (const [k, v] of Object.entries(cors)) res.headers.set(k, v)
  return res
}
