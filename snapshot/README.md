# Migration list

`zil-snapshot` compiles the migration list, one entry per Zilliqa 2 account with the ZIL it is entitled to on
Ethereum, from Zilliqa 2 data only, offline, and builds the Merkle tree whose root the escrow holds. Anyone can run it
and compare the result with the published list and the escrow's root.

```bash
curl -fLO <checkpoint URL>   # a Zilliqa 2 checkpoint <N>.ckpt, or a zil-state-export file (Inputs)
curl -fLO https://raw.githubusercontent.com/Zilliqa/zq2/98a74f8642da502fec1e2088c8edb55f0c7be37b/blocked_recipients/staked_zils_001.bin
DB=<zq2 node>/db.sqlite3 CHECKPOINT_FILE=<N>.ckpt SNAPSHOT_BLOCK=<N - 3600; an export: N> STAKED_ZILS_FILE=staked_zils_001.bin ./compile.sh   # -> out/snapshot.csv; prints its SHA-256 and the checkpoint's
```

It needs Rust (`cargo`; the first build downloads crates) and, once the inputs are downloaded, no network: the state
comes from the checkpoint and the blocks and logs from a zq2 node's SQLite database. The checkpoint, and so the
snapshot block, is an input: the final list is compiled from the checkpoint of Zilliqa 2's last block, and any earlier
checkpoint compiles a list of that block's state. Results stay in `out/`, so later runs of the same checkpoint reuse
them; `FORCE=1 ./compile.sh` compiles again and scans the logs again, unless `REUSE_LOGS=1`, which uses the log files
already in `out/`.

## Inputs

