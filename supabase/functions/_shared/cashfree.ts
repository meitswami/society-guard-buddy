// Cashfree Payment Gateway (hosted checkout). Keep this file free of Deno globals: src/lib/cashfree.test.ts imports it.
// Docs: https://www.cashfree.com/docs/api-reference/payments/latest/orders/create

const API_VERSION = '2025-01-01'

export type CashfreeConfig = { appId: string; secretKey: string; mode: 'sandbox' | 'production'; apiBase: string }

export type CashfreeOrder = {
  order_id: string
  order_amount: number
  order_currency: string
  /** ACTIVE | PAID | EXPIRED | TERMINATED | TERMINATION_REQUESTED */
  order_status: string
  payment_session_id: string
}

/** Test keys select the sandbox by themselves, so test and live keys cannot be mixed up. */
export function cashfreeConfig(env: (name: string) => string | undefined): CashfreeConfig {
  const appId = env('CASHFREE_APP_ID')?.trim() || ''
  const secretKey = env('CASHFREE_SECRET_KEY')?.trim() || ''
  if (!appId || !secretKey) throw new Error('CASHFREE_APP_ID and CASHFREE_SECRET_KEY are not configured')
  const isTest = /^TEST/i.test(appId) || /_test_/i.test(secretKey)
  return {
    appId,
    secretKey,
    mode: isTest ? 'sandbox' : 'production',
    apiBase: env('CASHFREE_API_BASE')?.trim() || (isTest ? 'https://sandbox.cashfree.com/pg' : 'https://api.cashfree.com/pg'),
  }
}

async function call(cfg: CashfreeConfig, method: string, path: string, body?: unknown): Promise<CashfreeOrder> {
  const res = await fetch(`${cfg.apiBase}${path}`, {
    method,
    headers: {
      'Content-Type': 'application/json',
      'x-api-version': API_VERSION,
      'x-client-id': cfg.appId,
      'x-client-secret': cfg.secretKey,
    },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(15_000),
  })
  const json = await res.json().catch(() => null)
  if (!res.ok || !json) throw new Error(`Cashfree ${method} ${path}: ${res.status} ${json?.code ?? ''} ${json?.message ?? ''}`)
  return json as CashfreeOrder
}

export const createCashfreeOrder = (cfg: CashfreeConfig, order: Record<string, unknown>) => call(cfg, 'POST', '/orders', order)

export const fetchCashfreeOrder = (cfg: CashfreeConfig, orderId: string) =>
  call(cfg, 'GET', `/orders/${encodeURIComponent(orderId)}`)

function decodeBase64(text: string) {
  try {
    return Uint8Array.from(atob(text), (c) => c.charCodeAt(0))
  } catch {
    return null
  }
}

/** Signature = base64(HMAC-SHA256(timestamp + raw body, secret key)). The body must be the exact text received. */
export async function verifyCashfreeSignature(
  rawBody: string,
  timestamp: string,
  signature: string,
  secretKey: string,
): Promise<boolean> {
  const given = decodeBase64(signature)
  if (!timestamp || !given?.length) return false
  const enc = new TextEncoder()
  const key = await crypto.subtle.importKey('raw', enc.encode(secretKey), { name: 'HMAC', hash: 'SHA-256' }, false, ['verify'])
  return crypto.subtle.verify('HMAC', key, given, enc.encode(timestamp + rawBody))
}

/** Cashfree wants a 10-digit Indian mobile number. Returns null when the input is not one. */
export function indianMobile(input: string): string | null {
  const digits = input.replace(/\D/g, '').replace(/^0+/, '')
  const local = digits.length === 12 && digits.startsWith('91') ? digits.slice(2) : digits
  return /^[6-9]\d{9}$/.test(local) ? local : null
}
