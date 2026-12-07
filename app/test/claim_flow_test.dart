import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:claim_app/config.dart';
import 'package:claim_app/models/claim_account_type.dart';
import 'package:claim_app/models/claim_calldata.dart';
import 'package:claim_app/models/claim_step.dart';
import 'package:claim_app/models/legacy_claim_calldata.dart';
import 'package:claim_app/models/merkle_proof.dart';
import 'package:claim_app/models/network_balance.dart';
import 'package:claim_app/models/wallet_option.dart';
import 'package:claim_app/services/account_balance_service.dart';
import 'package:claim_app/services/claim_flow_service.dart';
import 'package:claim_app/services/entitlement_service.dart';
import 'package:claim_app/services/manual_submission_service.dart';
import 'package:claim_app/services/wallet_connector.dart';
import 'package:claim_app/widgets/claim_step_content.dart';

// The claim flow against fakes of the wallet, the balance RPC, the entitlement reader and the relayer.

// ZKP-app calldata in which SOURCE's seed phrase holder sends to DESTINATION, with the domain set to the app's chain:
// the app checks the domain, and only the escrow checks the proof
final _zkpAppCalldata = '0xcf1c94611e8b379dcd92526ee5767559eb18f482301b6a452181580444666c4f203cae582751a05cd8a7b18e32de7f7966e87e22bd05f8d10ad3a57205a3516a6141aaea183bec4c43763668c7b0534ab3e41a2b05f0bc2edf34bcdb267b76f41ee254050c03797d6dbb4b2a62c985010e0509d7b13032d956092cc5ec068e2a682ad4f112028efa8be2e1537a79ea1de92e1abdb0e44a0c61804b4a296f2e4852eba046086bea21af1019b8952ba49f3d7fdef859266a91fab11d750b72c6e8e79252671d22394c2d7511eb60ff7f58f73665278d971f093fa847ee09a5a4af5a01e4ab131e567bc398131d10f912f1fd12561ea8ed8dd14854ebbba58b05119e8800d20000000000000000000000004d69cbf7cda2e4e47513afe79a19f4dd3949fa1300000000000000000000000038467f10a56226e8147bd5c8977cefc61a027b07${EscrowConfig.chainId.toRadixString(16).padLeft(64, '0')}0000000000000000000000000000000000000000000000000000000000000001';
const _source = '0x4d69cbf7cda2e4e47513afe79a19f4dd3949fa13';
const _destination = '0x38467f10a56226e8147bd5c8977cefc61a027b07';
const _signer = '0x1234567890abcdef1234567890abcdef12345678';

final _leaf = LeafProof(amount: BigInt.from(5) * BigInt.from(10).pow(18), proof: [Uint8List(32)..fillRange(0, 32, 9)]);

class _Wallet implements WalletConnector {
  _Wallet(this.account);

  final String account;
  String chainId = '0x1';
  Map<String, Object?>? typedData;
  String? sentTo;
  String? sentData;
  int signatures = 0;
  Object? signError;
  static final signature = '0x${List.filled(64, '22').join()}1b';

  @override
  void discoverWallets(void Function(List<WalletOption>) onUpdated) =>
      onUpdated(const [WalletOption(id: 'w', name: 'Wallet', icon: '')]);
  @override
  Future<String?> connect(String walletId) async => account;
  @override
  Future<void> revokePermissions() async {}
  @override
  Future<String> getChainId() async => chainId;
  @override
  Future<void> switchChain(int id) async => chainId = '0x${id.toRadixString(16)}';
  @override
  Future<String> sendTransaction({required String account, required String to, required String data}) async {
    sentTo = to;
    sentData = data;
    return '0x${List.filled(32, 'ab').join()}';
  }
  @override
  Future<String> signTypedData({required String account, required Map<String, Object?> typedData}) async {
    if (signError case final error?) throw error;
    signatures++;
    this.typedData = typedData;
    return signature;
  }
  @override
  void subscribeToChanges({
    required void Function(List<String>) onAccountsChanged,
    required void Function(String) onChainChanged,
  }) {}
  @override
  void stopDiscovery() {}
  @override
  void disconnect() {}
  @override
  void dispose() {}
}

class _Balances implements AccountBalanceReader {
  @override
  Future<NetworkBalance> fetchBalance({required String address}) async => NetworkBalance.success(BigInt.from(10).pow(18));
  @override
  void dispose() {}
}

