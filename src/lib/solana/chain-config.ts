/**
 * chain-config.ts — the backend is the config authority, here too.
 *
 * GET /api/solana/config hands back the program id, RPC url and platform wallet
 * the deployment is actually running against. Nothing chain-related is hardcoded
 * in this app; switching networks is a backend env change.
 */
import { Connection } from '@solana/web3.js'
import { rememberConnectionFetch } from './program'
import { assertConfigMatchesPins } from './pinned'
import { configureRpcPool, rpcPoolFetch } from './rpc-pool'

export interface ChainConfig {
  network: 'localnet' | 'devnet' | 'testnet' | 'mainnet-beta'
  /** The cluster's canonical URL. Identity only — the bytes go over `rpcUrls`. */
  rpcUrl: string
  /** Browser-usable endpoints, best first, as probed by the backend's pool. */
  rpcUrls?: string[]
  /** The subset of `rpcUrls` proven to accept a transaction. */
  sendRpcUrls?: string[]
  commitment: 'processed' | 'confirmed' | 'finalized'
  programId: string
  mplCoreProgramId: string
  allowlistProgramId: string
  /** Flat platform fee per NFT on every mint — lamports and the same value in SOL. */
  platformFeeLamports: number
  platformFeeSol: number
  /** Program-enforced ceiling on the per-NFT fee (1 SOL). */
  maxPlatformFeeLamports: number
  platformWallet: string
  platformFeeSplit?: Array<{ address: string; shareBps: number }>
  feeModel: 'additive' | 'subtractive'
  feeType: 'flat' | 'percent'
}

const API_BASE = process.env.NEXT_PUBLIC_API_URL ?? ''

let cached: ChainConfig | null = null
let inFlight: Promise<ChainConfig> | null = null

export async function getChainConfig(): Promise<ChainConfig> {
  if (cached) return cached
  if (!inFlight) inFlight = fetchChainConfig()
  try {
    cached = await inFlight
    return cached
  } finally {
    inFlight = null
  }
}

export function clearChainConfigCache() {
  cached = null
  inFlight = null
}

async function fetchChainConfig(): Promise<ChainConfig> {
  const res = await fetch(`${API_BASE}/api/solana/config`, { cache: 'no-store' })
  if (!res.ok) {
    throw new Error(
      `Could not load chain config (${res.status} ${res.statusText}). ` +
        'Check NEXT_PUBLIC_API_URL and that the backend is reachable.',
    )
  }
  const json = await res.json()
  if (!json?.success || !json?.data) {
    throw new Error('Unexpected /api/solana/config response shape')
  }
  const cfg = json.data as ChainConfig
  // Refuse a config whose program ids or fee wallet differ from the pinned build-time values.
  assertConfigMatchesPins(cfg)
  // Hand the endpoint list to the pool before anything builds a Connection from this config.
  configureRpcPool(cfg)
  return cfg
}

// One Connection per rpcUrl for the tab's lifetime — creating a new Connection
// per render would drop the RPC's internal request coalescing on the floor.
const connections = new Map<string, Connection>()

/**
 * `cfg.rpcUrl` names the cluster; `rpcPoolFetch` decides which endpoint the bytes go to. The
 * canonical URL is not necessarily reachable from a browser at all — Solana's own
 * api.mainnet-beta endpoint answers this backend and 403s anything with an `origin` header.
 */
export function getConnection(cfg: ChainConfig): Connection {
  const key = `${cfg.rpcUrl}|${cfg.commitment}`
  let conn = connections.get(key)
  if (!conn) {
    conn = new Connection(cfg.rpcUrl, { commitment: cfg.commitment, fetch: rpcPoolFetch })
    // Anchor's own (web3.js 1.x) connection must route through the pool as well.
    rememberConnectionFetch(conn, rpcPoolFetch)
    connections.set(key, conn)
  }
  return conn
}
