# ZIL migration: how to verify the migration list

## What you check

The migration is correct when the Merkle root the escrow on Ethereum holds is the root of the migration list that
Zilliqa 2's state at block 42,940,800 yields. The script `scripts/verify-migration-list.sh` checks that in five steps,
each a link from one value to the next:

1. **The state file is Zilliqa 2's state at block 42,940,800:** its recomputed state root is the block's state root.
2. **The migration list is what that state yields:** you compile `snapshot.csv` (every account and its ZIL on
   Ethereum) and `components.tsv` (where each amount comes from) yourself, and they must be the published files byte
   for byte.
3. **The Merkle files are what that list yields:** the published shard files and sharded components, and the claim
   page's copy, must be what your list splits into.
4. **The shard files give the published Merkle root:** recomputed from the shard files alone, the root, total and
   number of entries must be the ones in `root.json`.
5. **The escrow holds that root:** the escrow's root and the total it was set with must be the published ones, and the
   timelock must have set them.

You need to trust neither Zilliqa nor any file it publishes. The script prints every value it compares in full, with
where it came from, and each step names an outside source to check it against yourself. It uses `zil-snapshot` only
where a calculation needs it (recomputing a state root, compiling the list, building and reading Merkle trees,
downloading the claim page's files). Every comparison is in the script itself, with `sha256sum`, `diff`, `curl` and
`jq`, and every line of it carries a comment that says what it does: read it before you run it.

## The Merkle tree

The escrow pays a claim only with a proof that leads to the root it holds (it checks proofs with OpenZeppelin's
`MerkleProof`), so the root fixes every account's amount. This section describes the tree exactly, so that you can
compute the root from the migration list, `snapshot.csv`, with your own code instead of `zil-snapshot`.

```mermaid
flowchart BT
    l1["leaf 1"] --> t0
    l2["leaf 2"] --> t0
    ln["…"] --> t0
    ll["last leaf"] --> t0
    t0[/"shard 000's tree: the levels between<br/>its leaves, in key order, and its root"\] --> s0
    s0["shard 000 root"] --> top
    s1["shard 001 root"] --> top
    sd["…"] --> top
    sf["shard fff root"] --> top
    top[/"top tree: the 12 levels between<br/>the 4,096 shard roots, in prefix order, and the Merkle root"\] --> root
    root["Merkle root<br/>the escrow's root()"]
```

- **Key:** an account's key is `keccak256` of its 20-byte address. A row of `snapshot.csv` gives an account as its key
  (`0x` and 64 hex digits) or as its address (`0x` and 40 hex digits, or `zil1…`, the same 20 bytes in bech32).
- **Leaf:** `keccak256(keccak256(abi.encode(key, amount)))`: the 32-byte key followed by the amount in wei as a 32-byte
  big-endian number, hashed twice with `keccak256`.
- **Shards:** 4,096, one for each value of the key's first 3 hex digits (its first 12 bits), `000` to `fff`. A shard's
  leaves are ordered by key: not by leaf hash, and not in the order of `snapshot.csv`.
- **Shard root:** the leaves are paired from the left, and a pair hashes to `keccak256(smaller ‖ larger)`, the two
  32-byte hashes compared as numbers. An odd node at the end of a level moves up unchanged: it is neither paired with
  itself nor hashed alone. This repeats until one node is left. A shard without entries has a root of 32 zero bytes.
- **Merkle root:** the same pairing over the 4,096 shard roots in prefix order, 12 levels; a zero root is hashed like
  any other.

Three common choices give a different root: OpenZeppelin's JavaScript `StandardMerkleTree` sorts the leaves by hash,
Python's `hashlib.sha3_256` is SHA3-256, not `keccak256`, and some trees pair an odd node with itself.

### Reference implementation

`scripts/merkle_root.py`, 31 lines of Python with a comment above each, computes the root, the total and the number of
entries of `snapshot.csv`. Install the library for `keccak256` with `pip install pycryptodome`, and run
`python3 scripts/merkle_root.py snapshot.csv`; it takes about half a minute. The three values must be
`published/root.json`'s, and the root the escrow's.

```python
#!/usr/bin/env python3
# The Merkle root, total and number of entries of a migration list, computed without zil-snapshot: VERIFY.md, "The
# Merkle tree", describes the tree this builds. Usage: python3 scripts/merkle_root.py snapshot.csv
# Needs pycryptodome for keccak256: pip install pycryptodome
import sys
from Crypto.Hash import keccak


# keccak256, as in Solidity (not hashlib's sha3_256, which is SHA3-256)
def h(data):
    # the 32-byte hash of data
    return keccak.new(digest_bits=256, data=data).digest()


# the 20 bytes of a 0x address, or of a zil1 address (bech32; its checksum is not checked here)
def address(account):
    # a 0x address: its 40 hex digits
    if account.startswith('0x'):
        return bytes.fromhex(account[2:])
    # a zil1 address: its characters after 'zil1', without the 6 checksum characters, carry 5 bits each
    bits = 0
    for c in account[4:-6]:
        # the character's value in the bech32 alphabet, appended to the bits read so far
        bits = bits << 5 | 'qpzry9x8gf2tvdw0s3jn54khce6mua7l'.index(c)
    # 32 characters of 5 bits = 160 bits = 20 bytes
    return bits.to_bytes(20, 'big')


# the 4,096 shards, one per value of a key's first 3 hex digits, each a list of (key, amount)
shards = [[] for _ in range(4096)]
# every line of the list file given as the argument
for line in open(sys.argv[1]):
    # without the line break and surrounding spaces
    line = line.strip()
    # blank lines and # comments are not entries
    if not line or line.startswith('#'):
        continue
    # the account and its amount in wei
    account, amount = line.split(',')
    # a 32-byte key (0x and 64 hex digits) as it is; an address becomes its key, keccak256(address)
    key = bytes.fromhex(account[2:]) if len(account) == 66 else h(address(account))
    # into the shard of the key's first 3 hex digits
    shards[int(key.hex()[:3], 16)].append((key, int(amount)))


# the root of a tree over nodes: sorted-pair hashing, an odd node at the end of a level moves up unchanged
def root(nodes):
    # no nodes (a shard without entries): 32 zero bytes
    if not nodes:
        return bytes(32)
    # one level up at a time, until one node is left
    while len(nodes) > 1:
        # each pair p of neighbours hashes to keccak256(smaller || larger); a last node without a neighbour moves up
        nodes = [h(min(p) + max(p)) if len(p) == 2 else p[0] for p in (nodes[i:i + 2] for i in range(0, len(nodes), 2))]
    # the root
    return nodes[0]


# a leaf: keccak256(keccak256(abi.encode(bytes32 key, uint256 amount))), the amount as 32 big-endian bytes
def leaf(key, amount):
    # the two 32-byte words, hashed twice
    return h(h(key + amount.to_bytes(32, 'big')))


# each shard's root, over its leaves in key order (sorted() orders the (key, amount) pairs by key)
shard_roots = [root([leaf(key, amount) for key, amount in sorted(rows)]) for rows in shards]
# the Merkle root: the tree over the 4,096 shard roots in prefix order
print('root   ', '0x' + root(shard_roots).hex())
# the total in wei: the sum of all amounts
print('total  ', sum(amount for rows in shards for _, amount in rows))
# the number of entries
print('entries', sum(len(rows) for rows in shards))
```

To find where your own code departs from the tree, compare it level by level: the first row of
`published/shards/000.csv`, its `abi.encode`, its leaf, shard `000`'s root (the first line of `published/top.txt`)
and the Merkle root.

| Level | Value |
| --- | --- |
| first row of `published/shards/000.csv` | `0x000001bca0e67f6c9acc928958d2cddcbedc2e1fae2bd9e90840a0e6e7a24429,1000000000000000` |
| its `abi.encode(bytes32 key, uint256 amount)` | `0x000001bca0e67f6c9acc928958d2cddcbedc2e1fae2bd9e90840a0e6e7a2442900000000000000000000000000000000000000000000000000038d7ea4c68000` |
| its leaf | `0xb850dd7c061c0a8024351180226d2d4f22b352c584532a426c06f36da76d961a` |
| shard `000`'s root | `0xe65b5060baf05f66fddfac1a1be7da50552419da925406f77aacab80b4c8d515` |
| the Merkle root | `0xca090d101fbddcfd2e7fc39904314353f5b61682b2b2e01e84d46ce2c7873e78` |

`python3 scripts/merkle_root.py snapshot.csv` prints:

```
root    0xca090d101fbddcfd2e7fc39904314353f5b61682b2b2e01e84d46ce2c7873e78
total   20463874221283906477523325943
entries 1357874
```

## Setup

The reference implementation checks one link: the Merkle root against `snapshot.csv`. To check every link, from
Zilliqa 2's state at block 42,940,800 to the escrow's root, as the five steps under [What you check](#what-you-check)
list them, you need this setup and the script.

You need Linux or macOS with Rust (`cargo`), `curl`, `jq` and `bc`, about 35 GB of free disk space and 2 GB of memory.
Clone the repository at release v1.1.1, which holds the published Merkle files, build the tool, and set the names the downloads use:

```bash
git clone https://github.com/Zilliqa/zil-2-l1 && cd zil-2-l1 && git checkout v1.1.1
(cd snapshot && cargo build --release --locked)
N=42940800                                          # the snapshot block
STATE_URL=https://storage.googleapis.com/zq2-mainnet-checkpoint/zil-2-l1
DB_URL=https://storage.googleapis.com/zq2-mainnet-checkpoint/zil-2-l1/sqlite
LIST_URL=https://storage.googleapis.com/zq2-mainnet-checkpoint/zil-2-l1
ZIP=snapshot/merkle/files.zip
```

Download the files into the repository's directory, and unpack the zip into `published/`:

```bash
curl -fLO $STATE_URL/$N.ckpt
curl -fLO $DB_URL/db.sqlite3
curl -fL -O $LIST_URL/snapshot.csv -O $LIST_URL/components.tsv
curl -fLO https://raw.githubusercontent.com/Zilliqa/zq2/98a74f8642da502fec1e2088c8edb55f0c7be37b/blocked_recipients/staked_zils_001.bin
unzip -o $ZIP -d published
```

| File | What it is | Checked in |
| --- | --- | --- |
| `$N.ckpt` | the state file: every Zilliqa 2 account at block N | Step 1 |
| `db.sqlite3` | a Zilliqa 2 node's blocks and logs (about 29 GB) | Step 2, against the state file |
| `snapshot.csv`, `components.tsv` | the published migration list and its components | Step 2 |
| `staked_zils_001.bin` | the Zilliqa 1 staking payout, from the zq2 repository | Step 2: the compilation refuses any file but the one with SHA-256 `f7431f69…322d18` |
| `published/` | `CHECKPOINT`, `shards/`, `components/`, `top.txt`, `root.json` | Steps 1 to 5 |

## Run the script

Read `scripts/verify-migration-list.sh` first. Then run all five steps:

```bash
N=42940800 ESCROW=0x2E669BAFbfcD5Ac83DD87C00430d4E3E9CAB4DdD ESCROW_BLOCK=26549542 \
TIMELOCK=0x4b75fA2aD23A60cC9063BC886A36799711eEF058 ETH_RPC=https://gateway.tenderly.co/public/mainnet \
ETHERSCAN=https://etherscan.io TEST_ACCOUNTS=0 scripts/verify-migration-list.sh
```

| Setting | What it is |
| --- | --- |
| `N` | the snapshot block; the state file is `$N.ckpt` |
| `ESCROW` | the escrow |
| `ESCROW_BLOCK` | the block the escrow was deployed in, where step 5 starts searching for the root; Etherscan shows it in the transaction that created the escrow |
| `TIMELOCK` | the timelock, the only account that can set the escrow's root |
| `ETH_RPC` | an endpoint of the escrow's chain that answers log searches over old blocks; endpoints that drop old history refuse step 5's search |
| `ETHERSCAN` | Etherscan for the escrow's chain, for the links the script prints |
| `TEST_ACCOUNTS` | `1` appends the 92 test accounts of `TESTING.md` to your list in step 3, for the Sepolia test; `0` leaves the list as compiled |

It takes about 10 minutes, most of it recomputing the state root in step 1 and compiling the list in step 2. Give step
numbers to run only those, for example `scripts/verify-migration-list.sh 4 5`; step 3 needs step 2's compilation in
`snapshot/out/`.

Each step prints the values it compares in full, each with its source, then `same` or `DIFFERENT`, and ends with a
one-line verdict: `PASS:` and what the step proves, or `FAIL`. The last line says whether all checks passed. The
tools' own progress messages go to `verify.log`; if a tool fails, the script stops and shows the end of that log.

## Step 1: the state file against Zilliqa 2

**Proves:** the state file holds exactly Zilliqa 2's state at block 42,940,800, and it is the file the migration list
was compiled from.

**Compares:**

- the state file's SHA-256 (`sha256sum`) with the one `published/CHECKPOINT` records;
- the state root `zil-snapshot state-root` recomputes from every account and its storage with the one
  `published/CHECKPOINT` records, and with block 42,940,800's state root, which the script asks Zilliqa 2's RPC for
  with `curl`;
- the block hash the state file records with block 42,940,800's hash on Zilliqa 2.

A change to any account's balance, nonce, code or storage value changes the state root.

**Check it yourself:** [block 42,940,800 on Otterscan](https://otterscan.zilliqa.com/block/42940800) shows the block's
hash and state root; they must be the ones the script printed.

## Step 2: the migration list against the state file

**Proves:** the published migration list and its components are exactly what the state file yields.

**Compares:** the SHA-256 of the `snapshot.csv` and `components.tsv` you compile with `snapshot/compile.sh` against the
published files', and the state file your compilation read against the one `published/CHECKPOINT` records.

`snapshot/compile.sh` stops with an error if any of its own checks fails, so a list it writes has passed them all:

- **State file:** its state root must be block 42,940,800's in `db.sqlite3`, and the block's hash must match.
- **Wallet balances:** every externally owned account in the state file gets its balance.
- **Deposit contract:** the validators' stake and pending withdrawals must add up to the contract's balance, to the wei.
- **Zilliqa 2 escrow:** the balances of all accounts ever credited must add up to its balance, to the wei.
- **Delegation pools:** the delegators' positions must add up to what each pool holds or is owed, to within rounding
  (`snapshot/out/reconciliation.json`).
- **Exclusions:** only amounts held by or owed to contracts, and everything of the two attacker addresses in
  `ATTACKER_ADDRESSES` (`snapshot/src/stages/aggregate.rs`), are left out; each is listed in
  `snapshot/out/excluded_contract_recipients.tsv`.

**Check it yourself:** the rules for what is in the list are in `snapshot/README.md`.

## Step 3: the Merkle files against the migration list

**Proves:** the published shard files and sharded components, and the claim page's copy, are exactly what your list
yields.

**Compares:** `zil-snapshot merkle` splits your list and components into 4,096 shard files and 4,096 components files in
`mine/`, by the first three hex digits of each account's key; it stops if any account's components do not add up to its
amount. `zil-snapshot fetch` downloads the claim page's copy into `page/`. `diff -r` then compares `mine/` with
`published/` and with `page/`, file by file, and the script prints the number of files that differ: none, or the step
fails.

**Check it yourself:** `diff -rq mine published` and `diff -rq mine page` list any file that differs. The Merkle root
covers only the shard files; the components are checked here and nowhere else.

## Step 4: the shard files against the Merkle root

**Proves:** the published shard files give the published Merkle root, total and number of entries, and the root belongs
to your list.

**Compares:** `zil-snapshot verify` recomputes the 4,096 shard roots and the Merkle root from the shard files alone; the
script compares the root, the total and the number of entries with `published/root.json`, reports whether the shard
roots equal `top.txt` (the claim page proves every claim against it), and compares the SHA-256 of `snapshot.csv` with
the one `root.json` records.

**Check it yourself:** compute the root, total and number of entries from `snapshot.csv` with your own code, as
[The Merkle tree](#the-merkle-tree) describes.

## Step 5: the Merkle root against the escrow

**Proves:** the escrow on Ethereum holds the published Merkle root, set by the timelock with the published total.

**Compares:** the script asks `ETH_RPC` with `curl` for the escrow's `root()` and for its `RootSet` event, which records
who set the root, the root and the total. The root must be `root.json`'s, the event's total `root.json`'s total, and
its sender the timelock. Compare the total with the event, not with the escrow's `outstanding()`, which falls with
every claim. Until the timelock sets the root, the escrow's root is zero: the step then prints `NOT SET YET` instead of
a verdict, the last line says that the escrow's root is not set yet, and the script exits with code 2.

**Check it yourself:** [the escrow on Etherscan](https://etherscan.io/address/0x2E669BAFbfcD5Ac83DD87C00430d4E3E9CAB4DdD#readProxyContract),
Contract, then Read as Proxy, shows `root`; the script also prints the link of the transaction that set it.

## If a step fails

A `DIFFERENT` line names both values and their sources: the step's claim does not hold for that value, and the
migration list cannot be trusted until it is explained. A tool that stops with an error is shown with the end of
`verify.log`. If `zil-snapshot fetch` stops with `a download failed`, the claim page is limiting downloads: run the
script again after a few minutes, it keeps the files already downloaded.

## Full output

The run of 21 December 2026, with the command above, before the timelock set the escrow's root: step 5 prints
`NOT SET YET` and the script exits with code 2. Every other value must be the same in your run.

```
Step 1: the state file against Zilliqa 2
  state file's SHA-256       c6eb9c03369441f06098ca3d2aca4488a4e42420f398ef7992f5ae6b82880eaa  (sha256sum 42940800.ckpt)
                             c6eb9c03369441f06098ca3d2aca4488a4e42420f398ef7992f5ae6b82880eaa  (published/CHECKPOINT)
                             same
  recomputing the state root from every account and its storage (a few minutes) ...
  accounts in the state file 6444830  (zil-snapshot state-root)
  state root                 0xf3078f52befc74751495d55c56352ebc987fa1b6deb5ebe72e42cab6bc6654d4  (recomputed: zil-snapshot state-root 42940800.ckpt)
                             0xf3078f52befc74751495d55c56352ebc987fa1b6deb5ebe72e42cab6bc6654d4  (published/CHECKPOINT)
                             same
                             0xf3078f52befc74751495d55c56352ebc987fa1b6deb5ebe72e42cab6bc6654d4  (recomputed)
                             0xf3078f52befc74751495d55c56352ebc987fa1b6deb5ebe72e42cab6bc6654d4  (block 42940800 on https://api.zilliqa.com)
                             same
  block hash                 0x91fc22abc3ab0ee8bccc96e18fe084e734f28d7a7056ef834c8af9471e7200fc  (recorded in 42940800.ckpt)
                             0x91fc22abc3ab0ee8bccc96e18fe084e734f28d7a7056ef834c8af9471e7200fc  (block 42940800 on https://api.zilliqa.com)
                             same
  check it yourself: https://otterscan.zilliqa.com/block/42940800 shows the block's hash and state root
  PASS: the state file is Zilliqa 2's state at block 42940800, and the list was compiled from it.

Step 2: the migration list and its components against the state file
  compiling the migration list from the state file and db.sqlite3 (a few minutes) ...
  migration list's SHA-256   d06a17a89ced7588c5b5af5a2da1c043614a65ff9b00bee5a595ecc43c14cdee  (yours: snapshot/out/snapshot.csv)
                             d06a17a89ced7588c5b5af5a2da1c043614a65ff9b00bee5a595ecc43c14cdee  (published: snapshot.csv)
                             same
  components' SHA-256        ebfe22b33fe8335d6b57a338b1dc7de9189edfb4f1bc44aa728ba364d6821e07  (yours: snapshot/out/components.tsv)
                             ebfe22b33fe8335d6b57a338b1dc7de9189edfb4f1bc44aa728ba364d6821e07  (published: components.tsv)
                             same
  state file's SHA-256       c6eb9c03369441f06098ca3d2aca4488a4e42420f398ef7992f5ae6b82880eaa  (yours: snapshot/out/CHECKPOINT)
                             c6eb9c03369441f06098ca3d2aca4488a4e42420f398ef7992f5ae6b82880eaa  (published: published/CHECKPOINT)
                             same
  accounts in the list       1357874  (wc -l snapshot/out/snapshot.csv)
  PASS: the published migration list and components are exactly what the state file yields.

Step 3: the shard files and sharded components against the migration list
  published/                 identical to mine/: 4096 shard files, 4096 components files, top.txt, root.json  (diff -r mine published)
  page/                      identical to mine/: 4096 shard files, 4096 components files, top.txt, root.json  (diff -r mine page)
  PASS: the published Merkle files and the claim page's copy are exactly what your list yields.

Step 4: the shard files against top.txt and root.json
  Merkle root                0xca090d101fbddcfd2e7fc39904314353f5b61682b2b2e01e84d46ce2c7873e78  (recomputed from published/shards)
                             0xca090d101fbddcfd2e7fc39904314353f5b61682b2b2e01e84d46ce2c7873e78  (published/root.json)
                             same
  total                      20463874221283906477523325943  (recomputed)
                             20463874221283906477523325943  (published/root.json)
                             same
                             20463874221.283906477523325943 ZIL  (the total in ZIL)
  entries                    1357874  (recomputed)
                             1357874  (published/root.json)
                             same
  shard roots                all 4,096 equal top.txt  (zil-snapshot verify)
  list's SHA-256             d06a17a89ced7588c5b5af5a2da1c043614a65ff9b00bee5a595ecc43c14cdee  (sha256sum snapshot.csv)
                             d06a17a89ced7588c5b5af5a2da1c043614a65ff9b00bee5a595ecc43c14cdee  (published/root.json)
                             same
  PASS: the published shard files give the published Merkle root, total and entries, for your list.

Step 5: the Merkle root against the escrow
  Merkle root                0x0000000000000000000000000000000000000000000000000000000000000000  (the escrow's root() on https://gateway.tenderly.co/public/mainnet)
  NOT SET YET: the timelock has not set the escrow's root; run step 5 again after it has

All checks passed (steps 1 2 3 4 5), except that the escrow's root is not set yet.
```