class _Entitlements implements EntitlementReader {
  final accounts = <String>[];

  /// The proof each entitlement was read with: a legacy claim's, null for an EVM account's claim.
  final proofs = <LegacyClaimCalldata?>[];
  bool paused = false;

  /// The escrow has paid every proof it is asked about.
  bool proofsPaid = false;
  final leafAccounts = <String>[];
  /// What the entitlement query throws, as when the RPC is down or the escrow has no root yet.
  Object? fetchError;
  /// What the account can claim; the claim's leaf does not depend on it.
  BigInt? claimable;
  @override
  Future<Entitlement> fetch({required String account, LegacyClaimCalldata? proof}) async {
    accounts.add(account.toLowerCase());
    proofs.add(proof);
    if (fetchError case final error?) throw error;
    return Entitlement(
      claimable: claimable ?? _leaf.amount,
      leaf: _leaf,
      overridden: claimable != null,
      paused: paused,
      proofPaid: proof != null && proofsPaid,
    );
  }
  @override
  Future<LeafProof?> leaf({required String account}) async {
    leafAccounts.add(account.toLowerCase());
    return _leaf;
  }
  @override
  void dispose() {}
}

/// The signed claim of [_signer], with the deadline the flow signed.
String _signedClaim(ClaimFlowService flow) => ClaimCalldata.encodeSigned(
  account: _signer,
  deadline: flow.claimDeadline!,
  signature: _Wallet.signature,
  leaf: _leaf,
);

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<(ClaimFlowService, _Wallet, _Entitlements, _Balances)> _connected(
  String account, {
  ManualSubmissionService? relayer,
}) async {
  final wallet = _Wallet(account);
  final entitlements = _Entitlements();
  final balances = _Balances();
  final flow = ClaimFlowService(
    wallet,
    balances,
    manualSubmissionService:
        relayer ??
        ManualSubmissionService(
          client: MockClient((_) async => http.Response('{"jsonrpc":"2.0","id":0,"result":"ok"}', 200)),
        ),
    entitlementReader: entitlements,
  );
  flow.beginClaim();
  await flow.connectWallet(flow.wallets.single);
  return (flow, wallet, entitlements, balances);
}

