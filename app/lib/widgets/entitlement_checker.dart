import 'package:material_ui/material_ui.dart';

import '../models/network_balance.dart';
import '../models/zilliqa_address.dart';
import '../services/entitlement_service.dart';
import 'claim_theme.dart';

/// What the read-only check shows for an address: the entitlement, and a warning when it may be out of date.
class EntitlementCheck {
  const EntitlementCheck(this.text, {this.warning});

  final String text;
  final String? warning;
}

/// What the read-only check shows for an address.
typedef EntitlementLookup = Future<EntitlementCheck> Function(String address);

/// The warning shown when the escrow cannot be read and the check falls back to the list files.
const staleBalancesWarning = 'The latest balances could not be retrieved: this is the amount in the migration list, '
    'without the claims and corrections made since.';

/// The warning shown before claims open, when the check falls back to the list files.
const claimsNotOpenWarning = 'Claims are not open yet: the escrow has no root. This is the amount in the app\'s '
    'migration list, which the escrow\'s root has yet to confirm.';

/// The default lookup ([checkEntitlement]) with the escrow the app is built for. Needs no wallet and no relayer.
Future<EntitlementCheck> lookUpEntitlement(String address) async {
  final service = EntitlementService.ofEscrow();
  try {
    return await checkEntitlement(service, address);
  } finally {
    service.dispose();
  }
}

/// The published list files checked against the escrow's root, plus the key's override. When the escrow cannot be
/// read, the list files alone, with [staleBalancesWarning]; before the escrow has a root, the same with
/// [claimsNotOpenWarning].
Future<EntitlementCheck> checkEntitlement(EntitlementService service, String address) async {
  try {
    return EntitlementCheck(describeEntitlement(await service.fetch(account: address)));
  } on EscrowUnreachable {
    final entry = await service.listEntry(account: address);
    return EntitlementCheck(describeEntitlement(entry, latest: false), warning: staleBalancesWarning);
  } on RootNotSet {
    final entry = await service.listEntry(account: address);
    return EntitlementCheck(describeEntitlement(entry, latest: false), warning: claimsNotOpenWarning);
  }
}

/// What the check shows for an entitlement; with [latest] false, for an entry read from the list files alone
/// ([EntitlementService.listEntry]), not checked against the escrow.
String describeEntitlement(Entitlement result, {bool latest = true}) {
  final amount = NetworkBalance.success(result.claimable).formattedAmount('ZIL');
  final leaf = result.leaf;
  final String text;
  if (result.overridden) {
    text = result.claimable == BigInt.zero
        ? 'Nothing left to claim: this account has claimed (or its entitlement was corrected to 0).'
        : 'Claimable: $amount (corrected by governance).';
  } else if (leaf == null) {
    text = 'This address is not in the migration list.';
  } else if (!latest) {
    text = 'In the migration list: $amount (Merkle proof of ${leaf.proof.length} hashes verified against the app\'s '
        'list files).';
  } else {
    text = 'Claimable: $amount (in the migration list; Merkle proof of ${leaf.proof.length} hashes verified '
        'against the escrow\'s root).';
  }
  final withPaused = result.paused ? '$text Claims are paused at the moment.' : text;
  // the breakdown explains the list entry; after a correction or a claim, the claimable amount is no longer its sum
  final breakdown = result.breakdown;
  if (breakdown == null || result.overridden) return withPaused;
  final parts = breakdown.nonZero
      .map((p) => '• ${p.$1}: ${NetworkBalance.success(p.$2).formattedAmount('ZIL')}')
      .join('\n');
  return '$withPaused\n\nWhere it comes from:\n$parts';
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
  EntitlementCheck? _result;
  bool _checking = false;
  int _request = 0;

  /// The entered address as `0x…` (an EVM address as typed, a legacy `zil1…` address converted), or why it is not
  /// one: null while it is still too short to be either, so that a partly typed address shows no error.
  ({String? address, String? error}) get _parsed {
    final text = _controller.text.trim();
    if (RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(text)) return (address: text, error: null);
    try {
      return (address: ZilliqaAddress.toHex(text), error: null);
    } on FormatException catch (e) {
      // both forms are 42 characters long
      if (text.length < 42) return (address: null, error: null);
      final error = text.toLowerCase().startsWith('zil1') ? e.message : 'Not a 0x… or zil1… address.';
      return (address: null, error: error);
    }
  }

  String? get _address => _parsed.address;

  bool get _valid => _address != null;

  Future<void> _check() async {
    final request = ++_request;
    setState(() {
      _checking = true;
      _result = null;
    });
    EntitlementCheck result;
    try {
      result = await widget.lookup(_address!);
    } on Object catch (error) {
      result = EntitlementCheck('Could not check the entitlement: $error');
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
                decoration: InputDecoration(hintText: '0x… or zil1… address', errorText: _parsed.error),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _valid && !_checking ? _check() : null,
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton(
              key: const Key('entitlement-check-button'),
              onPressed: _valid && !_checking ? _check : null,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_checking) ...[
                    const SizedBox(
                      key: Key('entitlement-check-spinner'),
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                  ],
                  const Text('Check'),
                ],
              ),
            ),
          ],
        ),
        if (_checking) ...[
          const SizedBox(height: 12),
          const Text('Checking...', style: TextStyle(color: ClaimColors.mutedInk)),
        ],
        if (_result case final result?) ...[
          if (result.warning case final warning?) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('entitlement-check-warning'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: ClaimColors.accentTint,
                border: Border.all(color: ClaimColors.focusBorder),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.warning_amber_rounded, color: ClaimColors.brand, size: 20),
                  const SizedBox(width: 8),
                  Expanded(child: Text(warning, style: const TextStyle(height: 1.5))),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Text(result.text, key: const Key('entitlement-check-result'), style: const TextStyle(height: 1.5)),
        ],
      ],
    );
  }
}
