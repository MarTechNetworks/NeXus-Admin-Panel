/**
 * GET /api/guardianz/status — live migration state for the creator console.
 *
 * Read server-side against mainnet so the browser never needs the RPC for reads, and
 * so the console and the public mint page (Frontend, same `readMigrationStatus`)
 * agree on what "done" means.
 *
 * Admin only: the caller must send the console's Bearer token, which is checked by
 * asking the backend (GET /api/admin/auth/me), cached for 60 s per token. The result
 * itself is cached for a few seconds and shared, so a valid session cannot turn this
 * route into an RPC amplifier. The page polls every 30 s and refetches right after a
 * signature, so the short cache still shows the new state within seconds.
 */
import { createHash } from 'node:crypto'
import { NextResponse, type NextRequest } from 'next/server'

import { readMigrationStatus, type MigrationStatus } from '@/lib/guardianz/migration-status'

export const dynamic = 'force-dynamic'

const API_BASE = process.env.NEXT_PUBLIC_API_URL ?? ''
const SESSION_TTL_MS = 60_000
const STATUS_TTL_MS = 5_000
const MAX_SESSIONS = 200

const sessions = new Map<string, number>()
let statusCache: { at: number; value: Promise<MigrationStatus> } | null = null

const json = (body: unknown, status: number) =>
  NextResponse.json(body, { status, headers: { 'Cache-Control': 'no-store' } })

async function isAdminSession(token: string): Promise<boolean> {
  const key = createHash('sha256').update(token).digest('hex')
  const now = Date.now()
  const until = sessions.get(key)
  if (until && until > now) return true
  sessions.delete(key)
  if (!API_BASE) return false

  try {
    const res = await fetch(`${API_BASE}/api/admin/auth/me`, {
      headers: { Authorization: `Bearer ${token}` },
      cache: 'no-store',
      signal: AbortSignal.timeout(5_000),
    })
    if (!res.ok) return false
  } catch {
    return false
  }

  if (sessions.size >= MAX_SESSIONS) {
    for (const [k, t] of sessions) if (t <= now) sessions.delete(k)
    if (sessions.size >= MAX_SESSIONS) sessions.clear()
  }
  sessions.set(key, now + SESSION_TTL_MS)
  return true
}

export async function GET(req: NextRequest) {
  const header = req.headers.get('authorization') ?? ''
  const token = header.startsWith('Bearer ') ? header.slice(7).trim() : ''
  if (!token || token.length > 4096 || !(await isAdminSession(token))) {
    return json({ error: 'Unauthorized' }, 401)
  }

  const now = Date.now()
  if (!statusCache || now - statusCache.at > STATUS_TTL_MS) {
    statusCache = { at: now, value: readMigrationStatus() }
  }
  try {
    return json(await statusCache.value, 200)
  } catch {
    statusCache = null
    return json({ error: 'Status unavailable' }, 502)
  }
}
