import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/network_balance.dart';

abstract interface class AccountBalanceReader {
  Future<int> fetchChainId({required String rpcUrl});

  Future<NetworkBalance> fetchBalance({
    required String rpcUrl,
    required String address,
  });

  void dispose();
}

class AccountBalanceService implements AccountBalanceReader {
  static const defaultRequestDelay = Duration(seconds: 1);

  AccountBalanceService({
    http.Client? client,
    this._requestDelay = defaultRequestDelay,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  final Duration _requestDelay;
  final http.Client _client;
  final bool _ownsClient;
  int _requestId = 0;

  @override
  Future<int> fetchChainId({required String rpcUrl}) async {
    final response = await _client
        .post(
          Uri.parse(rpcUrl),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': ++_requestId,
            'method': 'eth_chainId',
            'params': [],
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
    if (result is! String || !RegExp(r'^0x[0-9a-fA-F]+$').hasMatch(result)) {
      throw const FormatException('RPC returned an invalid chain ID.');
    }
    return int.parse(result.substring(2), radix: 16);
  }

  @override
  Future<NetworkBalance> fetchBalance({
    required String rpcUrl,
    required String address,
  }) async {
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
