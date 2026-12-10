import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../config.dart';
import '../models/entitlement_breakdown.dart';
import '../models/legacy_claim_calldata.dart';
import '../models/merkle_proof.dart';

/// What an account can claim from the escrow now, and the leaf its claim must carry.
class Entitlement {
  const Entitlement({
    required this.claimable,
    required this.leaf,
    required this.overridden,
    this.paused = false,
    this.proofPaid = false,
    this.breakdown,
  });

  /// The override's amount if the key has one, otherwise the leaf's amount, otherwise zero.
  final BigInt claimable;

  /// The leaf a claim carries: null for a key not in the list. A key with an override keeps it: the escrow ignores
  /// it then, but the relayer only accepts claims whose leaf is in the list.
  final LeafProof? leaf;

  /// The key has an override: it has claimed (amount 0) or governance corrected it.
  final bool overridden;

  /// The escrow's guardian paused the claims; they resume once governance unpauses them.
  final bool paused;

  /// The escrow has paid the legacy claim's proof the entitlement was read with, and refuses it from now on: a
  /// correction of the account is claimed with a new proof, for another destination.
  final bool proofPaid;

  /// Where the list entry's amount comes from, for an entry that is more than a wallet balance; null otherwise, and
  /// when the app was built without the components files.
  final EntitlementBreakdown? breakdown;
}

/// The escrow could not be read (the RPC endpoint failed, timed out or answered something that is not a call's result):
/// the list files alone still say what the list holds for an account ([EntitlementService.listEntry]).
class EscrowUnreachable implements Exception {
  const EscrowUnreachable(this.cause);

  final Object cause;

  /// The cause's message: the claim flow shows it as before.
  @override
  String toString() => cause.toString();
}

/// The escrow has no root yet: claims are not open. The list files alone still say what the list holds for an account
/// ([EntitlementService.listEntry]).
class RootNotSet implements Exception {
  const RootNotSet();

  @override
  String toString() => 'Claims are not open yet: the escrow has no root.';
}

abstract interface class EntitlementReader {
  /// The account's entitlement: its leaf, checked against the escrow's root, and the escrow's state. With [proof],
  /// the ZKP app's calldata of a legacy account's claim, it also says whether the escrow has paid that proof.
  Future<Entitlement> fetch({required String account, LegacyClaimCalldata? proof});

  /// The leaf a claim of the account carries, from the list files alone (no RPC): null for a key not in the list.
  Future<LeafProof?> leaf({required String account});

  void dispose();
}

/// Reads an account's entitlement from the list files bundled with the app (its shard and the top file, from the
/// files anyone can regenerate with `zil-snapshot merkle`) and the escrow's state: its root, which the files must lead
/// to, and the key's override.
class EntitlementService implements EntitlementReader {
  EntitlementService({
    required this.rpcUrl,
    required this.escrowAddress,
    AssetBundle? bundle,
    http.Client? client,
  }) : _bundle = bundle ?? rootBundle,
       _client = client ?? http.Client(),
       _ownsClient = client == null;

  /// The service for the escrow the app is built for ([EscrowConfig]) and the list files bundled with it.
  factory EntitlementService.ofEscrow() => EntitlementService(
    rpcUrl: EscrowConfig.rpcUrl,
    escrowAddress: EscrowConfig.address,
  );

  static const _rootSelector = 'ebf0c717';
  static const _overrideSelector = '23aa34a4';
  static const _pausedSelector = '5c975abb';

  /// proofPaid(uint256[4]), called with a proof's four public inputs
  static const _proofPaidSelector = 'fde53bfb';

  final String rpcUrl;
  final String escrowAddress;

  /// Holds the list files as assets, in the directory `zil-snapshot merkle` writes: `merkle/shards/<prefix>.csv` and
  /// `merkle/top.txt`.
  final AssetBundle _bundle;
  final http.Client _client;
  final bool _ownsClient;
  int _requestId = 0;

