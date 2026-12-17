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

  test('the health URL sits beside the relayer\'s endpoint', () {
    expect(ManualSubmissionService.healthUrl('/rpc').toString(), '/health');
    expect(ManualSubmissionService.healthUrl('https://relayer.example/rpc').toString(), 'https://relayer.example/health');
    expect(ManualSubmissionService.healthUrl('https://relayer.example').toString(), 'https://relayer.example/health');
  });

  test('the relayer is available only when GET /health succeeds', () async {
    Uri? checked;
    final up = ManualSubmissionService(
      client: MockClient((request) async {
        checked = request.url;
        expect(request.method, 'GET');
        return http.Response('{"jsonrpc":"2.0","id":0,"result":"ok"}', 200);
      }),
    );
    expect(await up.isAvailable(endpoint: 'https://relayer.example/rpc'), isTrue);
    expect(checked.toString(), 'https://relayer.example/health');

    final down = ManualSubmissionService(client: MockClient((_) async => http.Response('', 502)));
    expect(await down.isAvailable(endpoint: 'https://relayer.example/rpc'), isFalse);

    final unreachable = ManualSubmissionService(client: MockClient((_) async => throw http.ClientException('refused')));
    expect(await unreachable.isAvailable(endpoint: 'https://relayer.example/rpc'), isFalse);
  });
}
