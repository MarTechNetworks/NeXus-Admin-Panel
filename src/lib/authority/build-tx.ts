/**
 * build-tx.ts — turns a set of changes into instructions, then into as few
 * transactions as the 1232-byte packet limit allows (one, in every realistic case).
 *
 * Instruction order is not cosmetic:
 *   • emergency UNPAUSE goes first, because initiate_upgrade refuses to run while
 *     the global pause is active — lifting it in the same batch has to happen before.
 *   • emergency PAUSE goes last, so a batch that reconfigures fees *and* pulls the
 *     handbrake applies the config first and then stops the world.
 * Everything else is ordered by blast radius: money, then per-collection flags,
 * then the two instructions that hand over or freeze the program itself.
 */
import { BN } from '@anchor-lang/core'
import {
  PublicKey,
  SystemProgram,
  Transaction,
  type AccountMeta,
  type Connection,
  type TransactionInstruction,
} from '@solana/web3.js'
import {
  accounts,
  anchorAccounts,
  anchorKey,
  anchorMetas,
  derivePlatformFeeConfigPda,
  deriveRegistryPda,
  fromAnchorIx,
  getProgram,
} from '../solana/program'
import { PINNED_PROGRAM_ID } from '../solana/pinned'
import { lamportsToSol, solToLamports } from './format'
import type { AuthorityChange, AuthorityDraft, AuthorityIxKind, AuthoritySnapshot } from './types'

/** Solana's hard packet limit for a serialized transaction. */
export const MAX_TX_BYTES = 1232
/** Leave room for the real blockhash/signature we swap in at send time. */
const SIZE_HEADROOM = 32

/** web3.js 3.x brands blockhashes (Kit's `Blockhash`); derived here so Kit need not be a direct dependency. */
export type Blockhash = NonNullable<Transaction['recentBlockhash']>

export interface AuthorityStep {
  kind: AuthorityIxKind
  label: string
  detail: string
  instruction: TransactionInstruction
  /** Which change rows this instruction carries out. */
  changeKeys: string[]
}

export interface AuthorityBatch {
  steps: AuthorityStep[]
  sizeBytes: number
}

export interface AuthorityPlan {
  steps: AuthorityStep[]
  batches: AuthorityBatch[]
  /** Size of the whole plan if it fitted in one packet — for the size meter. */
  totalBytes: number
  /** True when everything fits in a single signature, which is the design goal. */
  singleTransaction: boolean
}

export interface BuildPlanParams {
  connection: Connection
  authority: PublicKey
  snapshot: AuthoritySnapshot
  draft: AuthorityDraft
  changes: AuthorityChange[]
}

