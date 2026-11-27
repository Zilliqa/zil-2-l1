import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/network_balance.dart';

/// Reads an account's ETH balance.
abstract interface class AccountBalanceReader {
  Future<NetworkBalance> fetchBalance({required String address});

  void dispose();
}

class AccountBalanceService implements AccountBalanceReader {
  static const defaultRequestDelay = Duration(seconds: 1);

  AccountBalanceService({
    required this.rpcUrl,
    http.Client? client,
    this._requestDelay = defaultRequestDelay,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  final String rpcUrl;
  final Duration _requestDelay;
  final http.Client _client;
  final bool _ownsClient;
  int _requestId = 0;

  @override
  Future<NetworkBalance> fetchBalance({required String address}) async {
    try {
      await Future<void>.delayed(_requestDelay);
      final response = await _client
          .post(
            Uri.parse(rpcUrl),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({
              'jsonrpc': '2.0',
              'id': ++_requestId,
              'method': 'eth_getBalance',
              'params': [address, 'latest'],
            }),
          )
          .timeout(const Duration(seconds: 15));

      if (response.statusCode < 200 || response.statusCode >= 300) {
        return NetworkBalance.failure(
          'RPC returned HTTP ${response.statusCode}.',
        );
      }

      final payload = jsonDecode(response.body);
      if (payload is! Map<String, dynamic>) {
        return const NetworkBalance.failure(
          'RPC returned an invalid response.',
        );
      }
      if (payload['error'] case final Map<String, dynamic> error) {
        return NetworkBalance.failure(
          error['message']?.toString() ?? 'The RPC request failed.',
        );
      }

      final result = payload['result'];
      if (result is! String || !RegExp(r'^0x[0-9a-fA-F]+$').hasMatch(result)) {
        return const NetworkBalance.failure(
          'RPC returned an invalid account balance.',
        );
      }

      return NetworkBalance.success(
        BigInt.parse(result.substring(2), radix: 16),
      );
    } on Object catch (error) {
      return NetworkBalance.failure('Could not query RPC: $error');
    }
  }

  @override
  void dispose() {
    if (_ownsClient) _client.close();
  }
}
