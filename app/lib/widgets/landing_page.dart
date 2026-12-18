import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../models/claim_step.dart';
import '../services/manual_submission_service.dart';
import 'claim_shared_widgets.dart';
import 'claim_theme.dart';
import 'entitlement_checker.dart';

/// Reads the backend's version, e.g. the relayer's `web3_clientVersion`.
typedef VersionLookup = Future<String> Function();

/// The relayer's `web3_clientVersion`, or `unreachable` when it cannot be read.
Future<String> lookUpRelayerVersion() async {
  final service = ManualSubmissionService();
  try {
    return await service.clientVersion(endpoint: EscrowConfig.relayerUrl);
  } on Object {
    return 'unreachable';
  } finally {
    service.dispose();
  }
}

class LandingPage extends StatelessWidget {
  const LandingPage({
    required this.onGetStarted,
    this.entitlementLookup = lookUpEntitlement,
    this.backendVersionLookup = lookUpRelayerVersion,
    super.key,
  });

  final VoidCallback onGetStarted;

  /// The read-only check's lookup (replaced in tests).
  final EntitlementLookup entitlementLookup;

  /// The backend version's lookup (replaced in tests).
  final VersionLookup backendVersionLookup;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 40),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1120),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const PortalHeader(),
              const SizedBox(height: 76),
              LayoutBuilder(
                builder: (context, constraints) {
                  final copy = _HeroCopy(onGetStarted: onGetStarted);
                  const overview = _OverviewCard();
                  if (constraints.maxWidth < 760) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [copy, const SizedBox(height: 40), overview],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(flex: 6, child: copy),
                      const SizedBox(width: 64),
                      const Expanded(flex: 5, child: overview),
                    ],
                  );
                },
              ),
              const SizedBox(height: 64),
              const Divider(color: ClaimColors.rule),
              const SizedBox(height: 24),
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'A guided process, from start to finish.',
                      style: TextStyle(
                        color: ClaimColors.mutedInk,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  _Versions(backendVersionLookup: backendVersionLookup),
                ],
              ),
              const SizedBox(height: 40),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: EntitlementChecker(lookup: entitlementLookup),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The frontend's build version and the backend's (the relayer's `web3_clientVersion`, read once).
class _Versions extends StatefulWidget {
  const _Versions({required this.backendVersionLookup});

  final VersionLookup backendVersionLookup;

  @override
  State<_Versions> createState() => _VersionsState();
}

class _VersionsState extends State<_Versions> {
  late final Future<String> _backendVersion = _readBackendVersion();

  Future<String> _readBackendVersion() async {
    try {
      return await widget.backendVersionLookup();
    } on Object {
      return 'unreachable';
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String>(
      future: _backendVersion,
      builder: (context, snapshot) => Text(
        'FE: ${EscrowConfig.appVersion}; BE: ${snapshot.data ?? '…'}',
        key: const Key('app-version'),
        style: const TextStyle(color: ClaimColors.mutedInk, fontSize: 12),
      ),
    );
  }
}

class _HeroCopy extends StatelessWidget {
  const _HeroCopy({this.onGetStarted});

  final VoidCallback? onGetStarted;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: ClaimColors.accentTint,
            borderRadius: BorderRadius.circular(20),
          ),
          child: const Text(
            'ETHEREUM ESCROW CLAIM PORTAL',
            style: TextStyle(
              color: ClaimColors.brand,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.1,
            ),
          ),
        ),
        const SizedBox(height: 24),
        Text(
          'Your Zilliqa claim, made simple.',
          style: Theme.of(context).textTheme.displaySmall?.copyWith(
            fontSize: 48,
            height: 1.12,
            fontWeight: FontWeight.w800,
            letterSpacing: -1.6,
          ),
        ),
        const SizedBox(height: 22),
        const Text(
          'Welcome to the Ethereum Escrow claim portal. This guided flow will help '
          'you review your account details and prepare to continue with your claim.',
          style: TextStyle(color: ClaimColors.mutedInk, fontSize: 17, height: 1.7),
        ),
        const SizedBox(height: 14),
        const Text(
          'You will link a wallet, choose an account type, and provide the '
          'requested information before reviewing a confirmation summary.',
          style: TextStyle(color: ClaimColors.mutedInk, fontSize: 16, height: 1.7),
        ),
        const SizedBox(height: 14),
        const Text(
          'You will be given the call data that you need to submit to the Ethereum escrow contract address. This app will give you the option to submit it on Ethereum yourself (if you have some ETH), or submit it to us for processing.',
          style: TextStyle(color: ClaimColors.mutedInk, fontSize: 16, height: 1.7),
        ),
        const SizedBox(height: 14),
        const Text(
          'Have your wallet installed, and any relevant account information ready.',
          style: TextStyle(color: ClaimColors.mutedInk, fontSize: 16, height: 1.7),
        ),
        const SizedBox(height: 30),
        FilledButton.icon(
          onPressed: onGetStarted,
          icon: const Icon(Icons.arrow_forward_rounded),
          label: const Text('Get Started'),
        ),
      ],
    );
  }
}

class _OverviewCard extends StatelessWidget {
  const _OverviewCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(30),
      decoration: BoxDecoration(
        color: ClaimColors.darkSurface,
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1C121211),
            blurRadius: 40,
            offset: Offset(0, 20),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Icons.account_balance_wallet_outlined,
            color: ClaimColors.brand,
            size: 30,
          ),
          const SizedBox(height: 22),
          Text(
            'A clear path forward',
            style: Theme.of(context).textTheme.headlineSmall
                ?.copyWith(color: Colors.white, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 10),
          const Text(
            'Five short steps help you collect the information needed to proceed.',
            style: TextStyle(color: ClaimColors.darkMutedInk, height: 1.6),
          ),
          const SizedBox(height: 28),
          for (var index = 0; index < ClaimStep.values.length; index++)
            Padding(
              padding: EdgeInsets.only(
                bottom: index == ClaimStep.last ? 0 : 17,
              ),
              child: Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: const Color(0xFF343431),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Text(
                      '${index + 1}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      ClaimStep.values[index].title,
                      style: const TextStyle(
                        color: ClaimColors.pageBackground,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
