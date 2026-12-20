/**
 * pinned.ts — what the console refuses to sign against, whatever the API says.
 *
 * GET /api/solana/config is the source of the RPC list and the live values, but a
 * compromised or misconfigured API must not be able to point a signature at another
 * program or fee wallet. These constants are inlined at build time (NEXT_PUBLIC_*), so
 * changing network is a rebuild of this app, not just a backend env change.
 *
 * The defaults are the live mainnet addresses (checked against /api/solana/config on
 * 20/12/2026). Not the bundled IDL's `address`: that is an older deployment (377Cg...),
 * and pinning it would refuse every transaction. MPL Core is Metaplex's canonical
 * program. Addresses are public on-chain data, never secrets.
 */
export const PINNED_PROGRAM_ID: string =
  process.env.NEXT_PUBLIC_PROGRAM_ID || 'FAdvZRu9j7C2Qpt1Yf5sNjBQS1x2nUQ8BUk41uSNB4rM'

export const PINNED_MPL_CORE_PROGRAM_ID: string =
  process.env.NEXT_PUBLIC_MPL_CORE_PROGRAM_ID || 'CoREENxT6tW1HoK8ypY1SxRMZTcVPm7R94rH4PZNhX7d'

/** Optional: set NEXT_PUBLIC_PLATFORM_WALLET at build time to pin the fee wallet. */
export const PINNED_PLATFORM_WALLET: string = process.env.NEXT_PUBLIC_PLATFORM_WALLET || ''

/** The allowlist program; NEXT_PUBLIC_ALLOWLIST_PROGRAM_ID overrides it at build time. */
export const PINNED_ALLOWLIST_PROGRAM_ID: string =
  process.env.NEXT_PUBLIC_ALLOWLIST_PROGRAM_ID || '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM'

interface ConfigIds {
  programId: string
  mplCoreProgramId?: string
  allowlistProgramId?: string
  platformWallet?: string
}

/** Throws when the API's config disagrees with a pinned constant. */
export function assertConfigMatchesPins(cfg: ConfigIds): void {
  const mismatches: string[] = []
  if (cfg.programId !== PINNED_PROGRAM_ID) mismatches.push('program id')
  if (cfg.mplCoreProgramId && cfg.mplCoreProgramId !== PINNED_MPL_CORE_PROGRAM_ID) {
    mismatches.push('MPL Core program id')
  }
  if (PINNED_ALLOWLIST_PROGRAM_ID && cfg.allowlistProgramId !== PINNED_ALLOWLIST_PROGRAM_ID) {
    mismatches.push('allowlist program id')
  }
  if (PINNED_PLATFORM_WALLET && cfg.platformWallet !== PINNED_PLATFORM_WALLET) {
    mismatches.push('platform wallet')
  }
  if (mismatches.length) {
    throw new Error(
      `The API's chain config disagrees with this console's pinned ${mismatches.join(', ')}. ` +
        'Refusing to build transactions. Check the backend config, or rebuild the console if the change is intended.',
    )
  }
}
