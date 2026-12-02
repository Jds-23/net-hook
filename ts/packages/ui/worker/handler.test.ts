import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { WorkerEnv } from './env.ts'
import { handleRequest } from './handler.ts'
import { fnv1a32, stickyIndex } from './zerodev.ts'

const IDS = ['id-aaaa-1111', 'id-bbbb-2222', 'id-cccc-3333']
const ORIGIN = 'https://net-hook-demo.example.workers.dev'
const ADDRESS = '0x1111111111111111111111111111111111111111'

type Handler = (id: string, body: unknown) => Response | Promise<Response>

let fetchMock: ReturnType<typeof vi.fn>
let limiter: { limit: ReturnType<typeof vi.fn> }

function env(): WorkerEnv {
  return {
    ZERODEV_PROJECT_IDS: ` ${IDS.join(' , ')} ,`,
    ALLOWED_ORIGINS: `https://other.example, ${ORIGIN}`,
    RATE_LIMITER: limiter as unknown as RateLimit,
  }
}

function upstream(handler: Handler) {
  fetchMock.mockImplementation(async (input: string, init: RequestInit) => {
    const id = /\/api\/v3\/([^/]+)\/chain\//.exec(input)?.[1] ?? ''
    return handler(id, JSON.parse(String(init.body)))
  })
}

