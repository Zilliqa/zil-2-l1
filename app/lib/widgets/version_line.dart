import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../services/manual_submission_service.dart';
import 'claim_theme.dart';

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

/// `FE: <APP_VERSION>; BE: <the relayer's web3_clientVersion>`, the backend's read once (`unreachable` on any error).
class VersionLine extends StatefulWidget {
  const VersionLine({this.backendVersionLookup = lookUpRelayerVersion, super.key});

  final VersionLookup backendVersionLookup;

  @override
  State<VersionLine> createState() => _VersionLineState();
}

class _VersionLineState extends State<VersionLine> {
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