export async function buildAuthorityPlan(params: BuildPlanParams): Promise<AuthorityPlan> {
  const { connection, authority, snapshot, draft, changes } = params
  if (snapshot.programId !== PINNED_PROGRAM_ID) {
    throw new Error('Snapshot program id does not match the pinned program id. Refusing to build.')
  }
  const programId = new PublicKey(snapshot.programId)
  const program = getProgram(connection, programId)
  const [registry, feeConfigPda] = await Promise.all([
    deriveRegistryPda(programId),
    derivePlatformFeeConfigPda(programId),
  ])

  const keysFor = (kind: AuthorityIxKind, collectionPda?: string) =>
    changes
      .filter((c) => c.instruction === kind && (!collectionPda || c.collectionPda === collectionPda))
      .map((c) => c.key)

  const has = (kind: AuthorityIxKind) => changes.some((c) => c.instruction === kind)
  const steps: AuthorityStep[] = []

  // 1 ── Lift the global pause first (see header note).
  if (has('emergency_unpause_all')) {
    steps.push({
      kind: 'emergency_unpause_all',
      label: 'Lift emergency pause',
      detail: 'Minting resumes across every registered collection.',
      changeKeys: keysFor('emergency_unpause_all'),
      instruction: fromAnchorIx(await program.methods
        .emergencyUnpauseAll()
        .accountsPartial(anchorAccounts({ registry, authority }))
        .instruction()),
    })
  }

  // 2 ── Platform fee config (create or retune).
  if (has('init_platform_fee_config') || has('update_platform_fee_config')) {
    const recipients = draft.recipients.map((r) => new PublicKey(r.address.trim()))
    const sharesBps = draft.recipients.map((r) => r.shareBps)
    // validateAuthority has already rejected an unparseable amount; the fallback
    // only keeps the type narrow.
    const feeLamports = solToLamports(draft.feeSol) ?? BigInt(0)
    // The program re-checks rent exemption against these accounts, in this order.
    const remaining: AccountMeta[] = recipients.map((pubkey) => ({
      pubkey,
      isSigner: false,
      isWritable: false,
    }))

    const args = [recipients.map(anchorKey), sharesBps, new BN(feeLamports.toString())] as const

    const instruction = fromAnchorIx(snapshot.feeConfig.exists
      ? await program.methods
          .updatePlatformFeeConfig(...args)
          .accountsPartial(anchorAccounts({ platformFeeConfig: feeConfigPda, registry, authority }))
          .remainingAccounts(anchorMetas(remaining))
          .instruction()
      : await program.methods
          .initPlatformFeeConfig(...args)
          .accountsPartial(anchorAccounts({
            platformFeeConfig: feeConfigPda,
            registry,
            authority,
            systemProgram: SystemProgram.programId,
          }))
          .remainingAccounts(anchorMetas(remaining))
          .instruction())

    steps.push({
      kind: snapshot.feeConfig.exists ? 'update_platform_fee_config' : 'init_platform_fee_config',
      label: snapshot.feeConfig.exists ? 'Retune platform fee' : 'Create platform fee config',
      detail: `${lamportsToSol(feeLamports)} SOL per NFT on every mint, split across ${recipients.length} wallet${recipients.length === 1 ? '' : 's'}.`,
      changeKeys: [
        ...keysFor('init_platform_fee_config'),
        ...keysFor('update_platform_fee_config'),
      ],
      instruction,
    })
  }

  // 3 ── Per-collection fee overrides.
  for (const change of changes.filter((c) => c.instruction === 'update_platform_fee')) {
    const pda = change.collectionPda!
    const override = draft.collections[pda]
    steps.push({
      kind: 'update_platform_fee',
      label: change.label,
      detail: `${change.before} → ${change.after}`,
      changeKeys: [change.key],
      instruction: fromAnchorIx(await program.methods
        .updatePlatformFee(new BN((solToLamports(override.platformFeeSol) ?? BigInt(0)).toString()))
        .accountsPartial(anchorAccounts({ collection: new PublicKey(pda), registry, authority }))
        .instruction()),
    })
  }

  // 4 ── Per-collection on-chain featured flag.
  for (const change of changes.filter((c) => c.instruction === 'update_featured')) {
    const pda = change.collectionPda!
    const override = draft.collections[pda]
    steps.push({
      kind: 'update_featured',
      label: change.label,
      detail: `${change.before} → ${change.after}`,
      changeKeys: [change.key],
      instruction: fromAnchorIx(await program.methods
        .updateFeatured(override.featured)
        .accountsPartial(anchorAccounts({ collection: new PublicKey(pda), registry, authority }))
        .instruction()),
    })
  }

  // 5 ── Propose the next registry authority (step one of two).
  if (has('propose_registry_admin')) {
    const next = new PublicKey(draft.pendingAuthority.trim())
    steps.push({
      kind: 'propose_registry_admin',
      label: 'Propose registry authority',
      detail: `${next.toBase58()} must accept before control transfers.`,
      changeKeys: keysFor('propose_registry_admin'),
      instruction: fromAnchorIx(await program.methods
        .proposeRegistryAdmin(anchorKey(next))
        .accountsPartial(anchorAccounts({ registry, authority }))
        .instruction()),
    })
  }

  // 6 ── Upgrade timelock.
  if (has('initiate_upgrade')) {
    steps.push({
      kind: 'initiate_upgrade',
      label: 'Initiate upgrade',
      detail: `Opens the timelock; minting is blocked until it is completed or cancelled.`,
      changeKeys: keysFor('initiate_upgrade'),
      instruction: fromAnchorIx(await program.methods
        .initiateUpgrade(
          anchorKey(new PublicKey(draft.upgrade.newProgramId.trim())),
          new BN(draft.upgrade.delaySeconds),
        )
        .accountsPartial(anchorAccounts({ registry, authority }))
        .instruction()),
    })
  }
  if (has('cancel_upgrade')) {
    steps.push({
      kind: 'cancel_upgrade',
      label: 'Cancel upgrade',
      detail: 'Clears the pending upgrade and unblocks minting.',
      changeKeys: keysFor('cancel_upgrade'),
      instruction: fromAnchorIx(await program.methods
        .cancelUpgrade()
        .accountsPartial(anchorAccounts({ registry, authority }))
        .instruction()),
    })
  }
  if (has('complete_upgrade')) {
    steps.push({
      kind: 'complete_upgrade',
      label: 'Complete upgrade',
      detail: 'Closes the upgrade window and restores minting.',
      changeKeys: keysFor('complete_upgrade'),
      instruction: fromAnchorIx(await program.methods
        .completeUpgrade()
        .accountsPartial(anchorAccounts({ registry, authority }))
        .instruction()),
    })
  }

  // 7 ── Drop the handbrake last.
  if (has('emergency_pause_all')) {
    steps.push({
      kind: 'emergency_pause_all',
      label: 'Emergency pause',
      detail: 'Halts minting platform-wide until it is lifted.',
      changeKeys: keysFor('emergency_pause_all'),
      instruction: fromAnchorIx(await program.methods
        .emergencyPauseAll()
        .accountsPartial(anchorAccounts({ registry, authority }))
        .instruction()),
    })
  }

  // Every instruction must target the pinned program; nothing else may be signed here.
  if (steps.some((s) => s.instruction.programId.toBase58() !== PINNED_PROGRAM_ID)) {
    throw new Error('An instruction targets an unexpected program. Refusing to build.')
  }

  const batches = packBatches(steps, authority)
  return {
    steps,
    batches,
    totalBytes: steps.length ? measure(steps.map((s) => s.instruction), authority) : 0,
    singleTransaction: batches.length <= 1,
  }
}