void main() {
  testWidgets('while the escrow is paused, the wallet submission is disabled and the pause is shown', (tester) async {
    late ClaimFlowService flow;
    await tester.runAsync(() async {
      final (connected, _, entitlements, _) = await _connected(_signer);
      flow = connected;
      entitlements.paused = true;
      flow.continueFlow(); // account type: individual
      flow.continueFlow(); // calldata
      await _settle();
      flow.continueFlow(); // confirmation
      await _settle();
      flow.continueFlow(); // submission
      await _settle();
    });
    expect(flow.claimsPaused, isTrue);
    expect(flow.hasEthBalance, isTrue);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ClaimStepContent(step: flow.currentStep, flow: flow))),
    ));
    expect(find.byKey(const Key('claims-paused-notice')), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit on Ethereum')).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Gasless Submission')).onPressed, isNotNull);
  });

  test('connects the wallet to Ethereum', () async {
    final (flow, wallet, _, _) = await _connected(_signer);
    expect(flow.walletConnected, isTrue);
    expect(wallet.chainId, '0x${EscrowConfig.chainId.toRadixString(16)}');
  });

  test('an EVM account signs an EIP-712 claim, which its wallet can send, and the calldata carries the leaf', () async {
    final (flow, wallet, entitlements, balances) = await _connected(_signer);
    flow.continueFlow(); // account type: individual
    flow.continueFlow(); // calldata: reads the leaf and signs the claim
    await _settle();

    expect(wallet.typedData, isNotNull);
    expect(entitlements.leafAccounts, [_signer]);
    expect(entitlements.accounts, isEmpty);
    expect(flow.individualCalldata, _signedClaim(flow));
    expect(flow.individualCalldata, startsWith('0x${ClaimCalldata.signedSelector}'));

    flow.continueFlow(); // confirmation: the entitlement from the list files
    await _settle();
    expect(flow.entitlement!.claimable, _leaf.amount);

    flow.continueFlow(); // submission
    await _settle();
    await flow.submitWithWallet();
    expect(wallet.sentTo, EscrowConfig.address);
    expect(wallet.sentData, _signedClaim(flow));
  });

  test('a rejected signature leaves no calldata and can be retried', () async {
    final (flow, wallet, _, _) = await _connected(_signer);
    wallet.signError = StateError('User rejected the request.');
    flow.continueFlow(); // account type: individual
    flow.continueFlow(); // calldata
    await _settle();
    expect(flow.individualCalldata, isNull);
    expect(flow.individualCalldataError, contains('User rejected the request.'));
    expect(flow.canContinue, isFalse);

    wallet.signError = null;
    await flow.generateIndividualClaimCalldata();
    expect(flow.individualCalldataError, isNull);
    expect(flow.individualCalldata, _signedClaim(flow));
  });

  test('an EVM account\'s Gasless Submission signs a claim for the Ethereum escrow and sends it to the relayer', () async {
    Map<String, dynamic>? sent;
    final relayer = ManualSubmissionService(
      client: MockClient((request) async {
        if (request.method == 'GET') return http.Response('ok', 200); // the health check
        sent = ((jsonDecode(request.body) as Map<String, dynamic>)['params'] as List)[0] as Map<String, dynamic>;
        return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x${'cd' * 32}'}), 200);
      }),
    );
    final (flow, wallet, _, _) = await _connected(_signer, relayer: relayer);
    flow.continueFlow(); // account type: individual
    flow.continueFlow(); // calldata
    await _settle();
    flow.continueFlow(); // confirmation
    await _settle();
    flow.continueFlow(); // submission
    await _settle();
    final signatures = wallet.signatures;
    await flow.submitManually();
    expect(wallet.signatures, signatures); // the claim was signed with the calldata, not again

    final domain = wallet.typedData!['domain']! as Map<String, Object?>;
    expect(domain['name'], 'L1Escrow');
    expect(domain['chainId'], EscrowConfig.chainId);
    expect(domain['verifyingContract'], EscrowConfig.address);
    final deadline = (wallet.typedData!['message']! as Map<String, Object?>)['deadline']! as int;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    expect(deadline - now, closeTo(EscrowConfig.claimLifetime.inSeconds, 5));
    expect(flow.claimDeadline, deadline);
    expect(sent, {
      'from': _signer,
      'to': _signer,
      'data': ClaimCalldata.encodeSigned(account: _signer, deadline: deadline, signature: _Wallet.signature, leaf: _leaf),
    });
  });

  test('the calldata does not depend on the entitlement, and a failed entitlement query only shows an error', () async {
    final (flow, wallet, entitlements, _) = await _connected(_signer);
    entitlements.fetchError = StateError('RPC returned HTTP 503.');
    flow.continueFlow(); // account type: individual
    flow.continueFlow(); // calldata: the leaf alone, no entitlement query
    await _settle();
    expect(entitlements.accounts, isEmpty);
    expect(flow.individualCalldataError, isNull);
    expect(flow.individualCalldata, _signedClaim(flow));
    flow.continueFlow(); // confirmation
    await _settle();
    expect(flow.entitlement, isNull);
    expect(flow.entitlementError, contains('RPC returned HTTP 503.'));
    expect(flow.canContinue, isTrue);
    flow.continueFlow(); // submission
    await _settle();
    await flow.submitWithWallet();
    expect(flow.submissionError, isNull);
    expect(wallet.sentData, _signedClaim(flow));
  });

  testWidgets('the confirmation shows a failed entitlement query as an error, next to the calldata', (tester) async {
    late ClaimFlowService flow;
    await tester.runAsync(() async {
      final (connected, _, entitlements, _) = await _connected(_signer);
      flow = connected;
      entitlements.fetchError = StateError('RPC returned HTTP 503.');
      flow.continueFlow(); // account type: individual
      flow.continueFlow(); // calldata
      await _settle();
      flow.continueFlow(); // confirmation
      await _settle();
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ClaimStepContent(step: flow.currentStep, flow: flow))),
    ));
    expect(find.byKey(const Key('entitlement-error')), findsOneWidget);
    expect(find.textContaining('RPC returned HTTP 503.'), findsOneWidget);
    expect(find.text(_signedClaim(flow)), findsOneWidget);
  });

  test('an account with nothing left to claim still gets its calldata', () async {
    final (flow, _, entitlements, _) = await _connected(_signer);
    entitlements.claimable = BigInt.zero;
    flow.continueFlow(); // account type: individual
    flow.continueFlow(); // calldata
    await _settle();
    expect(flow.individualCalldataError, isNull);
    expect(flow.individualCalldata, _signedClaim(flow));
    expect(flow.canContinue, isTrue);
  });

  test('a legacy claim\'s calldata does not depend on the entitlement either', () async {
    final (flow, _, entitlements, _) = await _connected(_destination);
    entitlements.fetchError = StateError('Claims are not open yet: the escrow has no root.');
    flow.selectAccountType(ClaimAccountType.legacy);
    flow.continueFlow(); // account type
    flow.updateLegacyCalldata(_zkpAppCalldata);
    await _settle();
    expect(flow.canContinue, isTrue);
    flow.continueFlow(); // calldata
    flow.continueFlow(); // confirmation
    await _settle();
    expect(flow.entitlementError, contains('the escrow has no root'));
    expect(flow.submissionCalldata, ClaimCalldata.encodeZk(zkpAppCalldata: _zkpAppCalldata, leaf: _leaf));
  });

  test('a legacy account submits the ZKP app proof with its source account\'s leaf', () async {
    final (flow, wallet, entitlements, _) = await _connected(_destination);
    flow.selectAccountType(ClaimAccountType.legacy);
    flow.continueFlow(); // account type
    flow.updateLegacyCalldata(_zkpAppCalldata);
    expect(flow.legacyCalldataError, isNull);
    await _settle(); // the source's leaf, from the list files
    expect(entitlements.leafAccounts, [_source]);
    flow.continueFlow(); // calldata
    flow.continueFlow(); // confirmation: the source's entitlement
    await _settle();
    expect(entitlements.accounts, [_source]);
    // read with the proof, so the app learns whether the escrow has paid it
    expect(entitlements.proofs.single!.publicInputs, _zkpAppCalldata.substring(_zkpAppCalldata.length - 4 * 64));
    expect(flow.proofPaid, isFalse);
    expect(flow.submissionCalldata, ClaimCalldata.encodeZk(zkpAppCalldata: _zkpAppCalldata, leaf: _leaf));

    flow.continueFlow(); // submission
    await _settle();
    await flow.submitWithWallet();
    expect(wallet.sentTo, EscrowConfig.address);
    expect(wallet.sentData, startsWith('0x${ClaimCalldata.zkSelector}'));
  });

  testWidgets('a legacy claim whose proof the escrow has paid stops at the confirmation, which says what to do', (
    tester,
  ) async {
    late ClaimFlowService flow;
    await tester.runAsync(() async {
      final (connected, _, entitlements, _) = await _connected(_destination);
      flow = connected;
      entitlements.proofsPaid = true;
      flow.selectAccountType(ClaimAccountType.legacy);
      flow.continueFlow(); // account type
      flow.updateLegacyCalldata(_zkpAppCalldata);
      await _settle(); // the source's leaf, from the list files
      flow.continueFlow(); // calldata
      flow.continueFlow(); // confirmation: the source's entitlement, and whether its proof has been paid
      await _settle();
    });
    expect(flow.currentStep, ClaimStep.confirmation.index);
    expect(flow.proofPaid, isTrue);
    expect(flow.canContinue, isFalse);
    flow.continueFlow();
    expect(flow.currentStep, ClaimStep.confirmation.index);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ClaimStepContent(step: flow.currentStep, flow: flow))),
    ));
    expect(find.byKey(const Key('proof-paid-notice')), findsOneWidget);
    expect(
      find.textContaining('generate a new proof in the ZKP app for another destination address'),
      findsOneWidget,
    );
  });

  testWidgets('a paid proof is not submitted, even when the submission step was reached before the escrow answered', (
    tester,
  ) async {
    late ClaimFlowService flow;
    late _Wallet wallet;
    var relayed = 0;
    await tester.runAsync(() async {
      final relayer = ManualSubmissionService(
        client: MockClient((request) async {
          if (request.method == 'GET') return http.Response('ok', 200); // the health check
          relayed++;
          return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x${'cd' * 32}'}), 200);
        }),
      );
      final (connected, connectedWallet, entitlements, _) = await _connected(_destination, relayer: relayer);
      flow = connected;
      wallet = connectedWallet;
      entitlements.proofsPaid = true;
      flow.selectAccountType(ClaimAccountType.legacy);
      flow.continueFlow(); // account type
      flow.updateLegacyCalldata(_zkpAppCalldata);
      await _settle(); // the source's leaf, from the list files
      flow.continueFlow(); // calldata
      flow.continueFlow(); // confirmation: the entitlement is being read
      flow.continueFlow(); // submission, before it arrived
      await _settle();
      await flow.submitWithWallet();
      await flow.submitManually();
    });
    expect(flow.currentStep, ClaimStep.last);
    expect(flow.proofPaid, isTrue);
    expect(flow.hasEthBalance, isTrue);
    expect(flow.submissionCalldata, isNotNull);
    expect(wallet.sentData, isNull);
    expect(relayed, 0);
    expect(flow.submissionError, isNull);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ClaimStepContent(step: flow.currentStep, flow: flow))),
    ));
    expect(find.byKey(const Key('proof-paid-notice')), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit on Ethereum')).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Gasless Submission')).onPressed, isNull);
  });

  testWidgets('after a Gasless Submission, the relayer\'s acceptance is shown, not its hash', (tester) async {
    final accepted = '0x${'cd' * 32}';
    late ClaimFlowService flow;
    await tester.runAsync(() async {
      final relayer = ManualSubmissionService(
        client: MockClient((_) async => http.Response(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': accepted}), 200)),
      );
      (flow, _, _, _) = await _connected(_signer, relayer: relayer);
      flow.continueFlow(); // account type: individual
      flow.continueFlow(); // calldata
      await _settle();
      flow.continueFlow(); // confirmation
      await _settle();
      flow.continueFlow(); // submission
      await _settle();
      await flow.submitManually();
    });
    expect(flow.submissionError, isNull);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ClaimStepContent(step: flow.currentStep, flow: flow))),
    ));
    expect(find.textContaining('The relayer accepted your claim and will submit it.'), findsOneWidget);
    expect(find.textContaining('if it is still claimable, submit the claim again'), findsOneWidget);
    expect(find.textContaining(accepted), findsNothing);
    expect(find.textContaining('Transaction submitted'), findsNothing);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Gasless Submission')).onPressed, isNull);
  });

  test('a legacy account\'s Gasless Submission sends the source, the destination and the re-encoded proof', () async {
    Map<String, dynamic>? sent;
    final relayer = ManualSubmissionService(
      client: MockClient((request) async {
        if (request.method == 'GET') return http.Response('ok', 200); // the health check
        sent = ((jsonDecode(request.body) as Map<String, dynamic>)['params'] as List)[0] as Map<String, dynamic>;
        return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x${'cd' * 32}'}), 200);
      }),
    );
    final (flow, _, _, _) = await _connected(_destination, relayer: relayer);
    flow.selectAccountType(ClaimAccountType.legacy);
    flow.continueFlow(); // account type
    flow.updateLegacyCalldata(_zkpAppCalldata);
    await _settle();
    flow.continueFlow(); // calldata
    flow.continueFlow(); // confirmation: the source's entitlement
    await _settle();
    flow.continueFlow(); // submission
    await _settle();

    await flow.submitManually();
    expect(flow.submissionError, isNull);
    expect(sent, {
      'from': _source,
      'to': _destination,
      'data': ClaimCalldata.encodeZk(zkpAppCalldata: _zkpAppCalldata, leaf: _leaf),
    });
  });

  testWidgets('while the relayer\'s health check fails, Gasless Submission is disabled', (tester) async {
    late ClaimFlowService flow;
    var relayed = 0;
    await tester.runAsync(() async {
      final relayer = ManualSubmissionService(
        client: MockClient((request) async {
          if (request.method == 'GET') return http.Response('unavailable', 503);
          relayed++;
          return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': '0x${'cd' * 32}'}), 200);
        }),
      );
      (flow, _, _, _) = await _connected(_signer, relayer: relayer);
      flow.continueFlow(); // account type: individual
      flow.continueFlow(); // calldata
      await _settle();
      flow.continueFlow(); // confirmation
      await _settle();
      flow.continueFlow(); // submission
      await _settle();
      await flow.submitManually();
    });
    expect(flow.relayerAvailable, isFalse);
    expect(relayed, 0);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ClaimStepContent(step: flow.currentStep, flow: flow))),
    ));
    expect(find.byKey(const Key('relayer-status')), findsOneWidget);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Gasless Submission')).onPressed, isNull);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Submit on Ethereum')).onPressed, isNotNull);
  });
}
