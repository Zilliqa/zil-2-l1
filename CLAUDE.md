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
   the `L1Escrow` proxy it owns (the Safe is also its guardian) and `ZilToken`, which mints the whole supply to the
   escrow. The Safe sets the list's root through the timelock (`scripts/governance.sh`), and the list's shard files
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
| `contracts/` | `L1Escrow_v1.sol`, `ZilToken.sol`, the Groth16 verifier; tests and the shared Merkle fixture (`test/fixtures/merkle.json`); OpenZeppelin v5.7 as submodules in `lib/` | Foundry (GPL-3.0) |
| `scripts/` | `deploy.sh`, `verify.sh` (Etherscan and Sourcify, after a bytecode check), `governance.sh` (schedule, execute or cancel the Safe's timelock calls; pause; accept ownership), `rehearse.sh` (end to end on anvil or a mainnet fork) | Bash, cast |
| `relayer/` | the relayer: `zil_sendTransaction` on `/rpc`, local checks (Merkle proof, minimum, signature or proof), one pending claim and one request a day per account, batches through Multicall3 under a gas ceiling; serves the app | Rust (axum, alloy) |
| `app/` | the claim app: wallet linking, EIP-712 signing, the ZKP app's calldata, Merkle proofs from the shards bundled as assets, submission with the wallet or the relayer | Flutter (web) |
| `snapshot/` | `zil-snapshot`: compiles the list from a Zilliqa 2 checkpoint and a zq2 node's database, `merkle` writes the published files; holders' tools: `fetch`, `verify`, `proof` (also a legacy account's ZK claim) | Rust |
| `Dockerfile` | the relayer and the app it serves, in one image | Docker |
| `.github/workflows/ci.yaml` | forge tests, the Rust crates, the Flutter tests, `bash -n` on scripts | GitHub Actions |

## Branch strategy

- `main` is the integration branch. Every feature branch (`feat/`, `fix/`, `chore/`, `docs/`, `refactor/`, `test/`)
  starts from `main` and is merged back through a pull request.
- Conventional Commits. Never commit directly on `main`.

## Build and test

Prerequisites: Rust, Foundry, Flutter, `jq`. Clone with `--recurse-submodules`.

```bash
# what CI runs
(cd contracts && forge build && forge test)
(cd relayer && cargo build --locked --all-targets && cargo test --locked)
(cd snapshot && cargo build --locked --all-targets && cargo test --locked)
(cd app && flutter test)
git ls-files '*.sh' | xargs -n1 bash -n

# end to end on anvil: list, deployment, root, claims of every kind, corrections, pause, the relayer, ownership
scripts/rehearse.sh   # LIST=<snapshot.csv> [snapshot/out/snapshot.csv]; FORK_URL=<mainnet RPC> runs it on a fork

# the migration list (inputs: snapshot/README.md)
DB=<zq2 node>/db.sqlite3 CHECKPOINT_FILE=<N>.ckpt SNAPSHOT_BLOCK=<N - 3600> STAKED_ZILS_FILE=staked_zils_001.bin snapshot/compile.sh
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
- The relayer reads the escrow's root, `DOMAIN` and `CLAIM_WINDOW` only at startup: restart it after an executed
  upgrade. Its queue, pending accounts and 24 h allowances are in memory.
- The app bundles the list's Merkle files as assets (`app/merkle/shards/<prefix>.csv`, `app/merkle/top.txt`;
  generated, not committed): run `zil-snapshot merkle <list.csv> app/merkle` before `flutter build web` or
  `docker build`. An app built with another list's files refuses every lookup (the root does not match).
- `CLAIM_WINDOW` must be at least the app's 6-day claim lifetime (`EscrowConfig.claimLifetime`); `deploy.sh`
  refuses shorter windows.
- `governance.sh schedule set-entitlement` refuses a correction that does not match the key's entitlement as it is
  now: `<expected>` must be its unclaimed amount, and a key without an override is passed without a leaf only if it
  is not in the list. That lookup needs `LIST` (the published files or `snapshot.csv`) and the built `zil-snapshot`;
  the escrow itself cannot tell such a key from a listed one.
- `FREEZE_WINDOW` must be longer than the timelock's delay, or a frozen key's correction cannot execute before the
  freeze ends; `deploy.sh` refuses otherwise. It is an immutable of the implementation: raising the delay beyond it
  (`update-delay`) needs an upgrade too. A freeze has no counterpart that ends it: it runs out, or the key's
  correction ends it.
- Licensing: MIT OR Apache-2.0, except the escrow contract and the verifier (GPL-3.0). Keep SPDX headers.