| Input | Source | Check |
|---|---|---|
| Account balances at the snapshot block | a Zilliqa 2 checkpoint file (`CHECKPOINT_FILE` or `--checkpoint-file`; mainnet's are published as `https://storage.googleapis.com/zq2-mainnet-checkpoint/previous/<N>.ckpt`, ~550 MB), or a node's state exported by `zil-state-export` (below) | its SHA-256, printed and recorded in `out/CHECKPOINT`, to publish with the list |
| Zilliqa 1 staking payout of the `invalidate_zq1_staking_contract` hard fork | `staked_zils_001.bin` (`STAKED_ZILS_FILE` or `--staked-zils-file`) from the zq2 repository: `https://raw.githubusercontent.com/Zilliqa/zq2/98a74f8642da502fec1e2088c8edb55f0c7be37b/blocked_recipients/staked_zils_001.bin` | SHA-256 `f7431f69e9488602af1c9be35bfe404aacc9590354058dae90a3679589322d18`, as documented in zq2's `blocked_recipients/README.md`; the tool refuses another file |
| Contract state at the snapshot block (deposit contract, delegation pools, liquid staking tokens, Zilliqa 2 escrow) | the checkpoint: contract calls are executed with revm over its state | as the checkpoint |
| Blocks and event logs of the Zilliqa 2 escrow, the deposit contract and the delegation pools and liquid staking tokens | a zq2 mainnet node's SQLite database (`DB` or `--db`, opened read-only; ~27 GB), its canonical blocks and receipts, from block 4,770,088, mainnet's first | its canonical blocks must be contiguous from 4,770,088 (or earlier) through the snapshot block, and its snapshot block's hash must be the checkpoint's |

A checkpoint `<N>.ckpt` holds the state of block N − 3,600, the snapshot block (`SNAPSHOT_BLOCK` or `--block`); the
tool refuses a checkpoint whose block is not the snapshot block or whose hash differs from the database's block. The
state is checked too: the `checkpoint` stage recomputes the state root from `state.bincode` (every account's storage
trie, checked against the storage root the account records, then the account trie) and refuses a file whose root is
not the database's state root of that block; the stages that read contract state from the file refuse one the
`checkpoint` stage has not checked (`out/CHECKPOINT` records the file, its SHA-256, its state root and whether
`accounts.tsv` was decoded from it; a rerun hashes the file again and checks it again unless both match). So the
state file need not be trusted beyond the database's block, whoever made it (a zq2 checkpoint or an export), and
anyone can check it against the block's public state root: recompute its root (`state-root` below) and compare it
with the one a block explorer or any node shows for the block. The database's blocks and logs are not authenticated
by it: logs only name the accounts, the amounts are read from the checked state, and a missing position would fail
the escrow's, the deposit contract's or the pools' balance checks.

**A node's own state.** `zil-state-export` (`state-export/`) writes the state of any canonical block of a stopped zq2
node, that block's own rather than the state 3,600 blocks earlier, as a checkpoint file holding only the accounts:
`state.bincode` in the checkpoint's format and `block.json` (number, hash, state root) in place of the blocks. It walks
the block's state trie from its root in `state.rocksdb` (and the legacy `state_trie` table of `db.sqlite3`), checks
that every node hashes to its key, and writes the accounts in key order, so the same block always gives the same file
(steps: [Exporting a node's state](#exporting-a-nodes-state)).

**Event logs.** The logs are only used to find the addresses that hold positions; every amount is read from contract
state at the snapshot block. They are read from the database's receipts (escrow: from block 36,383,378, the escrow's
deployment; deposit contract, pools and tokens: from block 4,770,088). Validator keys are the committee at the snapshot
block and every key in the deposit contract's `StakerAdded` events; the deposit stage fails if they do not account for
the contract's whole balance.

**Running the binary directly.** With a mainnet node's `db.sqlite3` (blocks 4,770,088 to 40,225,546) and
`040176000.ckpt`, which holds the state of block 40,172,400, the complete compilation took **1 min 7 s** (database in
the page cache):

```bash
target/release/zil-snapshot --out out --db db.sqlite3 --checkpoint-file 040176000.ckpt --block 40172400 \
  --staked-zils-file staked_zils_001.bin all
```

## Exporting a node's state

On the machine that holds the node's data directory (here `/data`; mainnet's shard is `/data/32769`), with Docker,
`gcloud` allowed to write to the bucket, and access to github.com and crates.io for the build. Stop the node first: a
copy of a live SQLite file can be torn, and a read-only RocksDB reader does not follow a running writer. After the
`sunset_zq2` fork the state no longer changes, so stopping it loses nothing.

1. Build the image. Its build context is `state-export/` alone (clone the repository, or copy that directory without
   `target/`); RocksDB compiles from source, which takes about 5 to 10 minutes:

   ```bash
   docker build -t zil-state-export state-export
   ```

2. Export block N (`42940800` is mainnet's `sunset_zq2` height). `/data` is mounted read-only and the container has no
   network: the tool writes nothing to the node's directory (it opens `db.sqlite3` as immutable without a
   `db.sqlite3-wal`; with one, read-only without locks and with the WAL's index in memory, so it needs no
   `db.sqlite3-shm`). It prints the block's hash and state root and refuses a block that is not
   canonical. It walks the state with `--threads` (32 by default) reads in flight, as on a node's disk each trie node
   is a random read; it prints its progress every `--threads` of the 256 key prefixes. Mainnet's state of block
   40,172,400 (6.4M accounts), from a 2.4 GB database held in memory, took 2.5 minutes and 1.5 GB. RocksDB opens
   every SST file at once, more than Docker's default limit of open files, so the limit is raised as for the node
   itself:

   ```bash
   N=42940800
   mkdir -p ~/export
   docker run --rm --network none --ulimit nofile=1000000:1000000 -v /data:/data:ro -v ~/export:/out \
     zil-state-export /data/32769 $N /out/$N.ckpt
   ```

   The file is owned by root; `--user "$(id -u):$(id -g)"` writes it as you, if that user can read `/data`. Use it
   from the first run, or remove a root-owned `$N.ckpt` before rerunning with it.

3. Upload the export with its SHA-256 (the one published with the list) and the database. Upload `db.sqlite3-wal`
   whenever it exists: it can hold transactions not yet in `db.sqlite3`, and SQLite applies it when the database is
   opened from a directory holding both, under these names:

   ```bash
   B=gs://<bucket>/<prefix>
   (cd ~/export && sha256sum $N.ckpt | tee $N.ckpt.sha256)
   gcloud storage cp ~/export/$N.ckpt ~/export/$N.ckpt.sha256 $B/
   gcloud storage cp /data/32769/db.sqlite3 $B/
   [ -f /data/32769/db.sqlite3-wal ] && gcloud storage cp /data/32769/db.sqlite3-wal $B/
   ```

4. Compile the list from the downloaded files, as above, with `DB=<dir>/db.sqlite3 CHECKPOINT_FILE=$N.ckpt
   SNAPSHOT_BLOCK=$N`.

Without Docker: `(cd state-export && cargo build --release)` (it needs libclang), then
`state-export/target/release/zil-state-export <data_dir>/<shard_id> <N> <N>.ckpt` (after `ulimit -n 1000000`, which
needs a hard limit at least that high).

## Stages

`target/release/zil-snapshot <stage>` runs one stage; `all` runs them in order.

| Stage | Computes | Output |
|---|---|---|
| `checkpoint` | checks the checkpoint's state root against its block's in the database (needs `--db`), records the checkpoint file with its SHA-256, its state root and whether it decoded `accounts.tsv` (the later stages refuse a file it has not checked) and decodes every account of its state (`state.bincode`: key = `keccak256(address)`, nonce, balance, kind: EOA, EVM contract or Scilla contract) | `accounts.tsv`, `CHECKPOINT` |
| `ckpt-block` | checks that `accounts.tsv` is the checkpoint's state: the balances of probe accounts (deposit contract, escrow, zero address, four pools) at the snapshot block | |
| `validators` | the validator keys of the deposit contract's committee at the snapshot block | `validator_keys.json` |
| `staked-zils` | the entries of `staked_zils_001.bin` (after checking its SHA-256): source, destination, amount, payout block (the fork pays 100 entries per block from block 39,257,675) | `staked_zils.tsv` |
| `escrow` | the Zilliqa 2 escrow's balance (`balanceOf`) of every address ever credited: `Deposited` senders, `Released` legacy addresses and the staking payout's sources whose destination is the escrow (the fork credited them without an event) | `escrow_balances.tsv` |
| `deposit` | per validator key: stake, withdrawal queue, and whether a pool controls it; keys not controlled by a pool are owed to their control address | `direct_stake.tsv`, `pools.txt` |
| `pool-addrs`, `pools` | the pools and their liquid staking tokens, and every delegator's position: stake, unbonding withdrawals, unpaid rewards, token value (`balanceOf × getPrice`), and each pool's unpaid commission. Delegators are every address in the pools' staking events, staking history and the tokens' transfers; amounts are `eth_call`s made as the delegator | `pool_positions.tsv` |
| `reconcile` | per pool and in total: the ZIL the pools hold or are owed by the deposit contract, against the sum of all positions | `reconciliation.json` |
| `aggregate` | one entry per externally owned account: its native balance plus every staking and escrow amount owed to it | `snapshot.csv` |

**Rules** (`aggregate`): only externally owned accounts get entries, since every entry must be claimable by an
EIP-712 signature or a proof of the seed phrase, and a contract can do neither. Contract balances are not migrated,
except that the deposit contract's, the pools' and the escrow's holdings are attributed to the accounts they are owed
to; amounts these owe to a contract are excluded as well and listed in `excluded_contract_recipients.tsv`, and so is
everything held by or owed to the attacker addresses in `ATTACKER_ADDRESSES` (`src/stages/aggregate.rs`, kind
`attacker`); the zero address is excluded. All amounts are in wei (10⁻¹⁸ ZIL).

## Outputs

- `snapshot.csv`: the migration list, `keccak256(address),amountWei` per line, from which `merkle` builds the
  escrow's Merkle tree (below).
- `components.tsv`: the same entries split into balance, stake, unbonding, rewards, commission, token value and
  escrow, with the address where the compilation saw it (in staking positions, escrow records or the payout file).
- `reconciliation.json`, `aggregate_summary.json`: totals and checks; the reconciliation covers the source contracts'
  full holdings, including what they owe to contracts.
- `excluded_contract_recipients.tsv`: the staking and escrow amounts owed to contracts, and everything held by or
  owed to the attacker addresses, which are not in the list.
- `CHECKPOINT`, `SNAPSHOT_BLOCK`: the checkpoint file the list was compiled from, with its SHA-256, its checked state
  root and whether `accounts.tsv` was decoded from it (`decoded`, or `external` with `--accounts`), and the snapshot
  block.

## Merkle tree and proofs

The escrow (`../contracts/src/L1Escrow_v1.sol`) holds only the list's Merkle root, and each claim carries its proof.
The tree has two levels, so that a holder's proof follows from two small static files:

- **Leaf:** `keccak256(keccak256(abi.encode(key, amount)))`, OpenZeppelin's standard leaf.
- **Shards:** 4,096, one per 3-hex-digit prefix of the key. A shard's leaves are in key order, its root is a tree over
  them with sorted-pair hashing (an odd node at the end of a level moves up unchanged), and an empty shard's root is
  zero.
- **Root:** a tree over the 4,096 shard roots in prefix order. A proof is the path inside the shard followed by the
  12 hashes above it, and OpenZeppelin's `MerkleProof` verifies it as one path.

`merkle <snapshot.csv> <dir>` writes the files to publish with the list: `shards/<prefix>.csv` (the shard's rows of
the list, in key order; ~28 KB each), `top.txt` (the 4,096 shard roots, ~270 KB) and `root.json` (root, total, number
of entries, the list's SHA-256). The claim app bundles the directory (`app/merkle`) and reads one shard and `top.txt`; anyone can regenerate both from the
list. For the test compilation's 1,355,598 entries it takes about 2.5 s.

With `--components <components.tsv>` it also writes `components/<prefix>.csv`: where each entry's amount comes from
(`key,balance,stake,unbonding,rewards,commission,lst_value,escrow`, in wei), for the entries that are more than a
wallet balance, keyed like the list and without addresses. Each row's parts must add up to the entry's amount. The
root does not cover these files; the claim app shows a breakdown only when it adds up. For the test compilation that
is 98,178 rows, about 10 MB.

Holders check the published list with the same binary, which needs neither a checkpoint nor a Zilliqa node:

- `fetch <url> <dir>` downloads the published files from where `merkle`'s output was uploaded: `top.txt`, the 4,096
  shards and, if published, the 4,096 components files and `root.json` (~120 MB for the test compilation; 16
  downloads at a time). It retries a refused download for about four minutes, waiting longer after each refusal
  (up to a minute). If a download still fails, run the same command again: it keeps the files `<dir>` already holds
  of the same list (the same `top.txt`) and downloads the rest. Apart from the `--escrow`/`--eth-rpc` options below,
  it is the only step that needs the network.
- `verify <dir>`, offline: reads every shard (each must hold only 32-byte keys of its own prefix, in ascending
  order, with non-zero amounts), recomputes the shard roots and the root, and compares them with `top.txt`, which the
  claim app proves against, and with `root.json`'s root, total and entries. `--escrow <address> --eth-rpc <url>`
  also compares the root with the escrow's, and the total with the one that root was set with (the escrow's `RootSet`
  event; its `outstanding` moves with every claim); it is the only online option. It fails on any difference and
  takes about 2 s for the test compilation.
- `key <account>`, offline: an account's address and key (keccak256 of its 20-byte address), as JSON. The account
  is a `0x…` address, a legacy `zil1…` address (bech32, checksum checked) or a key. Every command that takes an
  account, such as `proof`, takes the same forms.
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
  escrow's `DOMAIN` and reports `proofPaid`: the escrow pays a proof once, so a proof it has paid fails with an error
  (its claim would revert with `ProofAlreadyPaid`), and a correction of an account that has claimed needs a new proof
  from the ZKP app, for another destination.

Anyone can also check a state file itself, a zq2 checkpoint or a `zil-state-export` file, with
`state-root <file> [--eth-rpc <url>]`. It recomputes the file's state root, checking every account's storage root on
the way, and prints the block, its hash and the root, to compare with the state root a block explorer or another node
shows for that block; `--eth-rpc` compares with a node's automatically. It proves that the file holds exactly that
block's state: a change to any account's nonce, balance, code or storage value changes the root. Without
`--eth-rpc`, exit 0 means only that the root was computed: the comparison is yours. For mainnet's 6.4 million
accounts it takes about 1.5 minutes and 1.7 GB of memory, plus a scratch file of about 1.8 GB in the system's temporary
directory (`TMPDIR` moves it, e.g. off a RAM-backed `/tmp`), removed when it finishes and left behind only if it is
killed.

## Results

Test compilations, each from the checkpoint it names:

| Snapshot block | Entries | Total ZIL | Excluded ZIL (recipients) | `snapshot.csv` SHA-256 |
|---|---|---|---|---|
| 39,567,600 (`039571200.ckpt`) | 1,355,598 | 20,335,162,057.891978817035917157 | 111,201,926.636361752589752708 (524 contracts, 1 attacker address) | `5efa7566dd0952f1da9f4cbecf1a49427f48bf2a5db4fa0d45f930203afc1ff8` |
| 40,086,000 (`040089600.ckpt`) | 1,355,698 | 20,352,590,867.608137094744891424 | 110,799,603.291386112388168882 (524 contracts, 1 attacker address) | `e3c6434ef1e1e037bed981ad96fca5989aa2684ee049701542831adf922f9156` |
| 40,172,400 (`040176000.ckpt`) | 1,355,804 | 20,353,788,756.508107038137219321 | 110,495,640.309203961690411948 (524 contracts, 1 attacker address) | `75ebb0953f96f4479dca2d6bc8ec03e9efa1beca0321e8fa1cf657cc13464cde` |

Every list in the table reconciles: the deposit contract's balance exactly, the staking pools' to within rounding. The
compilation stops if either check fails.
