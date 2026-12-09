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
      // a gateway's non-JSON error, e.g. its 503 while the relayer is out of service
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw StateError('The relayer is unavailable (HTTP ${response.statusCode}); submit with your wallet, or try again later.');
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
            : message,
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

  /// Whether the relayer can take a claim: it answers `GET /ready` with a success (it fails while the relayer's balance
  /// cannot pay for one more claim). The URL is `ready` resolved against [endpoint] (`/rpc` → `/ready`, `https://relayer.example/rpc` →
  /// `https://relayer.example/ready`).
  Future<bool> isAvailable({required String endpoint}) async {
    try {
      final client = _client ??= http.Client();
      final response = await client
          .get(readyUrl(endpoint))
          .timeout(const Duration(seconds: 10));
      return response.statusCode >= 200 && response.statusCode < 300;
    } on Object {
      return false;
    }
  }

  static Uri readyUrl(String endpoint) => Uri.parse(endpoint).resolve('ready');

  void dispose() {
    if (_ownsClient) _client?.close();
    _client = null;
  }
}
