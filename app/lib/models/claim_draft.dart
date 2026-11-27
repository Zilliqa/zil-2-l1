import 'claim_account_type.dart';
import 'legacy_claim_calldata.dart';

class ClaimDraft {
  const ClaimDraft({
    required this.walletAddress,
    required this.walletName,
    required this.accountType,
    required this.legacyCalldata,
    required this.individualCalldata,
    required this.claimDeadline,
  });

  final String? walletAddress;
  final String? walletName;
  final ClaimAccountType accountType;
  final String legacyCalldata;
  final String? individualCalldata;
  final int? claimDeadline;

  LegacyClaimCalldata? get parsedLegacyCalldata =>
      LegacyClaimCalldata.tryParse(legacyCalldata);
}
