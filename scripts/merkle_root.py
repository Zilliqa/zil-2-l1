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
