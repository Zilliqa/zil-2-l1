import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../services/account_balance_service.dart';
import '../services/claim_flow_service.dart';
import '../services/entitlement_service.dart';
import '../services/manual_submission_service.dart';
import '../services/wallet_connector.dart';
import '../services/wallet_connector_factory.dart';
import 'claim_theme.dart';
import 'claim_wizard.dart';
import 'landing_page.dart';

class MyApp extends StatelessWidget {
  const MyApp({this.walletConnector, this.balanceReader, this.entitlementReader, this.manualSubmissionService, super.key});

  final WalletConnector? walletConnector;
  final AccountBalanceReader? balanceReader;
  final EntitlementReader? entitlementReader;
  final ManualSubmissionService? manualSubmissionService;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Zilliqa Ethereum Escrow Claims',
      theme: buildClaimTheme(),
      home: ClaimPortal(
        walletConnector: walletConnector,
        balanceReader: balanceReader,
        entitlementReader: entitlementReader,
        manualSubmissionService: manualSubmissionService,
      ),
    );
  }
}

class ClaimPortal extends StatefulWidget {
  const ClaimPortal({this.walletConnector, this.balanceReader, this.entitlementReader, this.manualSubmissionService, super.key});

  final WalletConnector? walletConnector;
  final AccountBalanceReader? balanceReader;
  final EntitlementReader? entitlementReader;
  final ManualSubmissionService? manualSubmissionService;

  @override
  State<ClaimPortal> createState() => _ClaimPortalState();
}

class _ClaimPortalState extends State<ClaimPortal> {
  late final ClaimFlowService _flow;

  @override
  void initState() {
    super.initState();
    _flow = ClaimFlowService(
      widget.walletConnector ?? createWalletConnector(),
      widget.balanceReader ?? AccountBalanceService(rpcUrl: EscrowConfig.rpcUrl),
      entitlementReader: widget.entitlementReader,
      manualSubmissionService: widget.manualSubmissionService,
    );
  }

  @override
  void dispose() {
    _flow.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _flow,
      builder: (context, _) {
        return Scaffold(
          body: SafeArea(
            child: _flow.hasStarted
                ? ClaimWizard(flow: _flow)
                : LandingPage(onGetStarted: _flow.beginClaim),
          ),
        );
      },
    );
  }
}
