import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../config.dart';
import '../models/merkle_proof.dart';

/// What an account can claim from the escrow now, and the leaf its claim must carry.
class Entitlement {
  const Entitlement({
    required this.claimable,
    required this.leaf,
    required this.overridden,
    this.paused = false,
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
}

abstract interface class EntitlementReader {
  Future<Entitlement> fetch({required String account});

  void dispose();
}

/// Reads an account's entitlement from the published list files (its shard and the top file, the same files anyone
/// can regenerate with `zil-snapshot merkle`) and the escrow's state: its root, which the files must lead to, and
/// the key's override.
class EntitlementService implements EntitlementReader {
  EntitlementService({
    required this.rpcUrl,
    required this.escrowAddress,
    required this.listUrl,
    http.Client? client,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  /// The service for the escrow and the list files the app is built for ([EscrowConfig]).
  factory EntitlementService.ofEscrow() => EntitlementService(
    rpcUrl: EscrowConfig.rpcUrl,
    escrowAddress: EscrowConfig.address,
    listUrl: EscrowConfig.listUrl,
  );

  static const _rootSelector = 'ebf0c717';
  static const _overrideSelector = '23aa34a4';
  static const _pausedSelector = '5c975abb';

  final String rpcUrl;
  final String escrowAddress;

  /// Where `shards/<prefix>.csv` and `top.txt` are published.
  final String listUrl;
  final http.Client _client;
  final bool _ownsClient;
  List<Uint8List>? _top;
  int _requestId = 0;

  @override
  Future<Entitlement> fetch({required String account}) async {
    final key = MerkleProof.accountKey(account);
    final shard = MerkleProof.shardName(MerkleProof.shardOf(key));
    final results = await Future.wait([
      _call('0x$_rootSelector'),
      _call('0x$_overrideSelector${MerkleProof.toHex(key).substring(2)}'),
      _get('$listUrl/shards/$shard.csv'),
      _top == null ? _get('$listUrl/top.txt') : Future.value(''),
      _call('0x$_pausedSelector'),
    ]);
    final paused = BigInt.parse(results[4].substring(2), radix: 16) != BigInt.zero;
    final root = MerkleProof.fromHex(results[0]);
    if (root.every((b) => b == 0)) {
      throw StateError('Claims are not open yet: the escrow has no root.');
    }
    final top = _top ?? MerkleProof.parseTop(results[3]);
    if (MerkleProof.toHex(MerkleProof.rootOf(top)) != MerkleProof.toHex(root)) {
      throw StateError('The published list files do not match the escrow\'s root.');
    }
    // cached only once it matches the root, so a stale top file (CDN lag) is fetched again on the next try
    _top = top;
    final leaf = MerkleProof.prove(key: key, shardCsv: results[2], shardRoots: top);

    final override = MerkleProof.fromHex(results[1]);
    if (override.length != 64) {
      throw const FormatException('The escrow returned an invalid override.');
    }
    if (override[63] != 0) {
      final amount = BigInt.parse(MerkleProof.toHex(override.sublist(0, 32)).substring(2), radix: 16);
      return Entitlement(claimable: amount, leaf: leaf, overridden: true, paused: paused);
    }
    return Entitlement(claimable: leaf?.amount ?? BigInt.zero, leaf: leaf, overridden: false, paused: paused);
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

  Future<String> _get(String url) async {
    final response = await _client.get(Uri.parse(url)).timeout(const Duration(seconds: 30));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('$url returned HTTP ${response.statusCode}.');
    }
    return response.body;
  }

  @override
  void dispose() {
    if (_ownsClient) _client.close();
  }
}
