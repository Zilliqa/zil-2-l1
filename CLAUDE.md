<!-- ABOUTME: Guidance for Claude Code (and humans) working in the zil-2-l1 repository. -->
<!-- ABOUTME: Covers the migration's design, the layout, the branch strategy and how to build and test each part. -->

# CLAUDE.md

## What this repository is

The migration of ZIL from Zilliqa 2 (the current proof-of-stake chain) to Ethereum mainnet, where ZIL becomes an
ERC-20 (`ZilToken`). The design is a **snapshot-and-claim** migration:

1. **Freeze:** a final hard fork stops Zilliqa 2; its last block is the snapshot block.
2. **Snapshot:** `zil-snapshot` compiles the migration list (`keccak256(address),amountWei`, ~1.36M entries) from the
   final checkpoint and contract state, and builds its Merkle tree (4,096 shards and a top level). Anyone can
   recompute both.
3. **Launch:** `scripts/deploy.sh` deploys a TimelockController (the Safe is its proposer, executor and canceller),
   the `L1Escrow` proxy it administers (`DEFAULT_ADMIN_ROLE`; the Safe holds `GUARDIAN_ROLE`) and `ZilToken`, which
   mints the whole supply to the escrow. The Safe sets the list's root through the timelock (`scripts/governance.sh`), and the list's shard files
   are published.
4. **Claims:** holders claim with an EIP-712 signature (EVM accounts), a Groth16 proof of the seed phrase from the ZKP
   app (legacy `zil1…` accounts), or a direct transaction. Every claim carries the account's leaf and Merkle proof.
   The relayer pays the gas of relayed claims (at least 1,000 ZIL by default), batching them through Multicall3 while
   the base fee is under its ceiling; the Flutter app is the UI.
5. **Corrections:** governance overrides a key's entitlement (`setEntitlement` with the expected current amount);
   an override replaces the leaf, and a claim writes one with amount 0. The guardian can freeze one key's claims at
   once for `FREEZE_WINDOW`, so that a correction that lowers its entitlement waits for the timelock's delay without
   the key claiming first.

## Layout

