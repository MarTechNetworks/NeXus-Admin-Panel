/**
 * wallet-tx.ts — the one place a transaction crosses between web3.js 3.x and a wallet.
 *
 * The app builds transactions with @solana/web3.js 3.x. Injected wallets (Phantom,
 * Solflare, Backpack) and Umi's wallet-adapter signer still speak web3.js 1.x: they
 * call `serializeMessage()` / `serialize()` synchronously on the object they are
 * handed and give back an object of the same class. A 3.x Transaction serializes
 * asynchronously, so it cannot be passed to them as is.
 *
 * The bridge goes through the wire format, which both versions agree on byte for
 * byte: serialize the 3.x transaction, rebuild it with the 1.x classes Anchor ships
 * (`web3` from @anchor-lang/core, the same copy the wallet stack resolves to), let
 * the wallet sign that, and take its signed bytes back for `sendRawTransaction`.
 */
import { web3 as legacy } from '@anchor-lang/core'
import { PublicKey, VersionedTransaction, type Transaction } from '@solana/web3.js'

/** A transaction as a 1.x wallet expects to receive it. */
export type WalletTransaction = legacy.Transaction | legacy.VersionedTransaction

/** A 1.x PublicKey, for APIs on the wallet side of the bridge (Umi's signer). */
export type WalletPublicKey = legacy.PublicKey

/** Rebuild a 3.x transaction as the equivalent 1.x object a wallet can sign. */
export async function toWalletTransaction(
  tx: Transaction | VersionedTransaction,
): Promise<WalletTransaction> {
  if (tx instanceof VersionedTransaction) {
    return legacy.VersionedTransaction.deserialize(tx.serialize())
  }
  // Unsigned on purpose: the wallet adds the fee payer's signature.
  const bytes = await tx.serialize({ requireAllSignatures: false, verifySignatures: false })
  return legacy.Transaction.from(bytes)
}

/**
 * Wire bytes of a transaction the wallet signed. For a legacy transaction this
 * verifies every signature and refuses to serialize one that is missing, so an
 * unsigned or wrongly signed transaction never reaches the RPC.
 */
export function signedWalletBytes(tx: WalletTransaction): Uint8Array {
  return Uint8Array.from(tx.serialize())
}

/** A 3.x key as the 1.x PublicKey the wallet side expects. */
export function toWalletPublicKey(key: PublicKey): WalletPublicKey {
  return new legacy.PublicKey(key.toBase58())
}
