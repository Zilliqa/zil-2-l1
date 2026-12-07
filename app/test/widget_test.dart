import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:claim_app/config.dart';
import 'package:claim_app/models/claim_account_type.dart';
import 'package:claim_app/models/claim_step.dart';
import 'package:claim_app/models/claim_calldata.dart';
import 'package:claim_app/models/legacy_claim_calldata.dart';
import 'package:claim_app/models/merkle_proof.dart';
import 'package:claim_app/models/network_balance.dart';
import 'package:claim_app/models/wallet_option.dart';
import 'package:claim_app/models/zilliqa_address.dart';
import 'package:claim_app/main.dart';
import 'package:claim_app/services/account_balance_service.dart';
import 'package:claim_app/services/entitlement_service.dart';
import 'package:claim_app/services/manual_submission_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:claim_app/services/wallet_connector.dart';
import 'package:claim_app/widgets/claim_theme.dart';

void main() {
  test('claim steps use the requested labels', () {
    expect(ClaimStep.values.map((step) => step.title).toList(), [
      'Link Wallet',
      'Account Type',
      'Call Data',
      'Confirmation',
      'Submission',
    ]);
  });

  test('account types use the requested labels', () {
    expect(ClaimAccountType.values.map((type) => type.label).toList(), [
      'Legacy',
      'Individual',
    ]);
  });

  test('legacy calldata decodes the final public signals', () {
    final calldata = LegacyClaimCalldata.tryParse(_validLegacyCalldata);

    expect(calldata?.sourceAddress, _validLegacySource);
    expect(calldata?.destinationAddress, _validLegacyDestination);
    expect(calldata?.chainId, BigInt.from(32769));
    // the four public inputs, as the ZKP app encoded them
    expect(
      calldata?.publicInputs,
      '000000000000000000000000680ffaeb3f8d74072d1a202d57ac8df8fada5fdf'
      '0000000000000000000000000ca4cc82200c60da9da0ddef4e7c58b1b9464fd7'
      '0000000000000000000000000000000000000000000000000000000000008001'
      '0000000000000000000000000000000000000000000000000000000000000001',
    );
  });

  test('formats legacy source as a Zilliqa bech32 address', () {
    expect(
      ZilliqaAddress.fromHex(_validLegacySource),
      'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9z',
    );
  });

  test('decodes a Zilliqa bech32 address back to hex and refuses malformed ones', () {
    expect(ZilliqaAddress.toHex('zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9z'), _validLegacySource);
    expect(ZilliqaAddress.toHex('ZIL1DQ8L46EL346QWTG6YQK40TYDLRAD5H7LU9DQ9Z'), _validLegacySource);
    for (final bad in [
      'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9q', // checksum
      'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9Z', // mixed case
      'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dq9', // length
      'zil1dq8l46el346qwtg6yqk40tydlrad5h7lu9dqbz', // 'b' is not in the bech32 alphabet
      'bc1qdq8l46el346qwtg6yqk40tydlrad5h7lu9dq9z', // prefix
    ]) {
      expect(() => ZilliqaAddress.toHex(bad), throwsFormatException, reason: bad);
    }
  });

  test('web theme matches the Zilliqa site palette', () {
    final theme = buildClaimTheme();

    expect(theme.scaffoldBackgroundColor, const Color(0xFFF3F2EF));
    expect(theme.colorScheme.primary, const Color(0xFFD7352D));
    expect(theme.colorScheme.onSurface, const Color(0xFF121211));
  });

  test('the chain and RPC are Sepolia outside release builds', () {
    expect(EscrowConfig.rpcUrl, kReleaseMode ? EscrowConfig.mainnetRpc : EscrowConfig.sepoliaRpc);
    expect(EscrowConfig.chainName, kReleaseMode ? 'Ethereum Mainnet' : 'Ethereum Sepolia');
    expect(EscrowConfig.chainId, kReleaseMode ? 1 : 11155111);
  });

  testWidgets('the wallet step offers WalletConnect next to browser wallets', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector()
      ..chainId = '0x${EscrowConfig.chainId.toRadixString(16)}'
      ..offeredWallets = WalletOption.offered(const [
        WalletOption(id: 'metamask', name: 'MetaMask', icon: ''),
      ], walletConnectEnabled: true);
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(
        walletConnector: walletConnector,
        balanceReader: _FakeAccountBalanceReader(),
        entitlementReader: _FakeEntitlementReader(),
      ),
    );

    await tester.ensureVisible(find.text('Get Started'));
    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    expect(find.text('Connect MetaMask'), findsOneWidget);
    expect(find.text('Connect with WalletConnect'), findsOneWidget);
    expect(find.byIcon(Icons.qr_code_2_rounded), findsOneWidget);

    await tester.tap(find.text('Connect with WalletConnect'));
    await tester.pumpAndSettle();
    expect(walletConnector.connectedWalletId, WalletOption.walletConnect.id);
    expect(find.text('EVM account linked'), findsOneWidget);
    expect(find.text('WalletConnect'), findsOneWidget);

    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    expect(walletConnector.revokePermissionCount, 1);
    expect(find.text('Connect with WalletConnect'), findsOneWidget);
  });

  testWidgets('a WalletConnect session the app cannot use is ended', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector()
      ..chainId = '0x1'
      ..switchChainError = StateError('chain not in the session')
      ..offeredWallets = const [WalletOption.walletConnect];
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(
        walletConnector: walletConnector,
        balanceReader: _FakeAccountBalanceReader(),
        entitlementReader: _FakeEntitlementReader(),
      ),
    );

    await tester.ensureVisible(find.text('Get Started'));
    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect with WalletConnect'));
    await tester.pumpAndSettle();
    expect(find.text('EVM account linked'), findsNothing);
    expect(find.textContaining('Wallet connection failed'), findsOneWidget);
    // so that linking again shows the QR code instead of resuming the session
    expect(walletConnector.revokePermissionCount, 1);
  });

  testWidgets('a browser wallet keeps its permission when linking fails', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector()
      ..chainId = '0x1'
      ..switchChainError = StateError('chain not in the session');
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(
        walletConnector: walletConnector,
        balanceReader: _FakeAccountBalanceReader(),
        entitlementReader: _FakeEntitlementReader(),
      ),
    );

    await tester.ensureVisible(find.text('Get Started'));
    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Wallet connection failed'), findsOneWidget);
    expect(walletConnector.revokePermissionCount, 0);
  });

  testWidgets('landing page starts the five-step claim flow', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector();
    final balanceReader = _FakeAccountBalanceReader();
    final entitlements = _FakeEntitlementReader();
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(walletConnector: walletConnector, balanceReader: balanceReader, entitlementReader: entitlements),
    );

    expect(find.text('Your Zilliqa claim, made simple.'), findsOneWidget);
    expect(find.byKey(const ValueKey('zilliqa-logo')), findsOneWidget);
    expect(find.text('Get Started'), findsOneWidget);

    await tester.ensureVisible(find.text('Get Started'));
    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    expect(find.text('Connect your wallet'), findsOneWidget);

    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    expect(find.text('EVM account linked'), findsOneWidget);
    expect(
      find.text('0x1234567890abcdef1234567890abcdef12345678'),
      findsOneWidget,
    );
    expect(walletConnector.revokePermissionCount, 0);
    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    expect(walletConnector.revokePermissionCount, 1);
    expect(find.text('EVM account linked'), findsNothing);
    expect(find.text('Connect MetaMask'), findsOneWidget);

    walletConnector.chainId = '0x1';
    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    expect(find.text('EVM account linked'), findsOneWidget);
    expect(walletConnector.switchedChainId, EscrowConfig.chainId);
    expect(balanceReader.queriedAddresses, isEmpty);
    walletConnector.emitAccountsChanged([
      '0xabcdefabcdefabcdefabcdefabcdefabcdefabcd',
    ]);
    await tester.pumpAndSettle();
    expect(
      find.text('0xabcdefabcdefabcdefabcdefabcdefabcdefabcd'),
      findsOneWidget,
    );
    expect(balanceReader.queriedAddresses, isEmpty);
    walletConnector.emitAccountsChanged([]);
    await tester.pumpAndSettle();
    expect(find.text('The wallet was disconnected.'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Continue'))
          .onPressed,
      isNull,
    );
    walletConnector.emitAccountsChanged([
      '0xabcdefabcdefabcdefabcdefabcdefabcdefabcd',
    ]);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Choose an account type'), findsOneWidget);
    expect(
      find.text('I am claiming my old Schnorr-based account.'),
      findsOneWidget,
    );
    expect(
      find.text('I am claiming for my own EVM-based account.'),
      findsOneWidget,
    );
    expect(find.text('Organization'), findsNothing);

    await tester.ensureVisible(find.text('Individual'));
    await tester.tap(find.text('Individual'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Your claim'), findsOneWidget);
    expect(find.text('Claim account'), findsNothing);
    expect(
      find.text('0xabcdefabcdefabcdefabcdefabcdefabcdefabcd'),
      findsNothing,
    );
    final continueButton = find.widgetWithText(FilledButton, 'Continue');
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull);
    // the EIP-712 claim, signed for the linked account
    expect(walletConnector.signedAccount, '0xabcdefabcdefabcdefabcdefabcdefabcdefabcd');
    expect(walletConnector.signedTypedData, isNotNull);
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull);
    expect(find.text('Claim calldata'), findsOneWidget);
    expect(find.text(_signedClaim(walletConnector)), findsOneWidget);
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Review your information'), findsOneWidget);
    expect(find.text('Individual'), findsOneWidget);
    expect(
      find.text('0xabcdefabcdefabcdefabcdefabcdefabcdefabcd'),
      findsNWidgets(2),
    );
    expect(find.text('From'), findsOneWidget);
    expect(find.text('To'), findsOneWidget);
    expect(find.text('Entitlement'), findsOneWidget);
    expect(find.text('1000000000000000000 wei (1 ZIL)'), findsOneWidget);
    // the leaf read for the claim, and the entitlement on the confirmation
    expect(entitlements.leafAccounts, everyElement('0xabcdefabcdefabcdefabcdefabcdefabcdefabcd'));
    expect(entitlements.accounts, ['0xabcdefabcdefabcdefabcdefabcdefabcdefabcd']);
    expect(find.text(_signedClaim(walletConnector)), findsOneWidget);

    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Submit your claim'), findsOneWidget);

    await tester.ensureVisible(find.text('Finish'));
    await tester.tap(find.text('Finish'));
    await tester.pumpAndSettle();
    expect(find.text('Get Started'), findsOneWidget);

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  });

  testWidgets('legacy claims require matching calldata chain and destination', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector();
    final balanceReader = _FakeAccountBalanceReader();
    final entitlements = _FakeEntitlementReader();
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(walletConnector: walletConnector, balanceReader: balanceReader, entitlementReader: entitlements),
    );

    await tester.ensureVisible(find.text('Get Started'));
    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    walletConnector.emitAccountsChanged([_validLegacyDestination]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Legacy'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();

    expect(find.text('Legacy claim calldata'), findsOneWidget);
    final continueButton = find.widgetWithText(FilledButton, 'Continue');
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);

    final calldataField = find.byKey(const ValueKey('legacy-calldata'));
    await tester.enterText(calldataField, '0x1234');
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Enter the complete claim(uint256[2],uint256[2][2],uint256[2],uint256[4]) calldata.',
      ),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);

    await tester.enterText(
      calldataField,
      _legacyCalldata(chainId: 1, destination: _validLegacyDestination),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('The calldata chain-id must be ${EscrowConfig.chainId} (${EscrowConfig.chainName}).'),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);

    await tester.enterText(
      calldataField,
      _legacyCalldata(chainId: EscrowConfig.chainId, destination: _connectedWallet),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        'The calldata destination must match the linked wallet address.',
      ),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);

    await tester.enterText(calldataField, _validLegacyCalldataForTheAppsChain());
    await tester.pumpAndSettle();
    expect(
      find.text('Calldata is valid and targets your linked wallet.'),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull);

    await tester.ensureVisible(continueButton);
    await tester.tap(continueButton);
    await tester.pumpAndSettle();
    expect(find.text('From'), findsOneWidget);
    expect(find.text('To'), findsOneWidget);
    expect(find.text('Entitlement'), findsOneWidget);
    expect(
      find.text(ZilliqaAddress.fromHex(_validLegacySource)),
      findsOneWidget,
    );
    expect(find.text(_validLegacyDestination), findsOneWidget);
    expect(find.text('1000000000000000000 wei (1 ZIL)'), findsOneWidget);
    expect(entitlements.accounts.single, _validLegacySource);
    // the ZKP app's proof with the legacy account's leaf
    expect(
      find.text(ClaimCalldata.encodeZk(zkpAppCalldata: _validLegacyCalldataForTheAppsChain(), leaf: _leaf)),
      findsOneWidget,
    );

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  });

  testWidgets('narrow screens use the compact horizontal stepper', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector();
    final balanceReader = _FakeAccountBalanceReader();
    final entitlements = _FakeEntitlementReader();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(walletConnector: walletConnector, balanceReader: balanceReader, entitlementReader: entitlements),
    );

    await tester.ensureVisible(find.text('Get Started'));
    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    expect(find.text('Link Wallet'), findsOneWidget);
    expect(find.text('Account Type'), findsOneWidget);

    await tester.ensureVisible(find.text('Connect MetaMask'));
    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Choose an account type'), findsOneWidget);

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  });

  testWidgets('submission step shows calldata and submits it with the wallet', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector();
    final balanceReader = _FakeAccountBalanceReader();
    final entitlements = _FakeEntitlementReader();
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      MyApp(walletConnector: walletConnector, balanceReader: balanceReader, entitlementReader: entitlements, manualSubmissionService: _healthyRelayer()),
    );

    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Individual'));
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();

    expect(find.text('Submit your claim'), findsOneWidget);
    expect(find.text('Claim calldata'), findsOneWidget);
    expect(find.text('Ethereum escrow contract'), findsOneWidget);
    expect(find.byIcon(Icons.content_copy), findsNWidgets(2));
    expect(
      tester.getTopLeft(find.text('Claim calldata')).dy,
      lessThan(tester.getTopLeft(find.text('Gasless Submission')).dy),
    );
    expect(
      tester.getTopLeft(find.text('Gasless Submission')).dy,
      lessThan(tester.getTopLeft(find.text('Ethereum escrow contract')).dy),
    );
    expect(
      tester.getTopLeft(find.text('Ethereum escrow contract')).dy,
      lessThan(tester.getTopLeft(find.text('Submit on Ethereum')).dy),
    );
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit on Ethereum')).onPressed,
      isNotNull,
    );
    expect(
      tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Gasless Submission')).onPressed,
      isNotNull,
    );

    await tester.ensureVisible(find.text('Submit on Ethereum'));
    await tester.tap(find.text('Submit on Ethereum'));
    await tester.pumpAndSettle();
    expect(walletConnector.submittedTo, EscrowConfig.address);
    expect(walletConnector.submittedData, _signedClaim(walletConnector));
    expect(walletConnector.switchedChainId, EscrowConfig.chainId);
    expect(find.textContaining('Transaction submitted.'), findsOneWidget);

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  });
  testWidgets('Gasless Submission sends the EIP-712 signed calldata to the relayer, without signing again', (
    WidgetTester tester,
  ) async {
    final walletConnector = _FakeWalletConnector();
    final requests = <Map<String, dynamic>>[];
    final relayer = ManualSubmissionService(
      client: MockClient((request) async {
        if (request.method == 'GET') return http.Response('ok', 200); // the health check
        requests.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x${'cd' * 32}'}), 200);
      }),
    );
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MyApp(
        walletConnector: walletConnector,
        balanceReader: _FakeAccountBalanceReader(),
        entitlementReader: _FakeEntitlementReader(),
        manualSubmissionService: relayer,
      ),
    );

    await tester.tap(find.text('Get Started'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Connect MetaMask'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Individual'));
    await tester.tap(find.text('Continue')); // the calldata step: the wallet signs the claim
    await tester.pumpAndSettle();
    expect(walletConnector.signatures, 1);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Submit your claim'), findsOneWidget);

    await tester.ensureVisible(find.text('Gasless Submission'));
    await tester.tap(find.text('Gasless Submission'));
    await tester.pumpAndSettle();

    final account = walletConnector.signedAccount!;
    final calldata = _signedClaim(walletConnector);
    expect(calldata, startsWith('0x${ClaimCalldata.signedSelector}'));
    expect(requests, hasLength(1));
    expect(requests.single['method'], 'zil_sendTransaction');
    expect((requests.single['params'] as List).single, {'from': account, 'to': account, 'data': calldata});
    expect(walletConnector.signatures, 1); // signed once, at the calldata step
    expect(walletConnector.submittedData, isNull); // nothing sent from the wallet
  });
}