  @override
  Future<Entitlement> fetch({required String account, LegacyClaimCalldata? proof}) async {
    final key = MerkleProof.accountKey(account);
    final shard = MerkleProof.shardName(MerkleProof.shardOf(key));
    final List<String> results;
    try {
      results = await Future.wait([
        _call('0x$_rootSelector'),
        _call('0x$_overrideSelector${MerkleProof.toHex(key).substring(2)}'),
        _call('0x$_pausedSelector'),
        if (proof != null) _call('0x$_proofPaidSelector${proof.publicInputs}'),
      ]);
    } on Object catch (error) {
      throw EscrowUnreachable(error);
    }
    final paused = BigInt.parse(results[2].substring(2), radix: 16) != BigInt.zero;
    final proofPaid = proof != null && BigInt.parse(results[3].substring(2), radix: 16) != BigInt.zero;
    final root = MerkleProof.fromHex(results[0]);
    if (root.every((b) => b == 0)) {
      throw const RootNotSet();
    }
    final top = await _loadTop();
    if (MerkleProof.toHex(top.root) != MerkleProof.toHex(root)) {
      throw StateError('The app\'s list files do not match the escrow\'s root.');
    }
    final leaf = await _leafOf(key);

    final override = MerkleProof.fromHex(results[1]);
    if (override.length != 64) {
      throw const FormatException('The escrow returned an invalid override.');
    }
    final breakdown = leaf == null ? null : await _breakdown(shard, MerkleProof.toHex(key), leaf.amount);
    if (override[63] != 0) {
      final amount = BigInt.parse(MerkleProof.toHex(override.sublist(0, 32)).substring(2), radix: 16);
      return Entitlement(
        claimable: amount,
        leaf: leaf,
        overridden: true,
        paused: paused,
        proofPaid: proofPaid,
        breakdown: breakdown,
      );
    }
    return Entitlement(
      claimable: leaf?.amount ?? BigInt.zero,
      leaf: leaf,
      overridden: false,
      paused: paused,
      proofPaid: proofPaid,
      breakdown: breakdown,
    );
  }

  /// The account's entry from the list files alone, without the escrow: its leaf amount and breakdown, with neither a
  /// claim nor a correction taken into account, and the files checked against their own top file only, not against the
  /// escrow's root. For when the escrow cannot be read ([EscrowUnreachable]) or has no root yet ([RootNotSet]).
  Future<Entitlement> listEntry({required String account}) async {
    final key = MerkleProof.accountKey(account);
    final shard = MerkleProof.shardName(MerkleProof.shardOf(key));
    final leaf = await _leafOf(key);
    return Entitlement(
      claimable: leaf?.amount ?? BigInt.zero,
      leaf: leaf,
      overridden: false,
      breakdown: leaf == null ? null : await _breakdown(shard, MerkleProof.toHex(key), leaf.amount),
    );
  }

  @override
  Future<LeafProof?> leaf({required String account}) => _leafOf(MerkleProof.accountKey(account));

  Future<LeafProof?> _leafOf(Uint8List key) async {
    final shard = MerkleProof.shardName(MerkleProof.shardOf(key));
    final top = await _loadTop();
    final shardCsv = await _bundle.loadString('merkle/shards/$shard.csv');
    return MerkleProof.proveAsync(key: key, shardCsv: shardCsv, top: top);
  }

  /// The tree over the top file's shard roots, read and hashed once per bundle: the app's lookups (the landing page's
  /// check and the claim flow's, each with its own service) share it. A failed load is not kept.
  Future<MerkleLevels> _loadTop() {
    final bundle = _bundle;
    if (_topLevels[bundle] case final cached?) return cached;
    Future<MerkleLevels> loading() async =>
        MerkleProof.levelsAsync(MerkleProof.parseTop(await bundle.loadString('merkle/top.txt')));
    final top = loading();
    _topLevels[bundle] = top;
    top.then<void>((_) {}, onError: (Object _) {
      if (identical(_topLevels[bundle], top)) _topLevels[bundle] = null;
    });
    return top;
  }

  static final _topLevels = Expando<Future<MerkleLevels>>('top tree');

  /// The entry's breakdown from `merkle/components/<shard>.csv`; null when it has none, and when the app was built
  /// without the components files (the lookup does not depend on them).
  Future<EntitlementBreakdown?> _breakdown(String shard, String keyHex, BigInt total) async {
    try {
      final csv = await _bundle.loadString('merkle/components/$shard.csv');
      return EntitlementBreakdown.find(csv: csv, keyHex: keyHex.toLowerCase(), total: total);
    } on Object {
      return null;
    }
  }

  Future<String> _call(String data) async {
    final response = await _client
        .post(
          Uri.parse(rpcUrl),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': ++_requestId,
            'method': 'eth_call',
            'params': [
              {'to': escrowAddress, 'data': data},
              'latest',
            ],
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('RPC returned HTTP ${response.statusCode}.');
    }
    final payload = jsonDecode(response.body);
    if (payload is! Map<String, dynamic>) {
      throw const FormatException('RPC returned an invalid response.');
    }
    if (payload['error'] case final Map<String, dynamic> error) {
      throw StateError(error['message']?.toString() ?? 'The RPC request failed.');
    }
    final result = payload['result'];
    if (result is! String || !RegExp(r'^0x([0-9a-fA-F]{64})+$').hasMatch(result)) {
      throw const FormatException('RPC returned an invalid value.');
    }
    return result;
  }

  @override
  void dispose() {
    if (_ownsClient) _client.close();
  }
}
