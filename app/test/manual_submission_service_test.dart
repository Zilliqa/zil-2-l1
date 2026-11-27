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
}
