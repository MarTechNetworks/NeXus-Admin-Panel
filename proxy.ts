/**
 * proxy.ts (Next 16's middleware) — Content-Security-Policy-Report-Only with a per-request nonce.
 *
 * REPORT-ONLY on purpose: nothing is blocked, the browser only logs violations to the
 * console so the policy can be tuned before it is switched to enforcing. The nonce is
 * forwarded to the app as `x-nonce` and in the request's CSP header, which is how Next
 * stamps its own inline scripts.
 *
 * connect-src covers the API, the public Solana RPCs the backend hands out through
 * /api/solana/config (the list is dynamic, so extra hosts can be added at build time
 * with NEXT_PUBLIC_CSP_CONNECT_EXTRA, space separated) and the IPFS gateway.
 */
import { NextResponse, type NextRequest } from 'next/server'

const API_ORIGIN = (() => {
  try {
    return new URL(process.env.NEXT_PUBLIC_API_URL || 'https://api.nexus-web3.com').origin
  } catch {
    return 'https://api.nexus-web3.com'
  }
})()

const RPC_HOSTS = [
  'https://api.mainnet-beta.solana.com',
  'https://api.devnet.solana.com',
  'https://api.testnet.solana.com',
  'https://solana-rpc.publicnode.com',
  'https://solana.leorpc.com',
  'https://devnet.rpcpool.com',
  'https://solana-devnet.gateway.tatum.io',
  'https://solana-devnet.api.onfinality.io',
]

const EXTRA = (process.env.NEXT_PUBLIC_CSP_CONNECT_EXTRA ?? '').split(/\s+/).filter(Boolean)

export function proxy(request: NextRequest) {
  const nonce = btoa(crypto.randomUUID())
  const isDev = process.env.NODE_ENV !== 'production'

  const csp = [
    "default-src 'self'",
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${isDev ? " 'unsafe-eval'" : ''}`,
    // Tailwind output is a file, but React style props and headlessui emit inline styles.
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob: https:",
    "font-src 'self' data:",
    `connect-src 'self' ${[API_ORIGIN, ...RPC_HOSTS, 'https://ipfs-gateway.nexus-web3.com', ...EXTRA].join(' ')}`,
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'none'",
  ].join('; ')

  const headers = new Headers(request.headers)
  headers.set('x-nonce', nonce)
  headers.set('Content-Security-Policy-Report-Only', csp)

  const response = NextResponse.next({ request: { headers } })
  response.headers.set('Content-Security-Policy-Report-Only', csp)
  return response
}

export const config = {
  matcher: [
    {
      source: '/((?!_next/static|_next/image|favicon.ico).*)',
      missing: [
        { type: 'header', key: 'next-router-prefetch' },
        { type: 'header', key: 'purpose', value: 'prefetch' },
      ],
    },
  ],
}
