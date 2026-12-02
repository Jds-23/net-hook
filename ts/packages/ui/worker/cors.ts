const LOCAL_DEV_ORIGIN = /^http:\/\/(localhost|127\.0\.0\.1)(:\d{1,5})?$/

/** Returns whether `origin` is in the comma-separated allowlist or is a local dev origin. */
export function isAllowedOrigin(origin: string | null, allowedOrigins: string): origin is string {
  if (!origin) return false
  if (LOCAL_DEV_ORIGIN.test(origin)) return true
  return allowedOrigins
    .split(',')
    .map((o) => o.trim())
    .filter(Boolean)
    .includes(origin)
}

/** CORS response headers for an allowed origin. */
export function corsHeaders(origin: string): Record<string, string> {
  return {
    'access-control-allow-origin': origin,
    'access-control-allow-methods': 'POST, OPTIONS',
    'access-control-allow-headers': 'content-type',
    'access-control-max-age': '86400',
    vary: 'Origin',
  }
}
