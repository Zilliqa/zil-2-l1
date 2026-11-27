import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:claim_app/models/network_balance.dart';
import 'package:claim_app/services/account_balance_service.dart';

void main() {
  test('reads and parses the RPC chain ID', () async {
    late http.Request capturedRequest;
    final service = AccountBalanceService(
      client: MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x8001'}),
          200,
        );
      }),
    );

    final chainId = await service.fetchChainId(rpcUrl: 'https://rpc.example');

    expect(capturedRequest.url.toString(), 'https://rpc.example');
    expect(jsonDecode(capturedRequest.body), {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'eth_chainId',
      'params': [],
    });
    expect(chainId, 32769);
  });

  test('waits one second before sending the RPC request', () async {
    var requestSent = false;
    final service = AccountBalanceService(
      client: MockClient((_) async {
        requestSent = true;
        return http.Response(
          jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x1'}),
          200,
        );
      }),
    );

    final stopwatch = Stopwatch()..start();
    final request = service.fetchBalance(
      rpcUrl: 'https://rpc.example',
      address: '0x1234',
    );

    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(requestSent, isFalse);
    await request;
    stopwatch.stop();

    expect(requestSent, isTrue);
    expect(stopwatch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 1)));
  });

  test('requests the latest EVM balance and parses wei exactly', () async {
    late http.Request capturedRequest;
    final service = AccountBalanceService(
      requestDelay: Duration.zero,
      client: MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'result': '0xDE0B6B3A7640000',
          }),
          200,
        );
      }),
    );

    final balance = await service.fetchBalance(
      rpcUrl: 'https://rpc.example',
      address: '0x1234',
    );

    expect(capturedRequest.url.toString(), 'https://rpc.example');
    expect(jsonDecode(capturedRequest.body), {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'eth_getBalance',
      'params': ['0x1234', 'latest'],
    });
    expect(balance.wei, BigInt.from(10).pow(18));
    expect(balance.formattedAmount('ETH'), '1 ETH');
  });

  test('reports RPC errors instead of presenting a balance', () async {
    final service = AccountBalanceService(
      requestDelay: Duration.zero,
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'error': {'code': -32000, 'message': 'rate limit exceeded'},
          }),
          200,
        ),
      ),
    );

    final result = await service.fetchBalance(
      rpcUrl: 'https://rpc.example',
      address: '0x1234',
    );

    expect(result.succeeded, isFalse);
    expect(result.wei, isNull);
    expect(result.error, 'rate limit exceeded');
    expect(result.formattedAmount('ETH'), 'Unavailable');
  });

  test('formats fractional ether without floating point rounding', () {
    final balance = NetworkBalance.success(
      BigInt.from(25) * BigInt.from(10).pow(17),
    );

    expect(balance.formattedAmount('ETH'), '2.5 ETH');
  });
}