const _connectedWallet = '0x1234567890abcdef1234567890abcdef12345678';
const _legacySource = '0x1111111111111111111111111111111111111111';
const _validLegacySource = '0x680ffaeb3f8d74072d1a202d57ac8df8fada5fdf';
const _validLegacyDestination = '0x0ca4cc82200c60da9da0ddef4e7c58b1b9464fd7';

const _validLegacyCalldata =
    '0xcf1c9461'
    '10ad51b1a2e626006736729bb6aa8da81d2b6f50c4e5659640ff4505c20c0fe0'
    '1cf3e6ef79253666ad947220b05345dc3a6df062c94564b3dc3d943a1933e59e'
    '18ddba15f3fc3eef43815fc22e77346d5f05a21fd01a00a9de44d96b063ca9a0'
    '195d98bfc70e7f966f574fe91141085d88f83000b04ca5e6ad06ffcdb761af07'
    '1a344d11b708b30d11928aaa7455005fe1c5e682a7c41e6a7686259c00ce3829'
    '27389057c7e65c0733f46de3d2dd65295e4e6a7395e7811dfe2fa0083cb5ed41'
    '125daffad3572ed861cd24bd25d75d9e8641f212fb1d58f3bd2fab1a9b253d24'
    '294c58c89f4292eab4389cca78852e8f6646f633432c8935bd77bd1c12873572'
    '000000000000000000000000680ffaeb3f8d74072d1a202d57ac8df8fada5fdf'
    '0000000000000000000000000ca4cc82200c60da9da0ddef4e7c58b1b9464fd7'
    '0000000000000000000000000000000000000000000000000000000000008001'
    '0000000000000000000000000000000000000000000000000000000000000001';

