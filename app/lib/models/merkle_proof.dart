import 'dart:typed_data';

import 'package:pointycastle/digests/keccak.dart';

/// The Merkle tree of the Ethereum escrow (L1Escrow), as `zil-snapshot merkle` builds it (snapshot/src/merkle.rs):
///
/// - leaf: keccak256(keccak256(abi.encode(key, amount))), key = keccak256(address);
/// - 4,096 shards by the key's first 12 bits; a shard's leaves in key order, hashed in sorted pairs, an odd node
///   moving up unchanged, an empty shard's root zero;
/// - the root: a tree over the 4,096 shard roots in prefix order.
///
/// A proof is the path inside the shard followed by the 12 hashes above it. The claim page computes it from the
/// account's shard file and the top file (the shard roots), and checks that both lead to the escrow's root.
class MerkleProof {
  const MerkleProof._();

  static const shards = 4096;

  static Uint8List keccak256(List<int> data) =>
      KeccakDigest(256).process(Uint8List.fromList(data));

  /// keccak256 of an address's 20 bytes: the migration list's key.
  static Uint8List accountKey(String address) {
    final bytes = fromHex(address);
    if (bytes.length != 20) {
      throw FormatException('Not an EVM address: $address');
    }
    return keccak256(bytes);
  }

  static int shardOf(Uint8List key) => (key[0] << 4) | (key[1] >> 4);

  static String shardName(int shard) => shard.toRadixString(16).padLeft(3, '0');

  static Uint8List leaf(Uint8List key, BigInt amount) =>
      keccak256(keccak256([...key, ...word(amount)]));

  static Uint8List pair(Uint8List a, Uint8List b) =>
      keccak256(_compare(a, b) <= 0 ? [...a, ...b] : [...b, ...a]);

  static List<Uint8List> _up(List<Uint8List> level) => [
    for (var i = 0; i < level.length; i += 2)
      i + 1 < level.length ? pair(level[i], level[i + 1]) : level[i],
  ];

  /// The root of a tree over [leaves]; zero for none.
  static Uint8List rootOf(List<Uint8List> leaves) {
    if (leaves.isEmpty) return Uint8List(32);
    var level = leaves;
    while (level.length > 1) {
      level = _up(level);
    }
    return level.first;
  }

  /// The sibling path of `leaves[index]`.
  static List<Uint8List> pathOf(List<Uint8List> leaves, int index) {
    final path = <Uint8List>[];
    var level = leaves;
    while (level.length > 1) {
      final sibling = index ^ 1;
      if (sibling < level.length) path.add(level[sibling]);
      level = _up(level);
      index ~/= 2;
    }
    return path;
  }

  /// Hashes between two yields to the event loop in the async variants: about 5 ms of keccak in a release web build,
  /// where the hashing runs on the UI thread.
  static const _hashesPerYield = 128;

  static Future<void> _yield() => Future<void>.delayed(Duration.zero);

  static Future<List<Uint8List>> _upAsync(List<Uint8List> level) async {
    final next = <Uint8List>[];
    for (var i = 0; i < level.length; i += 2) {
      next.add(i + 1 < level.length ? pair(level[i], level[i + 1]) : level[i]);
      if (next.length % _hashesPerYield == 0) await _yield();
    }
    return next;
  }

  /// The tree over [leaves], hashed once, yielding to the event loop as it hashes so that the UI keeps running.
  static Future<MerkleLevels> levelsAsync(List<Uint8List> leaves) async {
    final levels = [leaves];
    while (levels.last.length > 1) {
      levels.add(await _upAsync(levels.last));
    }
    return MerkleLevels._(levels);
  }

  /// OpenZeppelin's MerkleProof.verify.
  static bool verify(List<Uint8List> proof, Uint8List root, Uint8List leaf) {
    var hash = leaf;
    for (final p in proof) {
      hash = pair(hash, p);
    }
    return _compare(hash, root) == 0;
  }

  /// The rows of a shard file (`key,amount` per line), in key order as the file lists them.
  static List<(Uint8List, BigInt)> parseShard(String csv) => [
    for (final line in csv.split('\n'))
      if (line.trim().isNotEmpty)
        (
          fromHex(line.split(',')[0].trim()),
          BigInt.parse(line.split(',')[1].trim()),
        ),
  ];