| Path | What | Language / tooling |
|---|---|---|
| `contracts/` | `L1Escrow_v1.sol` (deployed), `L1Escrow_v2.sol` (its upgrade: the guardian's `claimFor`), `ZilToken.sol`, the Groth16 verifier; tests and the shared Merkle fixture (`test/fixtures/merkle.json`); OpenZeppelin v5.7 as submodules in `lib/` | Foundry (GPL-3.0) |
| `scripts/` | (each prints its usage and settings with `-h`) `deploy.sh`, `verify.sh` (Etherscan and Sourcify, after a bytecode check), `upgrade.sh` (a new escrow implementation: dry run on a fork of the chain, deployment, verification, Etherscan's proxy link once executed), `governance.sh` (schedule, execute or cancel the Safe's timelock calls, through the escrow's admin as the chain says now; pause; freeze; claim-for (the guardian's claimFor for EVM accounts, L1Escrow_v2); move the timelock's roles or the admin role to new governance), `rehearse.sh` (end to end on anvil or a mainnet fork) | Bash, cast |
| `deployments/` | `mainnet.json`, `sepolia.json`: deploy.sh's records, with `upgrade.sh`'s `upgrades`; the scripts' `DEPLOYMENT`. A deployment or an upgrade ends with its record updated here, in a PR | JSON |
| `relayer/` | the relayer: JSON-RPC `zil_sendTransaction` (any path; the app uses `/rpc`), `eth_chainId` (the upstream chain's, which the app checks), `web3_clientVersion` (`Zilliqa/<git describe>`, fixed at build time by `build.rs`; Docker builds take the `GIT_VERSION` build argument) and `GET /health`; local checks (Merkle proof, minimum, signature or proof, a bounded number at once), one request a day per account, ZK claims included, whatever becomes of the claim; a proof the escrow has paid before and a frozen account are refused; batches through Multicall3 (`allowFailure`; a batch waits up to 12 hours after its first claim for `BATCH_SIZE` accounts) while its balance pays for the batch at the gas ceiling, the base fee is under the ceiling and the escrow is not paused; does not serve the app | Rust (jsonrpsee, alloy) |
| `app/` | the claim app: a landing page with a read-only address check (`0x…` or `zil1…`), its version and the relayer's (`FE: <APP_VERSION>; BE: <web3_clientVersion>`), and a five-step flow: wallet linking (EIP-6963, and WalletConnect with `WALLETCONNECT_PROJECT_ID`), account type, the direct claim's calldata or the ZKP app's, review, submission with the wallet or the relayer (`RELAYER_URL`, by default `/rpc` on the app's origin; offered only while the relayer's `eth_chainId` is the app's chain; an EVM account then signs the EIP-712 claim). Merkle proofs from the shards bundled as assets; a static site, built with `--dart-define=ESCROW_ADDRESS=…` | Flutter (web) |
| `snapshot/` | `zil-snapshot`: compiles the list from a Zilliqa 2 checkpoint and a zq2 node's database, `merkle` writes the published files; holders' tools: `fetch`, `verify`, `key` (an account's key, from a `0x…` or `zil1…` address), `state-root` (a state file's state root, recomputed, to compare with its block's), `proof` (also a legacy account's ZK claim); `state-export/` (`zil-state-export`, its own crate and Dockerfile): exports one block's account state from a zq2 node's database as a checkpoint file | Rust |
| `Dockerfile` | the relayer and a build of the app in one image; the relayer no longer serves the app (nothing reads `FLUTTER_HTDOCS`), so the app is hosted separately. `relayer/Dockerfile` builds the relayer alone | Docker |
| `.github/workflows/ci.yaml` | forge tests, the Rust crates, the Flutter tests, `bash -n` on scripts, the Sepolia test accounts (derived, and `TESTING.md`'s table up to date) | GitHub Actions |
| `TESTING.md`, `app/tool/testing/` | the Sepolia test accounts of #39 and #52–#56: one random master mnemonic per issue (public: Sepolia only), the accounts of each test case (`accounts.tsv`), and `accounts.py` (standard library only), which derives them, writes the test list and its `components.tsv`, and the table in `TESTING.md` | Python |
| `.github/workflows/relayer.yaml` | builds `relayer/Dockerfile` (release) on pull requests that touch `relayer/`; on every push to `main`, pushes the image and deploys the Sepolia relayer at https://relayer-sepolia.zilliqa.com with the devops repo's `z app sync` (app `zil-2-l1-relayer`, manifests in `relayer/cd/`, key and RPC URL from Secret Manager secret `zil-2-l1-relayer` through an ExternalSecret) | GitHub Actions |
| `.github/workflows/relayer-mainnet.yaml` | on every published release whose tag is `vX.Y.Z` (not a tag push: the WIF provider accepts only `main` or a release event), builds the relayer's image `zil-2-l1-relayer:<tag>` and, when the tag is the highest, deploys the mainnet relayer at https://relayer.zilliqa.com with `z app sync` (app `zil-2-l1-relayer-prd`, track production: z deploys the highest release tag; manifests in `relayer/cd/overlays/production`, key and RPC URL from Secret Manager secret `zil-2-l1-relayer-mainnet` through an ExternalSecret) | GitHub Actions |
| `.github/workflows/pages.yaml` | builds the app (with the list's Merkle files and breakdowns, for now the Sepolia test list's, unzipped from `snapshot/merkle/files.zip`, and the repository variables `ESCROW_ADDRESS`, `RELAYER_URL` and `WALLETCONNECT_PROJECT_ID`), force-pushes the build to the `gh_pages` branch and deploys that branch to GitHub Pages, at https://claim.zilliqa.com | GitHub Actions |

## Branch strategy

- `main` is the integration branch. Every feature branch (`feat/`, `fix/`, `chore/`, `docs/`, `refactor/`, `test/`)
  starts from `main` and is merged back through a pull request.
- Conventional Commits. Never commit directly on `main`.

## Build and test

Prerequisites: Rust, Foundry, Flutter, `jq`, and Node 22 for the app's WalletConnect bundle. Clone with `--recurse-submodules`.

```bash
# what CI runs
(cd contracts && forge build && forge test)
(cd relayer && cargo build --locked --all-targets && cargo test --locked)
(cd snapshot && cargo build --locked --all-targets && cargo test --locked)
(cd snapshot/state-export && cargo build --locked --all-targets && cargo test --locked)
(cd app && flutter test)
(cd app/walletconnect && npm ci --ignore-scripts && npm run build)
git ls-files '*.sh' | xargs -n1 bash -n
python3 app/tool/testing/accounts.py --out /tmp/test-list --check TESTING.md

# end to end on anvil: list, deployment, root, claims of every kind, corrections, pause, the relayer, an upgrade, the admin handover
scripts/rehearse.sh   # LIST=<snapshot.csv> [snapshot/out/snapshot.csv]; FORK_URL=<mainnet RPC> runs it on a fork

# the migration list (inputs: snapshot/README.md)
DB=<zq2 node>/db.sqlite3 CHECKPOINT_FILE=<N>.ckpt SNAPSHOT_BLOCK=<N - 3600; an export: N> STAKED_ZILS_FILE=staked_zils_001.bin snapshot/compile.sh
```

## Things that bite

- The Merkle fixture `contracts/test/fixtures/merkle.json` is checked by the Solidity, Rust and Dart tests; regenerate
  it with `cd snapshot && cargo test -- --ignored write_solidity_fixture`.
- The relayer links a prebuilt rapidsnark that needs glibc 2.38 or later (Debian trixie, Ubuntu 24.04; not bookworm).
  `cargo run` and `cargo test` find `librapidsnark.so` themselves; a binary started directly needs
  `LD_LIBRARY_PATH` set to its directory under `relayer/target/<profile>/build/rust-rapidsnark-*/out/`.
- The escrow's ZK domain is the chain ID (`DOMAIN()` returns `block.chainid`), so a ZKP-app proof is only valid on the
  chain it was made for. The fixture proof carries domain 1: the contract tests run on chain ID 1 and `rehearse.sh`
  starts anvil with `--chain-id 1`.
- A ZKP-app proof is paid once: the escrow records the public inputs of every proof it pays (`proofPaid`), so a legacy
  account that has claimed needs a new proof, for another destination, to claim a correction. The relayer and the
  claim app read `proofPaid` and do not send a paid proof; `zil-snapshot proof --zkp-calldata --escrow` refuses one.
  The contract tests and `rehearse.sh` use two fixture proofs of the same account (`_zkFixture`, `_zkFixture2`).
- The relayer reads the chain ID and the escrow's root, `DOMAIN` and `CLAIM_WINDOW` only at startup: restart it after an executed
  upgrade. The app offers Gasless Submission only while the relayer answers `eth_chainId` with the app's chain (Sepolia,
  or mainnet in a release build): a relayer for another chain is shown as unavailable. Its queue and 24 h allowances are in memory.
- The app bundles the list's Merkle files as assets (`app/merkle/shards/<prefix>.csv`, `app/merkle/top.txt`, and the
  breakdowns `app/merkle/components/<prefix>.csv`; generated, not committed): run
  `zil-snapshot merkle <list.csv> app/merkle --components <components.tsv>` before `flutter build web` or
  `docker build`. An app built with another list's files refuses every lookup (the root does not match).
