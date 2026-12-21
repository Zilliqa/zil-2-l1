import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:claim_app/services/manual_submission_service.dart';

void main() {
  test('sends from, to, and calldata through eth_sendTransaction', () async {
    late http.Request capturedRequest;
    final service = ManualSubmissionService(
      client: MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'result': '0x${List.filled(64, 'a').join()}',
          }),
          200,
        );
      }),
    );

    final hash = await service.submit(
      endpoint: 'https://rpc.example/manual',
      from: '0x${List.filled(40, '1').join()}',
      to: '0x${List.filled(40, '2').join()}',
      data: '0x12345678',
    );

    expect(capturedRequest.url.toString(), 'https://rpc.example/manual');
    expect(jsonDecode(capturedRequest.body), {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'zil_sendTransaction',
      'params': [
        {
          'from': '0x${List.filled(40, '1').join()}',
          'to': '0x${List.filled(40, '2').join()}',
          'data': '0x12345678',
        },
      ],
    });
    expect(capturedRequest.headers['content-type'], 'application/json');
    expect(hash, '0x${List.filled(64, 'a').join()}');
  });

  test('surfaces submission RPC errors', () async {
    final service = ManualSubmissionService(
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'error': {'code': -32000, 'message': 'transaction rejected'},
          }),
          200,
        ),
      ),
    );

    await expectLater(
      service.submit(
        endpoint: 'https://rpc.example/manual',
        from: '0x${List.filled(40, '1').join()}',
        to: '0x${List.filled(40, '2').join()}',
        data: '0x12345678',
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'transaction rejected',
        ),
      ),
    );
  });

  test('the relayer\'s freeze refusal shows its end as a date', () async {
    final service = ManualSubmissionService(
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'error': {'code': -32602, 'message': 'claim is frozen until 1800000000'},
          }),
          200,
        ),
      ),
    );

    await expectLater(
      service.submit(
        endpoint: 'https://rpc.example/manual',
        from: '0x${List.filled(40, '1').join()}',
        to: '0x${List.filled(40, '2').join()}',
        data: '0x12345678',
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('frozen'), contains('2027-01-15T08:00:00.000Z')),
        ),
      ),
    );
    expect(ManualSubmissionService.readableRefusal('nothing to claim'), 'nothing to claim');
  });

  test('a relayer that is down is reported as unavailable, not as bad JSON', () async {
    // the gateway's own answer while no relayer pod serves
    final service = ManualSubmissionService(client: MockClient((_) async => http.Response('no healthy upstream', 503)));
    await expectLater(
      service.submit(
        endpoint: 'https://rpc.example/manual',
        from: '0x${List.filled(40, '1').join()}',
        to: '0x${List.filled(40, '2').join()}',
        data: '0x12345678',
      ),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('relayer is unavailable (HTTP 503)'))),
    );
  });

  test('the relayer is available only when eth_chainId answers the expected chain', () async {
    http.Request? checked;
    final up = ManualSubmissionService(
      client: MockClient((request) async {
        checked = request;
        return http.Response('{"jsonrpc":"2.0","id":1,"result":"0xaa36a7"}', 200);
      }),
    );
    expect(await up.isAvailable(endpoint: 'https://relayer.example/rpc', chainId: 11155111), isTrue);
    expect(checked!.method, 'POST');
    expect(checked!.url.toString(), 'https://relayer.example/rpc');
    expect((jsonDecode(checked!.body) as Map<String, dynamic>)['method'], 'eth_chainId');

    // a relayer for another chain
    expect(await up.isAvailable(endpoint: 'https://relayer.example/rpc', chainId: 1), isFalse);

    final refused = ManualSubmissionService(
      client: MockClient(
        (_) async => http.Response('{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}', 200),
      ),
    );
    expect(await refused.isAvailable(endpoint: 'https://relayer.example/rpc', chainId: 1), isFalse);

    final notJson = ManualSubmissionService(client: MockClient((_) async => http.Response('ok', 200)));
    expect(await notJson.isAvailable(endpoint: 'https://relayer.example/rpc', chainId: 1), isFalse);

    final down = ManualSubmissionService(client: MockClient((_) async => http.Response('', 502)));
    expect(await down.isAvailable(endpoint: 'https://relayer.example/rpc', chainId: 1), isFalse);

    final unreachable = ManualSubmissionService(client: MockClient((_) async => throw http.ClientException('refused')));
    expect(await unreachable.isAvailable(endpoint: 'https://relayer.example/rpc', chainId: 1), isFalse);
  });

  test('the relayer\'s client version is web3_clientVersion; anything else throws', () async {
    http.Request? checked;
    final up = ManualSubmissionService(
      client: MockClient((request) async {
        checked = request;
        return http.Response('{"jsonrpc":"2.0","id":1,"result":"Zilliqa/v1.2.0"}', 200);
      }),
    );
    expect(await up.clientVersion(endpoint: 'https://relayer.example/rpc'), 'Zilliqa/v1.2.0');
    expect((jsonDecode(checked!.body) as Map<String, dynamic>)['method'], 'web3_clientVersion');

    final refused = ManualSubmissionService(
      client: MockClient(
        (_) async => http.Response('{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}', 200),
      ),
    );
    await expectLater(refused.clientVersion(endpoint: 'https://relayer.example/rpc'), throwsA(anything));

    final down = ManualSubmissionService(client: MockClient((_) async => http.Response('', 502)));
    await expectLater(down.clientVersion(endpoint: 'https://relayer.example/rpc'), throwsA(anything));
  });
}