/// The valid calldata with its domain set to the app's chain, which the app requires.
String _validLegacyCalldataForTheAppsChain() => _validLegacyCalldata.replaceFirst(
  '0000000000000000000000000000000000000000000000000000000000008001',
  EscrowConfig.chainId.toRadixString(16).padLeft(64, '0'),
);

String _legacyCalldata({required int chainId, required String destination}) {
  final words = [
    _legacySource,
    destination,
    '0x${chainId.toRadixString(16).padLeft(64, '0')}',
    '0x1',
  ].map((value) => value.substring(2).padLeft(64, '0'));
  return LegacyClaimCalldata.selector +
      List.filled(8, ''.padLeft(64, '0')).join() +
      words.join();
}

/// A relayer whose `GET /health` answers.
ManualSubmissionService _healthyRelayer() =>
    ManualSubmissionService(client: MockClient((_) async => http.Response('{"jsonrpc":"2.0","id":0,"result":"ok"}', 200)));

class _FakeWalletConnector implements WalletConnector {
  static const _wallet = WalletOption(
    id: 'metamask',
    name: 'MetaMask',
    icon: '',
  );

  void Function(List<String>)? _onAccountsChanged;
  int revokePermissionCount = 0;
  int? switchedChainId;
  String? submittedTo;
  String? submittedData;
  Map<String, Object?>? signedTypedData;
  String? signedAccount;
  int signatures = 0;
  static final signature = '0x${List.filled(65, '11').join()}';