- The app's settings are compile-time: `--dart-define=ESCROW_ADDRESS=…` (the default is a placeholder address),
  `WALLETCONNECT_PROJECT_ID` (optional; without it, browser wallets only) and `RELAYER_URL`, which must be the relayer's full URL when the app is not behind the relayer's origin (GitHub Pages;
  the relayer answers CORS requests from any origin). Only release builds use Ethereum mainnet: debug and profile
  builds (the `Dockerfile`'s default `BUILD_PROFILE`) use Sepolia.
- `pages.yaml` builds with the Sepolia test list for now (#51's base list and `TESTING.md`'s accounts, committed as
  Merkle files in `snapshot/merkle/files.zip`); the published list replaces it in the same file. After editing
  `app/tool/testing/accounts.tsv`, run `accounts.py --doc TESTING.md` and rebuild the zip (`TESTING.md`; `pages.yaml`
  bundles the zip as committed and does not rebuild it); the Sepolia escrow's root is set once,
  so the accounts must not change after #57 sets it (the page would refuse every lookup). Its `ESCROW_ADDRESS`, `RELAYER_URL` (required; it fails without them) and `WALLETCONNECT_PROJECT_ID` are
  repository variables, read when it runs: after changing one, rerun the workflow. `gh_pages` is
  overwritten on every run (one orphan commit). The base href is `/`: the app is served from the custom domain
  `claim.zilliqa.com` (Settings > Pages), not from `<owner>.github.io/<repository>/`.
- WalletConnect needs `app/web/walletconnect.js`, generated, not committed: `(cd app/walletconnect && npm ci
  --ignore-scripts && npm run build)` before `flutter build web` (Node 22; CI, `pages.yaml` and the `Dockerfile` do it).
  The app loads it only when WalletConnect is chosen. The project's allowlist on dashboard.reown.com must hold every
  origin that serves the app.
- `CLAIM_WINDOW` must be at least the app's 6-day claim lifetime (`EscrowConfig.claimLifetime`); `deploy.sh`
  refuses shorter windows.
- `governance.sh set-entitlement <account> <expected> <amount>` takes a key, a `0x…` or a `zil1…` address, and always
  passes the key's leaf from `LIST` (the published files or `snapshot.csv`, read by the built `zil-snapshot`), so
  schedule, execute and cancel build the same call and a listed key is never passed without its leaf (the escrow
  cannot tell such a key from one that is not in the list). `schedule` refuses a correction whose `<expected>` is not
  the key's unclaimed amount. A lowering freezes the key in the same Safe transaction, unless the key is already
  frozen until well after the delay (then it is scheduled alone); either way it must leave `FREEZE_MARGIN` [1 day]
  between the time it becomes executable and the end of the freeze, and the Safe JSON says by when to act. When the
  key's freeze is used up, it refuses (a correction must reset it first), and `NO_FREEZE=1` lowers unprotected.
- `FREEZE_WINDOW` must be at least the timelock's delay plus `FREEZE_MARGIN` [1 day], or a frozen key's correction
  cannot execute in time before the freeze ends; `deploy.sh`, `upgrade.sh` (whatever `ALLOW_CHANGES` says) and
  `governance.sh update-delay` refuse otherwise. It is an immutable of the implementation: raising the delay beyond
  it needs an upgrade too. A freeze has no counterpart that ends it: it runs out, or the key's
  correction ends it.
- Licensing: MIT OR Apache-2.0, except the escrow contract and the verifier (GPL-3.0). Keep SPDX headers.
