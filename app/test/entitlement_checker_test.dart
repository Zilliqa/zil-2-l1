import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:claim_app/models/entitlement_breakdown.dart';
import 'package:claim_app/models/merkle_proof.dart';
import 'package:claim_app/services/entitlement_service.dart';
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
        return const EntitlementCheck('Claimable: 5 ZIL.');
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

    testWidgets('converts a zil1 address and refuses one with a bad checksum', (tester) async {
      final looked = <String>[];
      await _pump(tester, (address) async {
        looked.add(address);
        return const EntitlementCheck('Claimable: 5 ZIL.');
      });

      // partly typed: no error yet
      await tester.enterText(_field, 'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9');
      await tester.pump();
      expect(_enabled(tester), isFalse);
      expect(find.textContaining('checksum'), findsNothing);

      // the last character changed: the checksum fails, and the field says so
      await tester.enterText(_field, 'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9q');
      await tester.pump();
      expect(_enabled(tester), isFalse);
      expect(find.text('The zil1… address has a bad checksum.'), findsOneWidget);

      await tester.enterText(_field, 'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9b');
      await tester.pump();
      expect(find.text('Not a bech32 character: b.'), findsOneWidget);

      await tester.enterText(_field, '0x1234567890abcdef1234567890abcdef1234567g');
      await tester.pump();
      expect(_enabled(tester), isFalse);
      expect(find.text('Not a 0x… or zil1… address.'), findsOneWidget);

      await tester.enterText(_field, ' ZIL1DQ8L46EL346QWTG6YQK40TYDLRAD5H7LU9DQ9Z ');
      await tester.pump();
      expect(_enabled(tester), isTrue);
      await tester.tap(_button);
      await tester.pumpAndSettle();
      expect(looked, ['0x680ffaeb3f8d74072d1a202d57ac8df8fada5fdf']);
    });

    testWidgets('a lookup that fails is shown as an error', (tester) async {
      await _pump(tester, (_) async => throw StateError('rpc down'));
      await tester.enterText(_field, _address);
      await tester.pump();
      await tester.tap(_button);
      await tester.pumpAndSettle();
      expect(find.textContaining('Could not check the entitlement'), findsOneWidget);
    });

    testWidgets('a result read without the escrow is shown with a warning', (tester) async {
      await _pump(
        tester,
        (_) async => const EntitlementCheck('In the migration list: 5 ZIL.', warning: staleBalancesWarning),
      );
      await tester.enterText(_field, _address);
      await tester.pump();
      await tester.tap(_button);
      await tester.pumpAndSettle();
      expect(find.text('In the migration list: 5 ZIL.'), findsOneWidget);
      expect(find.byKey(const Key('entitlement-check-warning')), findsOneWidget);
      expect(find.textContaining('The latest balances could not be retrieved'), findsOneWidget);

      // a result from the escrow has no warning
      await _pump(tester, (_) async => const EntitlementCheck('Claimable: 5 ZIL.'));
      await tester.enterText(_field, _address);
      await tester.pump();
      await tester.tap(_button);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('entitlement-check-warning')), findsNothing);
    });

    testWidgets('no second check starts while one is running', (tester) async {
      final pending = <Completer<EntitlementCheck>>[];
      await _pump(tester, (_) {
        final completer = Completer<EntitlementCheck>();
        pending.add(completer);
        return completer.future;
      });
      await tester.enterText(_field, _address);
      await tester.pump();
      await tester.tap(_button);
      await tester.pump();
      expect(find.text('Checking...'), findsOneWidget);
      expect(find.byKey(const Key('entitlement-check-spinner')), findsOneWidget);
      expect(_enabled(tester), isFalse);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(pending, hasLength(1));
      pending.single.complete(const EntitlementCheck('done'));
      await tester.pumpAndSettle();
      expect(find.text('done'), findsOneWidget);
      expect(find.byKey(const Key('entitlement-check-spinner')), findsNothing);
      expect(_enabled(tester), isTrue);
    });
  });

  group('describeEntitlement', () {
    final leaf = LeafProof(amount: _fiveZil, proof: [Uint8List(32), Uint8List(32)]);

    test('a listed account', () {
      final text = describeEntitlement(Entitlement(claimable: _fiveZil, leaf: leaf, overridden: false));
      expect(text, startsWith('Claimable: '));
      expect(text, contains('Merkle proof of 2 hashes'));
    });

    test('a listed account read from the list files alone', () {
      final text = describeEntitlement(Entitlement(claimable: _fiveZil, leaf: leaf, overridden: false), latest: false);
      expect(text, startsWith('In the migration list: '));
      expect(text, isNot(contains('escrow')));
    });

    test('an account that has claimed, and one corrected by governance', () {
      expect(
        describeEntitlement(Entitlement(claimable: BigInt.zero, leaf: leaf, overridden: true)),
        startsWith('Nothing left to claim'),
      );
      expect(
        describeEntitlement(Entitlement(claimable: _fiveZil, leaf: leaf, overridden: true)),
        endsWith('(corrected by governance).'),
      );
    });

    test('a paused escrow', () {
      expect(
        describeEntitlement(Entitlement(claimable: _fiveZil, leaf: leaf, overridden: false, paused: true)),
        endsWith('Claims are paused at the moment.'),
      );
    });

    test('a breakdown lists the parts that have an amount, unless the entry was corrected or claimed', () {
      final breakdown = EntitlementBreakdown([
        BigInt.from(2) * BigInt.from(10).pow(18),
        BigInt.zero,
        BigInt.zero,
        BigInt.zero,
        BigInt.zero,
        BigInt.zero,
        BigInt.from(3) * BigInt.from(10).pow(18),
      ]);
      final text = describeEntitlement(
        Entitlement(claimable: _fiveZil, leaf: leaf, overridden: false, breakdown: breakdown),
      );
      expect(text, contains('Where it comes from:'));
      expect(text, contains('• Wallet balance: 2 ZIL'));
      expect(text, contains('• Moved to the Zilliqa 2 escrow: the legacy account\'s balance and its Zilliqa 1 stake, pending withdrawals, unclaimed rewards and validator commissions: 3 ZIL'));
      expect(text, isNot(contains('Staked')));
      expect(
        describeEntitlement(Entitlement(claimable: BigInt.zero, leaf: leaf, overridden: true, breakdown: breakdown)),
        isNot(contains('Where it comes from')),
      );
    });

    test('an address outside the list', () {
      expect(
        describeEntitlement(Entitlement(claimable: BigInt.zero, leaf: null, overridden: false)),
        'This address is not in the migration list.',
      );
    });
  });
}