  void emitAccountsChanged(List<String> accounts) {
    _onAccountsChanged?.call(accounts);
  }

  List<WalletOption> offeredWallets = const [_wallet];
  String? connectedWalletId;

  @override
  void discoverWallets(void Function(List<WalletOption>) onUpdated) {
    onUpdated(offeredWallets);
  }

  @override
  Future<String?> connect(String walletId) async {
    if (!offeredWallets.any((wallet) => wallet.id == walletId)) {
      throw StateError('Unknown test wallet');
    }
    connectedWalletId = walletId;
    return '0x1234567890abcdef1234567890abcdef12345678';
  }

  @override
  Future<void> revokePermissions() async {
    revokePermissionCount++;
  }

  String chainId = '0x8001';

  @override
  Future<String> getChainId() async => chainId;

  /// What switching the chain throws, as a wallet that cannot serve the escrow's chain does.
  Object? switchChainError;

  @override
  Future<void> switchChain(int chainId) async {
    if (switchChainError case final error?) throw error;
    switchedChainId = chainId;
    this.chainId = '0x${chainId.toRadixString(16)}';
  }

  @override
  Future<String> sendTransaction({
    required String account,
    required String to,
    required String data,
  }) async {
    submittedTo = to;
    submittedData = data;
    return '0x${List.filled(32, '1').join()}';
  }

