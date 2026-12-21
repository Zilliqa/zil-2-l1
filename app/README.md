# Zilliqa Ethereum Escrow Claim Portal

A Flutter web app for claiming migrated ZIL from the Ethereum escrow (`../contracts/src/L1Escrow_v1.sol`). It has a
landing page with a read-only address check and a five-step flow: link a wallet, choose an account type, provide the
claim's input, review a summary, and submit. The web theme follows the Zilliqa site palette: warm off-white,
near-black, and a red-orange accent.

```sh
# the migration list's Merkle files, bundled as assets (generated, not committed)
zil-snapshot merkle <list.csv> merkle --components <components.tsv>
# or, for testing, a mock list of the ten well-known anvil accounts (tool/anvil.csv)
tool/mock_merkle.sh

flutter run -d chrome --dart-define=ESCROW_ADDRESS=0x...
# RELAYER_URL: the relayer's JSON-RPC endpoint (default /rpc, on the app's own origin)
flutter run -d chrome --dart-define=ESCROW_ADDRESS=0x... --dart-define=RELAYER_URL=https://relayer.example/rpc

# WalletConnect (optional): build its provider into web/walletconnect.js (generated, not committed; needs Node 22)
(cd walletconnect && npm ci --ignore-scripts && npm run build)
flutter run -d chrome --dart-define=ESCROW_ADDRESS=0x... --dart-define=WALLETCONNECT_PROJECT_ID=<id>
```

Debug and profile builds use Ethereum Sepolia (chain ID 11155111), release builds Ethereum mainnet (chain ID 1). `lib/config.dart`
holds the public RPC endpoints, which are free and rate-limited; replace them when the app needs guaranteed capacity.

## Flow

- **Link Wallet:** the app discovers EIP-6963 browser wallets, requests account access via EIP-1193, switches the
  wallet to the escrow's chain and follows account changes. With a WalletConnect project ID it also offers
  WalletConnect, for wallets that are not browser extensions (Fireblocks, mobile wallets): see below.
- **Account Type:** Individual (an EVM account, which claims for itself) or Legacy (a Zilliqa account with a
  Schnorr key, which proves ownership with the ZKP app).
- **Call Data:** an individual claim reads the account's leaf and Merkle proof and builds the direct claim,
  `claim(leafAmount, proof)`, which pays the account that sends it; nothing is signed. A legacy claim takes the ZKP
  app's calldata (`claim(uint256[2],uint256[2][2],uint256[2],uint256[4])`) and checks its selector, its domain (the
  app's chain ID, as the escrow requires) and that its destination is the linked wallet.
- **Confirmation:** the source and destination accounts, the entitlement and the claim calldata. For a legacy claim
  the app also reads whether the escrow has paid the proof (`proofPaid`), which it does only once: a paid proof is
  not submitted, and the app says that a correction is claimed with a new proof, for another destination.
- **Submission:** the calldata and the escrow's address to copy; **Submit on Ethereum** sends the claim from the
  linked wallet, which pays the gas (enabled when the account holds ETH and claims are not paused); **Gasless
  Submission** sends it to the relayer, which submits it and pays the gas, for entitlements of at least 1,000 ZIL.
  For an individual claim, the wallet then first signs an EIP-712 `Claim(address account,uint64 deadline)` in the
  `L1Escrow` domain, with a deadline 6 days ahead, so the claim outlives the relayer's queue while gas is above its
  ceiling.

Every claim carries the account's leaf and Merkle proof. The app computes them from the account's shard and the top
file of `zil-snapshot merkle`, bundled as assets in the directory it writes (`merkle/shards/<prefix>.csv`, `merkle/top.txt`)
and read with `rootBundle`, and refuses files that do not lead to the escrow's root. The claim carries the leaf even when the key has an override (the escrow
then ignores it), because the relayer only accepts claims whose leaf is in the list. A legacy account's ZKP-app
calldata is submitted with the source account's leaf appended.

The landing page's check also shows where an entry's amount comes from (wallet balance, stake, unstaked ZIL not yet
withdrawn, unclaimed rewards, validator commission, liquid staking tokens, the Zilliqa 2 escrow), from
`merkle/components/<prefix>.csv` when the app was built with them. It shows the parts only when they add up to the
list entry's amount, and not after a correction or a claim.

Gasless Submission posts to `RELAYER_URL` (by default `/rpc`, on the app's origin; the relayer does not serve the app,
so a separately hosted app sets the relayer's full URL) (`zil_sendTransaction` with `from`, `to` and `data`). The
submission step first calls the relayer's `eth_chainId`: Gasless Submission is offered only when it answers with the
app's chain, so a relayer that is down, or relays to another chain, leaves only Submit on Ethereum. The relayer validates those fields and submits the claim with its
own funded key, so the linked wallet neither pays gas nor signs a transaction. The app then says the relayer accepted
the claim, and that a holder whose ZIL does not arrive can check the account on the overview page and submit again
while it is still claimable; the relayer's reply is a hash of the calldata, not a transaction hash, so the app does
not show it.

The landing page shows the app's version and the relayer's, `FE: <APP_VERSION>; BE: <web3_clientVersion>` (`unreachable`
when the relayer does not answer). Its check shows an address's entitlement without a wallet or the relayer; it takes an EVM `0x…` address or a legacy `zil1…` address, which it converts. While the escrow's guardian
has paused the claims, the check and the flow say so, and submitting with the wallet is disabled; a Gasless
Submission waits in the relayer's queue.

## WalletConnect

`walletconnect/` bundles WalletConnect's EIP-1193 provider (`@walletconnect/ethereum-provider`, pinned with its
lockfile) into `web/walletconnect.js`, about 2 MB, which the app loads only when WalletConnect is chosen. The wallet links
with the QR code, or with the link the modal copies (Fireblocks' console takes it under its dApp connections). The
session is for the escrow's chain only, and asks for `eth_sendTransaction` and `eth_signTypedData_v4`. Signing
requests stay open for 24 hours instead of WalletConnect's 5 minutes, so that a custodial wallet's approvers have
time to sign; the page must stay open meanwhile. Disconnect ends the session; the wallet ending it unlinks the account.

- The project ID (`WALLETCONNECT_PROJECT_ID`) comes from dashboard.reown.com, whose allowlist must hold every origin
  that serves the app, `localhost` included for development. It is public (it is in the built app); `pages.yaml`
  reads it from the repository variable of the same name, as it does `ESCROW_ADDRESS` and `RELAYER_URL`.
- Fireblocks signs typed data (a relayed individual claim) only when the workspace's policy allows it; otherwise
  submit with the wallet, which needs ETH in the vault account. The vault's address must be the listed account.
- Smart-contract wallets (a Safe, for example) cannot sign a relayed claim: the escrow recovers an ECDSA signature
  and has no ERC-1271. They can claim directly only if the contract's address is the listed account.

## Source layout

- `lib/models/` contains claim-step, account-type, draft, calldata and Merkle proof types.
- `lib/services/` contains the claim flow's state and transitions, the wallet connector, the entitlement reader and
  the relayer client.
- `lib/widgets/` contains the app shell, landing page, wizard, and reusable UI.
- `walletconnect/` contains the WalletConnect bundle's source (`src/index.js`) and its pinned packages.

## Tests

```sh
flutter test
```

`test/escrow_test.dart` checks the proofs against the fixture `zil-snapshot` writes
(`../contracts/test/fixtures/merkle.json`) and the calldata against Foundry's encoder. `../scripts/rehearse.sh` runs
the escrow, the relayer and the holders' tools end to end on anvil.
