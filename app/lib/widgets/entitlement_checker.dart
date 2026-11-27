import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../models/network_balance.dart';
import '../services/ethereum_entitlement_service.dart';
import 'claim_theme.dart';

/// What the read-only check shows for an address.
typedef EntitlementLookup = Future<String> Function(String address);

/// The default lookup: the published list files checked against the escrow's root, plus the key's override. Needs no
/// wallet and no relayer.
Future<String> lookUpEntitlement(String address) async {
  final service = EthereumEntitlementService(
    rpcUrl: EscrowConfig.rpcUrl,
    escrowAddress: EscrowConfig.address,
    listUrl: EscrowConfig.listUrl,
  );
  try {
    return describeEthereumEntitlement(await service.fetch(account: address));
  } finally {
    service.dispose();
  }
}

/// What the check shows for an entitlement.
String describeEthereumEntitlement(EthereumEntitlement result) {
  final text = _describeEthereumAmount(result);
  return result.paused ? '$text Claims are paused at the moment.' : text;
}

String _describeEthereumAmount(EthereumEntitlement result) {
  final amount = NetworkBalance.success(result.claimable).formattedAmount('ZIL');
  if (result.overridden) {
    return result.claimable == BigInt.zero
        ? 'Nothing left to claim: this account has claimed (or its entitlement was corrected to 0).'
        : 'Claimable: $amount (corrected by governance).';
  }
  final leaf = result.leaf;
  return leaf == null
      ? 'This address is not in the migration list.'
      : 'Claimable: $amount (in the migration list; Merkle proof of ${leaf.proof.length} hashes verified '
            'against the escrow\'s root).';
}

/// The read-only check on the landing page: anyone can look up an address's entitlement, without a wallet.
class EntitlementChecker extends StatefulWidget {
  const EntitlementChecker({this.lookup = lookUpEntitlement, super.key});

  final EntitlementLookup lookup;

  @override
  State<EntitlementChecker> createState() => _EntitlementCheckerState();
}

class _EntitlementCheckerState extends State<EntitlementChecker> {
  final _controller = TextEditingController();
  String? _result;
  bool _checking = false;
  int _request = 0;

  bool get _valid => RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(_controller.text.trim());

  Future<void> _check() async {
    final request = ++_request;
    setState(() {
      _checking = true;
      _result = null;
    });
    String result;
    try {
      result = await widget.lookup(_controller.text.trim());
    } on Object catch (error) {
      result = 'Could not check the entitlement: $error';
    }
    if (!mounted || request != _request) return;
    setState(() {
      _checking = false;
      _result = result;
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Check an address',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        const Text(
          'See what an address can claim, without connecting a wallet.',
          style: TextStyle(color: ClaimColors.mutedInk, height: 1.6),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('entitlement-check-address'),
                controller: _controller,
                decoration: const InputDecoration(hintText: '0x… EVM address'),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _valid && !_checking ? _check() : null,
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton(
              key: const Key('entitlement-check-button'),
              onPressed: _valid && !_checking ? _check : null,
              child: const Text('Check'),
            ),
          ],
        ),
        if (_checking) ...[
          const SizedBox(height: 12),
          const Text('Checking...', style: TextStyle(color: ClaimColors.mutedInk)),
        ],
        if (_result case final result?) ...[
          const SizedBox(height: 12),
          Text(result, key: const Key('entitlement-check-result'), style: const TextStyle(height: 1.5)),
        ],
      ],
    );
  }
}
