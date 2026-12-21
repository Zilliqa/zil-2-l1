import 'dart:convert';

import 'package:http/http.dart' as http;

class ManualSubmissionService {
  ManualSubmissionService({http.Client? client})
    : _client = client,
      _ownsClient = client == null;

  http.Client? _client;
  final bool _ownsClient;

  Future<String> submit({
    required String endpoint,
    required String from,
    required String to,
    required String data,
  }) async {
    if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(from)) {
      throw const FormatException(
        'The transaction from must be an EVM address.',
      );
    }
    if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(to)) {
      throw const FormatException('The transaction to must be an EVM address.');
    }
    if (!RegExp(r'^0x(?:[0-9a-fA-F]{2})+$').hasMatch(data)) {
      throw const FormatException('The transaction data must be hex bytes.');
    }

    final client = _client ??= http.Client();
    final response = await client
        .post(
          Uri.parse(endpoint),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'zil_sendTransaction',
            'params': [
              {'from': from, 'to': to, 'data': data},
            ],
          }),
        )
        .timeout(const Duration(seconds: 150));

    final Object? payload;
    try {
      payload = jsonDecode(response.body);
    } on FormatException {
      // a gateway's own error page, e.g. its 502 or 503 while the relayer is down or restarting
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw StateError(
          'The relayer is unavailable (HTTP ${response.statusCode}); submit with your wallet, or try again later.',
        );
      }
      rethrow;
    }
    if (payload is! Map<String, dynamic>) {
      throw const FormatException('The submission RPC returned invalid JSON.');
    }
    if (payload['error'] case final Map<String, dynamic> error) {
      final message = error['message']?.toString();
      throw StateError(
        message == null || message.isEmpty
            ? 'The submission RPC rejected the transaction.'
            : readableRefusal(message),
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('Submission RPC returned HTTP ${response.statusCode}.');
    }

    final hash = payload['result'];
    if (hash is! String || !RegExp(r'^0x[0-9a-fA-F]{64}$').hasMatch(hash)) {
      throw const FormatException(
        'The submission RPC returned an invalid transaction hash.',
      );
    }
    return hash;
  }

  /// Whether the relayer at [endpoint] is up and relays to [chainId]: it answers `eth_chainId` with that chain's ID. A
  /// relayer for another chain (e.g. a Sepolia relayer behind a mainnet build) is reported as unavailable.
  Future<bool> isAvailable({required String endpoint, required int chainId}) async {
    try {
      final client = _client ??= http.Client();
      final response = await client
          .post(
            Uri.parse(endpoint),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'eth_chainId', 'params': []}),
          )
          .timeout(const Duration(seconds: 10));
      if (response.statusCode < 200 || response.statusCode >= 300) return false;
      final payload = jsonDecode(response.body);
      if (payload is! Map<String, dynamic>) return false;
      final result = payload['result'];
      if (result is! String || !RegExp(r'^0x[0-9a-fA-F]+$').hasMatch(result)) return false;
      return BigInt.parse(result.substring(2), radix: 16) == BigInt.from(chainId);
    } on Object {
      return false;
    }
  }

  /// The relayer's `web3_clientVersion` (e.g. `Zilliqa/v1.2.0-3-gabcdef0`); throws when it cannot be read.
  Future<String> clientVersion({required String endpoint}) async {
    final client = _client ??= http.Client();
    final response = await client
        .post(
          Uri.parse(endpoint),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'web3_clientVersion', 'params': []}),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('The relayer answered HTTP ${response.statusCode}.');
    }
    final payload = jsonDecode(response.body);
    final result = payload is Map<String, dynamic> ? payload['result'] : null;
    if (result is! String || result.isEmpty) {
      throw const FormatException('The relayer returned no client version.');
    }
    return result;
  }

  /// The relayer's refusal as the holder reads it: its freeze refusal (`claim is frozen until <unix seconds>`, the
  /// escrow's `frozenUntil` of the account) gets the time as a UTC date; any other message is kept as it is.
  static String readableRefusal(String message) {
    final frozen = RegExp(r'^claim is frozen until (\d+)$').firstMatch(message);
    final seconds = frozen == null ? null : int.tryParse(frozen.group(1)!);
    if (seconds == null) return message;
    final until = DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true).toIso8601String();
    return 'The escrow has frozen this account\'s claims until $until while a correction of its entitlement is pending; '
        'claim again after then.';
  }

  void dispose() {
    if (_ownsClient) _client?.close();
    _client = null;
  }
}
