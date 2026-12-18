import 'package:claim_app/config.dart';
import 'package:claim_app/widgets/landing_page.dart';
import 'package:claim_app/widgets/version_line.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pump(WidgetTester tester, VersionLookup backendVersionLookup) async {
  tester.view.physicalSize = const Size(1400, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: LandingPage(
          onGetStarted: () {},
          entitlementLookup: (_) async => throw UnimplementedError(),
          backendVersionLookup: backendVersionLookup,
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('the landing page shows the frontend\'s version and the relayer\'s', (tester) async {
    await _pump(tester, () async => 'Zilliqa/v1.2.0-3-gabcdef0');
    expect(find.text('FE: ${EscrowConfig.appVersion}; BE: Zilliqa/v1.2.0-3-gabcdef0'), findsOneWidget);
  });

  testWidgets('a relayer that cannot be read is shown as unreachable', (tester) async {
    await _pump(tester, () async => throw StateError('down'));
    expect(find.text('FE: ${EscrowConfig.appVersion}; BE: unreachable'), findsOneWidget);
  });
}
