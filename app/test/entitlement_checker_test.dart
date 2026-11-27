import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:claim_app/models/merkle_proof.dart';
import 'package:claim_app/services/ethereum_entitlement_service.dart';
import 'package:claim_app/widgets/entitlement_checker.dart';
import 'package:material_ui/material_ui.dart';

const _address = '0x1234567890abcdef1234567890abcdef12345678';
final _fiveZil = BigInt.from(5) * BigInt.from(10).pow(18);

Future<void> _pump(WidgetTester tester, EntitlementLookup lookup) =>
    tester.pumpWidget(MaterialApp(home: Scaffold(body: EntitlementChecker(lookup: lookup))));

Finder get _field => find.byKey(const Key('entitlement-check-address'));
Finder get _button => find.byKey(const Key('entitlement-check-button'));

bool _enabled(WidgetTester tester) => tester.widget<OutlinedButton>(_button).onPressed != null;

void main() {
  group('EntitlementChecker', () {
    testWidgets('checks only a well-formed EVM address and shows the result', (tester) async {
      final looked = <String>[];
      await _pump(tester, (address) async {
        looked.add(address);
        return 'Claimable: 5 ZIL.';
      });

      expect(_enabled(tester), isFalse);
      await tester.enterText(_field, '0x1234');
      await tester.pump();
      expect(_enabled(tester), isFalse);

      await tester.enterText(_field, '  $_address ');
      await tester.pump();
      expect(_enabled(tester), isTrue);
      await tester.tap(_button);
      await tester.pumpAndSettle();
      expect(looked, [_address]);
      expect(find.text('Claimable: 5 ZIL.'), findsOneWidget);
    });

    testWidgets('a lookup that fails is shown as an error', (tester) async {
      await _pump(tester, (_) async => throw StateError('rpc down'));
      await tester.enterText(_field, _address);
      await tester.pump();
      await tester.tap(_button);
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not check the entitlement'), findsOneWidget);
    });

    testWidgets('no second check starts while one is running', (tester) async {
      final pending = <Completer<String>>[];
      await _pump(tester, (_) {
        final completer = Completer<String>();
        pending.add(completer);
        return completer.future;
      });
      await tester.enterText(_field, _address);
      await tester.pump();
      await tester.tap(_button);
      await tester.pump();
      expect(find.text('Checking...'), findsOneWidget);
      expect(_enabled(tester), isFalse);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(pending, hasLength(1));
      pending.single.complete('done');
      await tester.pumpAndSettle();
      expect(find.text('done'), findsOneWidget);
      expect(_enabled(tester), isTrue);
    });
  });

  group('describeEthereumEntitlement', () {
    final leaf = LeafProof(amount: _fiveZil, proof: [Uint8List(32), Uint8List(32)]);

    test('a listed account', () {
      final text = describeEthereumEntitlement(EthereumEntitlement(claimable: _fiveZil, leaf: leaf, overridden: false));
      expect(text, startsWith('Claimable: '));
      expect(text, contains('Merkle proof of 2 hashes'));
    });

    test('an account that has claimed, and one corrected by governance', () {
      expect(
        describeEthereumEntitlement(EthereumEntitlement(claimable: BigInt.zero, leaf: leaf, overridden: true)),
        startsWith('Nothing left to claim'),
      );
      expect(
        describeEthereumEntitlement(EthereumEntitlement(claimable: _fiveZil, leaf: leaf, overridden: true)),
        endsWith('(corrected by governance).'),
      );
    });

    test('a paused escrow', () {
      expect(
        describeEthereumEntitlement(EthereumEntitlement(claimable: _fiveZil, leaf: leaf, overridden: false, paused: true)),
        endsWith('Claims are paused at the moment.'),
      );
    });

    test('an address outside the list', () {
      expect(
        describeEthereumEntitlement(EthereumEntitlement(claimable: BigInt.zero, leaf: null, overridden: false)),
        'This address is not in the migration list.',
      );
    });
  });
}