/**
 * Greedy packing: keep adding instructions until the serialized transaction would
 * exceed the packet limit, then start another. Order is preserved, so the
 * unpause-first / pause-last guarantee survives a split.
 */
function packBatches(steps: AuthorityStep[], feePayer: PublicKey): AuthorityBatch[] {
  const batches: AuthorityBatch[] = []
  let current: AuthorityStep[] = []

  for (const step of steps) {
    const candidate = [...current, step]
    const size = measure(candidate.map((s) => s.instruction), feePayer)
    if (size <= MAX_TX_BYTES - SIZE_HEADROOM) {
      current = candidate
      continue
    }
    if (current.length === 0) {
      // A single instruction that cannot fit on its own is not something this
      // program can produce, but never silently drop it if it ever happens.
      batches.push({ steps: candidate, sizeBytes: size })
      current = []
      continue
    }
    batches.push({
      steps: current,
      sizeBytes: measure(current.map((s) => s.instruction), feePayer),
    })
    current = [step]
  }

  if (current.length > 0) {
    batches.push({
      steps: current,
      sizeBytes: measure(current.map((s) => s.instruction), feePayer),
    })
  }
  return batches
}

/**
 * Serialized byte length with a placeholder blockhash and unsigned signature slots:
 * the compact-u16 signature count, 64 bytes per required signature, then the
 * message. Computed from the compiled message because web3.js 3.x serializes a
 * whole transaction asynchronously, and the packer measures in a tight loop.
 */
function measure(instructions: TransactionInstruction[], feePayer: PublicKey): number {
  const tx = new Transaction()
  tx.feePayer = feePayer
  // 32 zero bytes: a structurally valid blockhash, so the size matches the real one.
  tx.recentBlockhash = PublicKey.default.toBase58() as string as Blockhash
  instructions.forEach((ix) => tx.add(ix))
  const message = tx.compileMessage()
  const signatures = message.header.numRequiredSignatures
  return compactU16Length(signatures) + signatures * 64 + message.serialize().length
}

/** Bytes a compact-u16 (Solana's shortvec) takes to encode `n`. */
function compactU16Length(n: number): number {
  return n < 0x80 ? 1 : n < 0x4000 ? 2 : 3
}

/**
 * Assemble a signable transaction for one batch. Kept separate from the plan so
 * the review dialog can show exactly what will be signed without a blockhash
 * expiring while the operator reads it.
 */
export async function prepareBatch(
  connection: Connection,
  batch: AuthorityBatch,
  feePayer: PublicKey,
): Promise<{ transaction: Transaction; blockhash: Blockhash; lastValidBlockHeight: bigint }> {
  const { blockhash, lastValidBlockHeight } = await connection.getLatestBlockhash('confirmed')
  const transaction = new Transaction()
  transaction.feePayer = feePayer
  transaction.recentBlockhash = blockhash
  batch.steps.forEach((step) => transaction.add(step.instruction))
  return { transaction, blockhash, lastValidBlockHeight }
}

/**
 * Simulate before asking for a signature. Program errors carry their own logs,
 * and reading them here means the operator sees "InvalidPlatformFeeSplitSum"
 * instead of a wallet popup followed by a failed signature.
 */
export async function simulateBatch(
  connection: Connection,
  transaction: Transaction,
): Promise<{ ok: true } | { ok: false; message: string; logs: string[] }> {
  try {
    const sim = await connection.simulateTransaction(transaction)
    if (!sim.value.err) return { ok: true }
    const logs = sim.value.logs ?? []
    return {
      ok: false,
      message: explainSimulationError(sim.value.err, logs),
      logs,
    }
  } catch (e) {
    return {
      ok: false,
      message: e instanceof Error ? e.message : 'Simulation failed',
      logs: [],
    }
  }
}

