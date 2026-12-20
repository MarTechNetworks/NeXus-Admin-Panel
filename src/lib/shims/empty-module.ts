/**
 * Stand-in for Node built-ins in the browser bundle.
 *
 * @anchor-lang/core's browser build still contains `NodeWallet.local()`, which does
 * `require("fs")` to read ANCHOR_WALLET from disk. The admin never calls it (Anchor
 * is only used to build instructions and decode accounts), but Turbopack resolves
 * every `require` it sees and fails the build on `fs`. next.config.ts aliases `fs`
 * to this file for browser targets only; server code still gets the real module.
 */
export {}