  /// The 4,096 shard roots of the top file, one per line.
  static List<Uint8List> parseTop(String text) {
    final roots = [
      for (final line in text.split('\n'))
        if (line.trim().isNotEmpty) fromHex(line.trim()),
    ];
    if (roots.length != shards || roots.any((r) => r.length != 32)) {
      throw const FormatException('The top file must list 4,096 shard roots.');
    }
    return roots;
  }

  /// The account's amount and proof from its shard file and the top file, or null if the list does not hold the key.
  /// Throws if the shard file does not hash to its root in the top file.
  static LeafProof? prove({
    required Uint8List key,
    required String shardCsv,
    required List<Uint8List> shardRoots,
  }) {
    final shard = shardOf(key);
    final rows = parseShard(shardCsv);
    final leaves = [for (final (k, a) in rows) leaf(k, a)];
    if (_compare(rootOf(leaves), shardRoots[shard]) != 0) {
      throw StateError('Shard ${shardName(shard)} does not match the top file.');
    }
    final index = rows.indexWhere((row) => _compare(row.$1, key) == 0);
    if (index < 0) return null;
    return LeafProof(
      amount: rows[index].$2,
      proof: [...pathOf(leaves, index), ...pathOf(shardRoots, shard)],
    );
  }

  /// [prove] from the top file's tree ([levelsAsync] of its shard roots, which a caller hashes once for all its
  /// lookups), yielding to the event loop as it hashes so that the UI keeps running. The app's lookups use it.
  static Future<LeafProof?> proveAsync({
    required Uint8List key,
    required String shardCsv,
    required MerkleLevels top,
  }) async {
    final shard = shardOf(key);
    final rows = parseShard(shardCsv);
    final leaves = <Uint8List>[];
    for (final (k, a) in rows) {
      leaves.add(leaf(k, a));
      // two hashes a leaf
      if (leaves.length % (_hashesPerYield ~/ 2) == 0) await _yield();
    }
    final tree = await levelsAsync(leaves);
    if (_compare(tree.root, top.leaves[shard]) != 0) {
      throw StateError('Shard ${shardName(shard)} does not match the top file.');
    }
    final index = rows.indexWhere((row) => _compare(row.$1, key) == 0);
    if (index < 0) return null;
    return LeafProof(
      amount: rows[index].$2,
      proof: [...tree.pathOf(index), ...top.pathOf(shard)],
    );
  }

  static Uint8List word(BigInt value) {
    final out = Uint8List(32);
    var v = value;
    for (var i = 31; i >= 0 && v > BigInt.zero; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v >>= 8;
    }
    return out;
  }

  static Uint8List fromHex(String hex) {
    final h = hex.startsWith('0x') || hex.startsWith('0X') ? hex.substring(2) : hex;
    if (h.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(h)) {
      throw FormatException('Invalid hex: $hex');
    }
    return Uint8List.fromList([
      for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16),
    ]);
  }

  static String toHex(List<int> bytes) =>
      '0x${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';

  static int _compare(Uint8List a, Uint8List b) {
    for (var i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) return a[i] - b[i];
    }
    return a.length - b.length;
  }
}

/// A tree's levels, from its leaves up to its root ([MerkleProof.levelsAsync]): its root and any leaf's path without
/// hashing again.
class MerkleLevels {
  const MerkleLevels._(this._levels);

  final List<List<Uint8List>> _levels;

  List<Uint8List> get leaves => _levels.first;

  /// [MerkleProof.rootOf]: zero for no leaves.
  Uint8List get root => leaves.isEmpty ? Uint8List(32) : _levels.last.first;

  /// [MerkleProof.pathOf].
  List<Uint8List> pathOf(int index) => [
    for (var level = 0; level < _levels.length - 1; level++)
      if ((index >> level) ^ 1 case final sibling when sibling < _levels[level].length) _levels[level][sibling],
  ];
}

/// A leaf of the migration list and its Merkle proof up to the root.
class LeafProof {
  const LeafProof({required this.amount, required this.proof});

  final BigInt amount;
  final List<Uint8List> proof;

  List<String> get proofHex => [for (final p in proof) MerkleProof.toHex(p)];
}