/** Map the raw simulation error onto the program's own error names where possible. */
function explainSimulationError(err: unknown, logs: string[]): string {
  const named = logs.find((l) => l.includes('Error Message:'))
  if (named) return named.slice(named.indexOf('Error Message:') + 'Error Message:'.length).trim()

  const custom = logs.find((l) => /custom program error/i.test(l))
  if (custom) return custom.trim()

  return typeof err === 'string' ? err : JSON.stringify(err)
}

/** Names for the steps, used by the review dialog and the receipt. */
export const IX_LABELS: Record<AuthorityIxKind, string> = {
  init_platform_fee_config: 'init_platform_fee_config',
  update_platform_fee_config: 'update_platform_fee_config',
  update_platform_fee: 'update_platform_fee',
  update_featured: 'update_featured',
  propose_registry_admin: 'propose_registry_admin',
  initiate_upgrade: 'initiate_upgrade',
  cancel_upgrade: 'cancel_upgrade',
  complete_upgrade: 'complete_upgrade',
  emergency_pause_all: 'emergency_pause_all',
  emergency_unpause_all: 'emergency_unpause_all',
}

/**
 * Wait for a signature to reach `confirmed`, over HTTP polling (RPC websockets are the
 * one dependency that fails silently and hangs the UI forever).
 *
 * ── Status first; expiry by blockhash, never by block height ─────────────────────
 * This used to compare `getBlockHeight()` against `lastValidBlockHeight` before asking
 * about the signature, and throw "expired — nothing was applied". publicnode (the only
 * browser RPC on mainnet) answers `getBlockHeight` with the *slot* (~22M higher than the
 * real block height) while its `getLatestBlockhash` reports a correct
 * `lastValidBlockHeight` — so every poll looked 22M blocks past expiry and the very first
 * one threw. On 2026-11-03 a fee-split retune landed twice on chain while the console
 * said nothing was applied, both times.
 *
 * So: ask about the signature every poll; decide expiry with `isBlockhashValid`, which
 * compares like with like on the node itself; keep polling through a grace period after
 * that, because a transaction accepted just inside the window surfaces a few slots
 * later; and when we still know nothing, say "unknown", never "not applied".
 */
export async function confirmSignature(
  connection: Connection,
  signature: string,
  blockhash: Blockhash,
): Promise<void> {
  const POLL_MS = 1_500
  const MAX_ATTEMPTS = 120
  const GRACE_POLLS = 10
  let pollsAfterExpiry = 0

  const unknown = () =>
    new Error(
      `Could not confirm ${signature.slice(0, 8)}… — it may still have landed. ` +
        'Check it on the explorer before trying again.',
    )

  for (let attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
    let status
    try {
      const { value } = await connection.getSignatureStatuses([signature], {
        searchTransactionHistory: true,
      })
      status = value[0]
    } catch {
      // A failed poll says something about this request, not about the transaction.
      await new Promise((resolve) => setTimeout(resolve, POLL_MS))
      continue
    }

    if (status?.err) {
      throw new Error(`Transaction failed on-chain: ${JSON.stringify(status.err)}`)
    }
    if (status?.confirmationStatus === 'confirmed' || status?.confirmationStatus === 'finalized') {
      return
    }

    if (pollsAfterExpiry > 0) {
      if (++pollsAfterExpiry > GRACE_POLLS) throw unknown()
    } else {
      try {
        const { value: valid } = await connection.isBlockhashValid(blockhash, {
          commitment: 'confirmed',
        })
        if (!valid) pollsAfterExpiry = 1
      } catch {
        // Validity unknown — keep polling the signature, which is what matters anyway.
      }
    }
    await new Promise((resolve) => setTimeout(resolve, POLL_MS))
  }
  throw unknown()
}

/** Convenience for the console: does the connected wallet hold the registry key? */
export function isRegistryAuthority(
  snapshot: AuthoritySnapshot | null,
  address: string | null,
): boolean {
  if (!snapshot?.registry || !address) return false
  return snapshot.registry.authority === address
}

/** The set of collections a given wallet is the *collection* authority for. */
export function collectionsOwnedBy(snapshot: AuthoritySnapshot | null, address: string | null) {
  if (!snapshot || !address) return []
  return snapshot.collections.filter((c) => c.authority === address)
}

/** Guard used by the send flow — never build against a stale account list. */
export function isSnapshotStale(snapshot: AuthoritySnapshot | null, maxAgeMs = 120_000): boolean {
  if (!snapshot) return true
  return Date.now() - snapshot.fetchedAt > maxAgeMs
}

export function accountsTouched(plan: AuthorityPlan): string[] {
  const set = new Set<string>()
  plan.steps.forEach((step) =>
    step.instruction.keys.forEach((k) => {
      if (k.isWritable) set.add(k.pubkey.toBase58())
    }),
  )
  return [...set]
}

export { accounts }
