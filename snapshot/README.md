# Migration list

`zil-snapshot` compiles the migration list, one entry per Zilliqa 2 account with the ZIL it is entitled to on
Ethereum, from public Zilliqa 2 data only, and builds the Merkle tree whose root the escrow holds. Anyone can run it
and compare the result with the published list and the escrow's root.

```bash
curl -fLO <checkpoint URL>   # a Zilliqa 2 checkpoint <N>.ckpt (Inputs)
curl -fLO https://raw.githubusercontent.com/Zilliqa/zq2/98a74f8642da502fec1e2088c8edb55f0c7be37b/blocked_recipients/staked_zils_001.bin
CHECKPOINT_FILE=<N>.ckpt SNAPSHOT_BLOCK=<N - 3600> STAKED_ZILS_FILE=staked_zils_001.bin ./compile.sh   # -> out/snapshot.csv; prints its SHA-256 and the checkpoint's
```

It needs Rust (`cargo`) and network access. The checkpoint, and so the snapshot block, is an input: the final list is
compiled from the checkpoint of Zilliqa 2's last block, and any earlier checkpoint compiles a list of that block's
state. Results stay in `out/`, so later runs of the same checkpoint reuse them; `FORCE=1 ./compile.sh` compiles again.

## Inputs

| Input | Source | Check |
|---|---|---|
| Account balances at the snapshot block | a Zilliqa 2 checkpoint file (`CHECKPOINT_FILE` or `--checkpoint-file`; mainnet's are published as `https://storage.googleapis.com/zq2-mainnet-checkpoint/previous/<N>.ckpt`, ~550 MB) | its SHA-256, printed and recorded in `out/CHECKPOINT`, to publish with the list |
| Zilliqa 1 staking payout of the `invalidate_zq1_staking_contract` hard fork | `staked_zils_001.bin` (`STAKED_ZILS_FILE` or `--staked-zils-file`) from the zq2 repository: `https://raw.githubusercontent.com/Zilliqa/zq2/98a74f8642da502fec1e2088c8edb55f0c7be37b/blocked_recipients/staked_zils_001.bin` | SHA-256 `f7431f69e9488602af1c9be35bfe404aacc9590354058dae90a3679589322d18`, as documented in zq2's `blocked_recipients/README.md`; the tool refuses another file |
| Contract state at the snapshot block (deposit contract, delegation pools, liquid staking tokens, Zilliqa 2 escrow) | Zilliqa 2 JSON-RPC (`RPC`, default `https://api.zilliqa.com`), `eth_call` at the snapshot block | the RPC's answers; any node can be used |
| Event logs of the Zilliqa 2 escrow, the deposit contract and the 29 delegation pools and liquid staking tokens | Zilliqa 2 JSON-RPC, `eth_getLogs` | fetched on every compilation; from a trusted archive node to verify (see below) |

A checkpoint `<N>.ckpt` holds the state of block N − 3,600, the snapshot block (`SNAPSHOT_BLOCK` or `--block`); the
`ckpt-block` stage confirms this by comparing the checkpoint's balances of a few probe accounts with the RPC's balances
at that block.

**Event logs.** The logs are only used to find the addresses that hold positions; every amount is read from contract
state at the snapshot block. `compile.sh` fetches them on every compilation (escrow: from block 36,383,378, the
escrow's deployment; deposit contract, pools and tokens: from their deployments), and a scan is resumed from where it
stopped (`REUSE_LOGS=1` uses the log files already in `out/` without scanning). The public API answers `eth_getLogs` for at most 50 blocks per request, which makes this take hours. For a
fully independent verification, run against a Zilliqa 2 archive node you trust; a node without that limit answers far
larger windows:

```bash
RPC=<archive node> LOG_WINDOW=100000 FORCE=1 CHECKPOINT_FILE=<N>.ckpt SNAPSHOT_BLOCK=<N - 3600> STAKED_ZILS_FILE=staked_zils_001.bin ./compile.sh
```

**From a local archive node, at a later checkpoint.** A node's database only answers `eth_call` for blocks whose state
it holds. A mainnet node's block database together with the state of a node started from a checkpoint and synced past
the database's head gives one node with the complete event history and the state from the checkpoint's block on. On
such a node (zq2 v0.22.2: blocks up to 40,225,546 from a mainnet node's `db.sqlite3`, state from
`040089600.ckpt`), the complete compilation took **2 h 22 min**, without any cached logs:

```bash
target/release/zil-snapshot --out out --checkpoint-file 040089600.ckpt --staked-zils-file staked_zils_001.bin \
  --first-state 40086000 --pool-scan-from 4770088 all   # RPC=http://<node> SNAPSHOT_BLOCK=40086000 LOG_WINDOW=100000 LOG_WINDOWS_PER_REQ=1
```

`040089600.ckpt` holds the state of block 40,086,000 (the checkpoint's block minus 3,600), so that is the snapshot block;
`--first-state` is the first block with state (older committee samples are skipped; validator keys also come from the
deposit events), and `--pool-scan-from` starts the pool log scan at the first executable block instead of querying
the pools' deployment state. Nearly all of it is the event-log scans: escrow 8 min, deposit contract 72 min, pools and
liquid staking tokens 61 min (2 h 21 min in total); escrow balances took 21 s, the per-delegator calls about 1 min,
everything else seconds.

## Stages

`target/release/zil-snapshot <stage>` runs one stage; `all` runs them in order.

| Stage | Computes | Output |
|---|---|---|
| `checkpoint` | records the checkpoint file with its SHA-256 and decodes every account of its state (`state.bincode`: key = `keccak256(address)`, nonce, balance, kind: EOA, EVM contract or Scilla contract) | `accounts.tsv`, `CHECKPOINT` |
| `ckpt-block` | the block whose RPC state matches the checkpoint (probe accounts: deposit contract, escrow, zero address, four pools) | |
| `validators` | every validator key that was ever in the deposit contract's committee, sampled once per epoch from block 4,770,088 (the first block whose state the public API serves) | `validator_keys.json` |
| `staked-zils` | the entries of `staked_zils_001.bin` (after checking its SHA-256): source, destination, amount, payout block (the fork pays 100 entries per block from block 39,257,675) | `staked_zils.tsv` |
| `escrow` | the Zilliqa 2 escrow's balance (`balanceOf`) of every address ever credited: `Deposited` senders, `Released` legacy addresses and the staking payout's sources whose destination is the escrow (the fork credited them without an event) | `escrow_balances.tsv` |
| `deposit` | per validator key: stake, withdrawal queue, and whether a pool controls it; keys not controlled by a pool are owed to their control address | `direct_stake.tsv`, `pools.txt` |
| `pool-addrs`, `creation-blocks`, `pools` | the pools and their liquid staking tokens, and every delegator's position: stake, unbonding withdrawals, unpaid rewards, token value (`balanceOf × getPrice`), and each pool's unpaid commission. Delegators are every address in the pools' staking events, staking history and the tokens' transfers; amounts are `eth_call`s made as the delegator | `pool_positions.tsv` |
| `reconcile` | per pool and in total: the ZIL the pools hold or are owed by the deposit contract, against the sum of all positions | `reconciliation.json` |
| `aggregate` | one entry per externally owned account: its native balance plus every staking and escrow amount owed to it | `snapshot.csv` |

**Rules** (`aggregate`): only externally owned accounts get entries, since every entry must be claimable by an
EIP-712 signature or a proof of the seed phrase, and a contract can do neither. Contract balances are not migrated,
except that the deposit contract's, the pools' and the escrow's holdings are attributed to the accounts they are owed
to; amounts these owe to a contract are excluded as well and listed in `excluded_contract_recipients.tsv`; the zero
address is excluded. All amounts are in wei (10⁻¹⁸ ZIL).

## Outputs

- `snapshot.csv`: the migration list, `keccak256(address),amountWei` per line, from which `merkle` builds the
  escrow's Merkle tree (below).
- `components.tsv`: the same entries split into balance, stake, unbonding, rewards, commission, token value and
  escrow, with the address where the compilation saw it (in staking positions, escrow records or the payout file).
- `reconciliation.json`, `aggregate_summary.json`: totals and checks; the reconciliation covers the source contracts'
  full holdings, including what they owe to contracts.
- `excluded_contract_recipients.tsv`: the staking and escrow amounts owed to contracts, which are not in the list.
- `CHECKPOINT`, `SNAPSHOT_BLOCK`: the checkpoint file the list was compiled from, with its SHA-256, and the snapshot
  block.

## Merkle tree and proofs

The escrow (`../contracts/src/L1Escrow_v1.sol`) holds only the list's Merkle root, and each claim
carries its proof. The tree has two levels, so that a holder's proof follows from two small static files:

- **Leaf:** `keccak256(keccak256(abi.encode(key, amount)))`, OpenZeppelin's standard leaf.
- **Shards:** 4,096, one per 3-hex-digit prefix of the key. A shard's leaves are in key order, its root is a tree over
  them with sorted-pair hashing (an odd node at the end of a level moves up unchanged), and an empty shard's root is
  zero.
- **Root:** a tree over the 4,096 shard roots in prefix order. A proof is the path inside the shard followed by the
  12 hashes above it, and OpenZeppelin's `MerkleProof` verifies it as one path.

`merkle <snapshot.csv> <dir>` writes the files to publish with the list: `shards/<prefix>.csv` (the shard's rows of
the list, in key order; ~28 KB each), `top.txt` (the 4,096 shard roots, ~270 KB) and `root.json` (root, total, number
of entries, the list's SHA-256). The claim app fetches one shard and `top.txt`; anyone can regenerate both from the
list. For the test compilation's 1,355,599 entries it takes about 2.5 s.

Holders check the published list with the same binary, which needs neither a checkpoint nor a Zilliqa node:

- `fetch <url> <dir>` downloads the published files from where `merkle`'s output was uploaded: the 4,096 shards,
  `top.txt` and, if published, `root.json` (~120 MB for the test compilation; 32 downloads at a time, with
  retries). It is the only step that needs the network.
- `verify <dir>`, offline: reads every shard (each must hold only 32-byte keys of its own prefix, in ascending
  order, with non-zero amounts), recomputes the shard roots and the root, and compares them with `top.txt`, which the
  claim app proves against, and with `root.json`'s root, total and entries. `--escrow <address> --eth-rpc <url>`
  also compares the root with the escrow's; it is the only online option. It fails on any difference and takes about
  2 s for the test compilation.
- `proof <address|key> <dir|snapshot.csv>`, offline: rebuilds the tree from the fetched files or from the list itself
  and prints the root, the total, the account's key, entitlement and proof, and the calldata of a direct claim
  (`claim(uint256,bytes32[])`), which pays the account that sends it. The output is JSON, for `jq`. With the list
  file, `--expect-sha256 <hash>` refuses a list other than the published one; `--escrow <address> --eth-rpc <url>`
  also compares the root with the escrow's and shows the key's override, which replaces the leaf once the account has
  claimed or was corrected.
- `proof <legacy address> <dir|snapshot.csv> --zkp-calldata <hex>`: a legacy account's claim. It takes the ZKP app's
  calldata (`claim(uint256[2],uint256[2][2],uint256[2],uint256[4])`, which must be that account's) and prints
  `zkClaimCalldata`, the escrow's ZK claim with the account's leaf, together with the destination and the proof's
  domain. Anyone can send it; it pays the destination. With `--escrow`, it also checks the domain against the
  escrow's `DOMAIN`.

## Results

Test compilations, each from the checkpoint it names:

| Snapshot block | Entries | Total ZIL | Excluded (owed to 524 contracts) | `snapshot.csv` SHA-256 |
|---|---|---|---|---|
| 39,567,600 (`039571200.ckpt`) | 1,355,599 | 20,335,211,225.282979570845117157 | 111,152,759.245360998780552708 | `636146420c64881921ace32a154649b237557f17027014071057822d8a5783d0` |
| 40,086,000 (`040089600.ckpt`) | 1,355,699 | 20,352,640,034.999137848554091424 | 110,750,435.900385358578968882 | `488e2f1aae8e4af66dc83a166b3cd07e2728e47dea33e6d74e9fb51305080bf7` |

Every list in the table reconciles: the deposit contract's balance exactly, the staking pools' to within rounding. The
compilation stops if either check fails.