  @override
  Future<String> signTypedData({
    required String account,
    required Map<String, Object?> typedData,
  }) async {
    signatures++;
    signedAccount = account;
    signedTypedData = typedData;
    return signature;
  }

  @override
  void subscribeToChanges({
    required void Function(List<String>) onAccountsChanged,
    required void Function(String) onChainChanged,
  }) {
    _onAccountsChanged = onAccountsChanged;
  }

  @override
  void stopDiscovery() {}

  @override
  void disconnect() {
    _onAccountsChanged = null;
  }

  @override
  void dispose() => disconnect();
}

class _FakeAccountBalanceReader implements AccountBalanceReader {
  final List<String> queriedAddresses = [];

  @override
  Future<NetworkBalance> fetchBalance({required String address}) async {
    queriedAddresses.add(address);
    return NetworkBalance.success(BigInt.from(10).pow(18));
  }

  @override
  void dispose() {}
}

/// Every account is in the list with 1 ZIL.
final _leaf = LeafProof(amount: BigInt.from(10).pow(18), proof: [Uint8List(32)]);

class _FakeEntitlementReader implements EntitlementReader {
  final List<String> accounts = [];

  @override
  Future<Entitlement> fetch({required String account, LegacyClaimCalldata? proof}) async {
    accounts.add(account);
    return Entitlement(claimable: _leaf.amount, leaf: _leaf, overridden: false);
  }

  /// The accounts whose leaf was read for a claim's calldata.
  final List<String> leafAccounts = [];

  @override
  Future<LeafProof?> leaf({required String account}) async {
    leafAccounts.add(account);
    return _leaf;
  }

  @override
  void dispose() {}
}

/// The EIP-712 claim the app built from the wallet's last signature.
String _signedClaim(_FakeWalletConnector wallet) {
  final message = wallet.signedTypedData!['message']! as Map<String, Object?>;
  return ClaimCalldata.encodeSigned(
    account: message['account']! as String,
    deadline: message['deadline']! as int,
    signature: _FakeWalletConnector.signature,
    leaf: _leaf,
  );
}