function calledIds(): string[] {
  return fetchMock.mock.calls.map(([url]) => /\/api\/v3\/([^/]+)\//.exec(String(url))?.[1] ?? '')
}

function rpc(body: unknown, opts: { origin?: string | null; path?: string; address?: string } = {}) {
  const headers: Record<string, string> = {
    'content-type': 'application/json',
    'cf-connecting-ip': '1.2.3.4',
  }
  const origin = opts.origin === undefined ? ORIGIN : opts.origin
  if (origin) headers.origin = origin
  const path = opts.path ?? '/api/zerodev/1301'
  const address = opts.address ?? ADDRESS
  return handleRequest(
    new Request(`https://net-hook-demo.example.workers.dev${path}?a=${address}`, {
      method: 'POST',
      headers,
      body: JSON.stringify(body),
    }),
    env(),
  )
}

const ok = (id: unknown, result: unknown) => Response.json({ jsonrpc: '2.0', id, result })
const fail = (id: unknown, message: string) =>
  Response.json({ jsonrpc: '2.0', id, error: { code: -32500, message } })

const sticky = stickyIndex(ADDRESS, IDS.length)
const order = [0, 1, 2].map((k) => IDS[(sticky + k) % IDS.length])

beforeEach(() => {
  fetchMock = vi.fn()
  vi.stubGlobal('fetch', fetchMock)
  limiter = { limit: vi.fn(async () => ({ success: true })) }
})

afterEach(() => vi.unstubAllGlobals())

describe('origin check', () => {
  it('rejects a missing origin', async () => {
    const res = await rpc({ id: 1, method: 'eth_chainId' }, { origin: null })
    expect(res.status).toBe(403)
    expect(res.headers.get('access-control-allow-origin')).toBeNull()
  })

  it('rejects an unknown origin', async () => {
    expect((await rpc({ id: 1, method: 'eth_chainId' }, { origin: 'https://evil.example' })).status).toBe(403)
    expect((await rpc({ id: 1, method: 'eth_chainId' }, { origin: 'http://localhost.evil' })).status).toBe(
      403,
    )
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('answers preflight for allowed and local origins', async () => {
    for (const origin of [ORIGIN, 'http://localhost:5173', 'http://127.0.0.1:4173']) {
      const res = await handleRequest(
        new Request('https://x/api/zerodev/1301', { method: 'OPTIONS', headers: { origin } }),
        env(),
      )
      expect(res.status).toBe(204)
      expect(res.headers.get('access-control-allow-origin')).toBe(origin)
    }
  })

  it('returns 429 when the limiter refuses', async () => {
    limiter.limit.mockResolvedValueOnce({ success: false })
    const res = await rpc({ id: 1, method: 'eth_chainId' })
    expect(res.status).toBe(429)
    expect(limiter.limit).toHaveBeenCalledWith({ key: '1.2.3.4' })
  })
})

describe('validation', () => {
  it('rejects unsupported chains', async () => {
    expect((await rpc({ id: 1, method: 'eth_chainId' }, { path: '/api/zerodev/1' })).status).toBe(400)
  })

  it('rejects malformed addresses', async () => {
    for (const address of ['0x123', 'abc', `${ADDRESS}00`, '0xZZ11111111111111111111111111111111111111']) {
      expect((await rpc({ id: 1, method: 'eth_chainId' }, { address })).status).toBe(400)
    }
    expect(fetchMock).not.toHaveBeenCalled()
  })
})

describe('sticky selection', () => {
  it('is deterministic and case-insensitive', () => {
    expect(fnv1a32('')).toBe(0x811c9dc5)
    expect(fnv1a32('a')).toBe(0xe40c292c)
    const mixed = '0xAbCdEf0000000000000000000000000000000001'
    expect(stickyIndex(mixed, 7)).toBe(stickyIndex(mixed.toLowerCase(), 7))
  })

  it('sends the request to the sticky id first', async () => {
    upstream((_, body) => ok((body as { id: number }).id, '0x515'))
    const res = await rpc({ jsonrpc: '2.0', id: 1, method: 'eth_chainId' })
    expect(res.status).toBe(200)
    expect(calledIds()).toEqual([order[0]])
  })
})

describe('failover', () => {
  it('moves to the next id on HTTP 500', async () => {
    upstream((id) => (id === order[0] ? new Response('boom', { status: 500 }) : ok(1, '0x515')))
    const res = await rpc({ jsonrpc: '2.0', id: 1, method: 'eth_chainId' })
    expect(await res.json()).toMatchObject({ result: '0x515' })
    expect(calledIds()).toEqual([order[0], order[1]])
  })

  it('moves to the next id on a pm_ quota error', async () => {
    upstream((id) =>
      id === order[2] ? ok(1, { paymasterAndData: '0x' }) : fail(1, 'Sponsorship quota exceeded'),
    )
    const res = await rpc({ jsonrpc: '2.0', id: 1, method: 'pm_sponsorUserOperation' })
    expect(await res.json()).toMatchObject({ result: { paymasterAndData: '0x' } })
    expect(calledIds()).toEqual(order)
  })

  it('does not fail over on errors from non-sponsor methods', async () => {
    upstream(() => fail(1, 'gas limit exceeded'))
    await rpc({ jsonrpc: '2.0', id: 1, method: 'eth_estimateUserOperationGas' })
    expect(calledIds()).toEqual([order[0]])
  })

  it('returns a generic error when every upstream throws', async () => {
    fetchMock.mockRejectedValue(new Error(`connect failed https://rpc.zerodev.app/api/v3/${IDS[0]}`))
    const res = await rpc({ jsonrpc: '2.0', id: 1, method: 'eth_chainId' })
    expect(res.status).toBe(502)
    expect(await res.text()).not.toContain('zerodev')
    expect(calledIds()).toHaveLength(IDS.length)
  })
})

describe('user operation lookups', () => {
  it('fans out to other ids when the sticky id returns null', async () => {
    upstream((id) => ok(7, id === order[2] ? { success: true } : null))
    const res = await rpc({ jsonrpc: '2.0', id: 7, method: 'eth_getUserOperationReceipt', params: ['0xabc'] })
    expect(await res.json()).toMatchObject({ result: { success: true } })
    expect(calledIds().sort()).toEqual([...IDS].sort())
  })

  it('returns null when no id knows the operation', async () => {
    upstream(() => ok(7, null))
    const res = await rpc({ jsonrpc: '2.0', id: 7, method: 'eth_getUserOperationByHash', params: ['0xabc'] })
    expect(await res.json()).toMatchObject({ result: null })
  })

  it('patches null lookups inside a batch', async () => {
    upstream((id, body) => {
      if (Array.isArray(body))
        return Response.json([
          { jsonrpc: '2.0', id: 1, result: '0x515' },
          { jsonrpc: '2.0', id: 2, result: null },
        ])
      return ok(2, id === order[1] ? { found: true } : null)
    })
    const res = await rpc([
      { jsonrpc: '2.0', id: 1, method: 'eth_chainId' },
      { jsonrpc: '2.0', id: 2, method: 'eth_getUserOperationReceipt', params: ['0xabc'] },
    ])
    expect(await res.json()).toEqual([
      { jsonrpc: '2.0', id: 1, result: '0x515' },
      { jsonrpc: '2.0', id: 2, result: { found: true } },
    ])
  })
})

describe('secrecy', () => {
  it('scrubs project ids and upstream urls from bodies and drops upstream headers', async () => {
    upstream((id) =>
      Response.json(
        {
          jsonrpc: '2.0',
          id: 1,
          error: {
            code: -1,
            message: `bad project ${id} at https://rpc.zerodev.app/api/v3/${id}/chain/1301`,
          },
        },
        { status: 400, headers: { 'x-project-id': id, 'set-cookie': 'a=b' } },
      ),
    )
    const res = await rpc({ jsonrpc: '2.0', id: 1, method: 'eth_chainId' })
    const text = await res.text()
    for (const id of IDS) expect(text).not.toContain(id)
    expect(text).not.toContain('zerodev.app')
    expect(res.headers.get('x-project-id')).toBeNull()
    expect(res.headers.get('set-cookie')).toBeNull()
    expect(res.headers.get('content-type')).toContain('application/json')
    expect(res.headers.get('access-control-allow-origin')).toBe(ORIGIN)
  })
})
