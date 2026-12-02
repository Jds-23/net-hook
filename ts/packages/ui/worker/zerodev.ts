type JsonRpcRequest = { id?: unknown; method?: unknown }

type Attempt = { status: number; contentType: string; text: string; json: unknown }

const SPONSOR_ERROR = /quota|limit|policy|sponsor|insufficient|exceed|rejected/i
const LOOKUP_METHODS = new Set(['eth_getUserOperationReceipt', 'eth_getUserOperationByHash'])
const UPSTREAM_URL = /https?:\/\/[^\s"'\\]*zerodev\.app[^\s"'\\]*/gi

/** Chain ids the proxy forwards. */
export const SUPPORTED_CHAIN_IDS: ReadonlySet<string> = new Set(['1301'])

/** 32-bit FNV-1a hash of a string's UTF-16 code units. */
export function fnv1a32(input: string): number {
  let hash = 0x811c9dc5
  for (let i = 0; i < input.length; i++) {
    hash ^= input.charCodeAt(i)
    hash = Math.imul(hash, 0x01000193) >>> 0
  }
  return hash
}

/** Splits the comma-separated `ZERODEV_PROJECT_IDS` secret. */
export function parseProjectIds(raw: string | undefined): string[] {
  return (raw ?? '')
    .split(',')
    .map((id) => id.trim())
    .filter(Boolean)
}

/** Index of the project id a smart account sticks to. */
export function stickyIndex(address: string, count: number): number {
  return fnv1a32(address.toLowerCase()) % count
}

/** JSON-RPC style error response that carries no upstream detail. */
export function rpcError(status: number, message: string, headers: Record<string, string> = {}): Response {
  return Response.json(
    { jsonrpc: '2.0', id: null, error: { code: -32000, message } },
    { status, headers: { ...headers, 'cache-control': 'no-store' } },
  )
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function isSponsorMethod(req: JsonRpcRequest): boolean {
  return typeof req.method === 'string' && (req.method.startsWith('pm_') || req.method.startsWith('zd_'))
}

function isLookupMethod(req: JsonRpcRequest): boolean {
  return typeof req.method === 'string' && LOOKUP_METHODS.has(req.method)
}

function hasSponsorError(response: unknown): boolean {
  if (!isObject(response) || !isObject(response.error)) return false
  const message = response.error.message
  return typeof message === 'string' && SPONSOR_ERROR.test(message)
}

function isNullResult(response: unknown): boolean {
  return isObject(response) && 'result' in response && response.result === null && !response.error
}

function parseJson(text: string): unknown {
  try {
    return JSON.parse(text)
  } catch {
    return undefined
  }
}

async function attempt(id: string, chainId: string, payload: string): Promise<Attempt | null> {
  try {
    const res = await fetch(`https://rpc.zerodev.app/api/v3/${id}/chain/${chainId}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: payload,
    })
    const text = await res.text()
    return {
      status: res.status,
      contentType: res.headers.get('content-type') ?? 'application/json',
      text,
      json: parseJson(text),
    }
  } catch {
    return null
  }
}

function shouldFailover(answer: Attempt | null, requests: JsonRpcRequest[]): boolean {
  if (!answer) return true
  if (answer.status === 429 || answer.status >= 500) return true
  const sponsorIds = requests.filter(isSponsorMethod).map((r) => r.id)
  if (sponsorIds.length === 0) return false
  const responses = Array.isArray(answer.json) ? answer.json : [answer.json]
  return responses.some(
    (r) => hasSponsorError(r) && (requests.length === 1 || (isObject(r) && sponsorIds.includes(r.id))),
  )
}

async function firstNonNull(ids: string[], chainId: string, payload: string): Promise<Attempt | null> {
  if (ids.length === 0) return null
  try {
    return await Promise.any(
      ids.map(async (id) => {
        const answer = await attempt(id, chainId, payload)
        if (answer?.status !== 200 || !isObject(answer.json) || answer.json.result == null) {
          throw new Error('miss')
        }
        return answer
      }),
    )
  } catch {
    return null
  }
}

function scrub(text: string, ids: string[]): string {
  let out = text.replace(UPSTREAM_URL, '[upstream]')
  for (const id of [...ids].sort((a, b) => b.length - a.length)) out = out.replaceAll(id, '[redacted]')
  return out
}

/**
 * Forwards a JSON-RPC body to ZeroDev using the account's sticky project id, failing over to the
 * next ids on HTTP 429/5xx, network errors, or sponsorship errors on `pm_`/`zd_` methods.
 *
 * Batches are forwarded whole: if any element triggers failover, the entire batch is retried on the
 * next id, so every element of one batch is always answered by the same project. After the batch is
 * answered, `eth_getUserOperationReceipt`/`eth_getUserOperationByHash` elements that came back
 * `null` are re-queried one by one on the other ids and patched in when found.
 */
export async function proxyZerodev(opts: {
  ids: string[]
  chainId: string
  address: string
  body: unknown
}): Promise<Response> {
  const { ids, chainId, address, body } = opts
  const requests = (Array.isArray(body) ? body : [body]) as JsonRpcRequest[]
  const payload = JSON.stringify(body)
  const start = stickyIndex(address, ids.length)

  let answer: Attempt | null = null
  let answeredBy = -1
  for (let k = 0; k < ids.length; k++) {
    const index = (start + k) % ids.length
    const current = await attempt(ids[index] as string, chainId, payload)
    if (current) {
      answer = current
      answeredBy = index
    }
    if (!shouldFailover(current, requests)) break
  }
  if (!answer) return rpcError(502, 'upstream unavailable')

  const others = ids.filter((_, i) => i !== answeredBy)
  if (answer.status === 200 && others.length > 0) {
    if (!Array.isArray(body)) {
      if (isLookupMethod(body as JsonRpcRequest) && isNullResult(answer.json)) {
        answer = (await firstNonNull(others, chainId, payload)) ?? answer
      }
    } else if (Array.isArray(answer.json)) {
      const patched = await Promise.all(
        answer.json.map(async (element: unknown) => {
          if (!isNullResult(element)) return element
          const req = requests.find((r) => isObject(element) && r.id === element.id && isLookupMethod(r))
          if (!req) return element
          const found = await firstNonNull(others, chainId, JSON.stringify(req))
          return found ? found.json : element
        }),
      )
      answer = { ...answer, text: JSON.stringify(patched) }
    }
  }

  return new Response(scrub(answer.text, ids), {
    status: answer.status,
    headers: { 'content-type': answer.contentType, 'cache-control': 'no-store' },
  })
}
