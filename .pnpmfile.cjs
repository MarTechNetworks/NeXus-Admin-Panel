// Our code runs on @solana/web3.js 3.x. The wallet-adapter, wallet-standard,
// mobile-wallet and umi web3js packages are built against 1.x and only ship
// ranges like ^1.99.0 (newest releases included), and wallets sign 1.x
// Transaction objects synchronously. Give each of them its own 1.x copy
// instead of the app's 3.x so they keep working unchanged.
const WEB3 = '@solana/web3.js'
const V1 = '1.99.0'

function readPackage(pkg) {
  const peer = pkg.peerDependencies && pkg.peerDependencies[WEB3]
  if (peer && /^\^?1\./.test(peer)) {
    delete pkg.peerDependencies[WEB3]
    if (pkg.peerDependenciesMeta) delete pkg.peerDependenciesMeta[WEB3]
    pkg.dependencies = { ...pkg.dependencies, [WEB3]: V1 }
  }
  return pkg
}

module.exports = { hooks: { readPackage } }
