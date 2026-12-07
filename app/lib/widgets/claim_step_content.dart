import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../config.dart';
import '../models/claim_account_type.dart';
import '../models/claim_step.dart';
import '../models/network_balance.dart';
import '../models/zilliqa_address.dart';
import '../services/claim_flow_service.dart';
import 'claim_shared_widgets.dart';
import 'claim_theme.dart';

class ClaimStepContent extends StatelessWidget {
  const ClaimStepContent({required this.step, required this.flow, super.key});

  final int step;
  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    switch (ClaimStep.values[step]) {
      case ClaimStep.linkWallet:
        return _WalletStep(flow: flow);
      case ClaimStep.accountType:
        return _AccountTypeStep(flow: flow);
      case ClaimStep.userInputs:
        return _UserInputsStep(flow: flow);
      case ClaimStep.confirmation:
        return _ConfirmationStep(flow: flow);
      case ClaimStep.instructions:
        return _InstructionsStep(flow: flow);
    }
  }
}

class _WalletStep extends StatelessWidget {
  const _WalletStep({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        StepHeading(
          title: 'Connect your wallet',
          description: [
            'Choose an installed EVM wallet and approve the connection request to link your account. Please link the account that will be receiving the claimed funds. This application assumes that the linked wallet is the one that will be receiving the funds.',
            [
              'Recommended browser wallets:',
              '•  Binance Wallet',
              '•  MetaMask',
              '•  Trust Wallet',
            ].join('\n'),
            if (EscrowConfig.walletConnectEnabled)
              'For a wallet that is not a browser extension, such as Fireblocks or a mobile wallet, choose WalletConnect: scan its QR code with the wallet, or copy its link and paste it into the wallet. A custodial wallet may hold each signature until its approvers sign it; keep this page open meanwhile.',
            'If you have multiple accounts, link them one at a time from within this app. Once linked, you may also unlink it from within this app. Alternatively, refer to your wallet documentation on how to unlink a linked application.',
            'If your wallet is not supported, consider importing your private key into one of the recommended wallets.',
          ],
        ),
        const SizedBox(height: 22),
        if (flow.walletConnected)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFFEEFAF4),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFC9EBD8)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.check_circle, color: Color(0xFF218652)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'EVM account linked',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            flow.walletName ?? 'Wallet',
                            style: const TextStyle(color: ClaimColors.mutedInk),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            flow.walletAddress!,
                            style: const TextStyle(color: ClaimColors.mutedInk),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: flow.isDisconnecting
                        ? null
                        : flow.disconnectWallet,
                    icon: const Icon(Icons.link_off_rounded),
                    label: Text(
                      flow.isDisconnecting ? 'Disconnecting...' : 'Disconnect',
                    ),
                  ),
                ),
              ],
            ),
          )
        else if (flow.isConnecting || flow.isDisconnecting)
          Row(
            children: [
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 12),
              Text(
                flow.isDisconnecting
                    ? 'Revoking wallet access...'
                    : 'Connecting wallet and selecting the network...',
              ),
            ],
          )
        else if (flow.wallets.isNotEmpty)
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final wallet in flow.wallets)
                OutlinedButton.icon(
                  onPressed: () => flow.connectWallet(wallet),
                  icon: Icon(
                    wallet.isWalletConnect
                        ? Icons.qr_code_2_rounded
                        : Icons.account_balance_wallet_outlined,
                  ),
                  label: Text(
                    wallet.isWalletConnect
                        ? 'Connect with WalletConnect'
                        : 'Connect ${wallet.name}',
                  ),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 16,
                    ),
                  ),
                ),
            ],
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'No compatible EVM wallet was found. Install or enable a '
                'browser wallet extension, then scan again.',
                style: TextStyle(color: ClaimColors.mutedInk, height: 1.5),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: flow.discoverWallets,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Scan for wallets'),
              ),
            ],
          ),
        if (flow.walletError case final walletError?) ...[
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFFFF1F0),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              walletError,
              style: const TextStyle(color: Color(0xFFB3261E), height: 1.45),
            ),
          ),
        ],
      ],
    );
  }
}

class _AccountTypeStep extends StatelessWidget {
  const _AccountTypeStep({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StepHeading(
          title: 'Choose an account type',
          description: [
            'Select the option that best describes the account associated '
                'with your claim.',
          ],
        ),
        const SizedBox(height: 20),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            AccountTypeCard(
              title: ClaimAccountType.legacy.label,
              description: 'I am claiming my old Schnorr-based account.',
              icon: Icons.history_rounded,
              selected: flow.accountType == ClaimAccountType.legacy,
              onTap: () => flow.selectAccountType(ClaimAccountType.legacy),
            ),
            AccountTypeCard(
              title: ClaimAccountType.individual.label,
              description: 'I am claiming for my own EVM-based account.',
              icon: Icons.person_outline_rounded,
              selected: flow.accountType == ClaimAccountType.individual,
              onTap: () => flow.selectAccountType(ClaimAccountType.individual),
            ),
          ],
        ),
      ],
    );
  }
}

class _UserInputsStep extends StatelessWidget {
  const _UserInputsStep({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (flow.accountType == ClaimAccountType.legacy) ...[
          const StepHeading(
            title: 'Legacy claim calldata',
            description: [
              'Paste the full calldata generated by the ZKP app. The claim destination must match your linked wallet.',
            ],
          ),
          const SizedBox(height: 20),
          TextFormField(
            key: const ValueKey('legacy-calldata'),
            initialValue: flow.legacyCalldata,
            onChanged: flow.updateLegacyCalldata,
            minLines: 5,
            maxLines: 8,
            keyboardType: TextInputType.multiline,
            decoration: const InputDecoration(
              labelText: 'Claim calldata',
              hintText: 'Paste the hex calldata from the ZKP app',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 10),
          if (flow.legacyCalldataError ?? flow.legacyLeafError case final error?)
            Text(
              error,
              style: const TextStyle(color: Color(0xFFB3261E), height: 1.45),
            )
          else if (flow.legacyCalldata.trim().isEmpty)
            const Text(
              'Calldata is required to continue.',
              style: TextStyle(color: ClaimColors.mutedInk),
            )
          else if (flow.isLoadingLegacyLeaf)
            const Text(
              'Reading the migration list...',
              style: TextStyle(color: ClaimColors.mutedInk),
            )
          else
            const Text(
              'Calldata is valid and targets your linked wallet.',
              style: TextStyle(color: Color(0xFF218652)),
            ),
        ] else if (flow.accountType == ClaimAccountType.individual) ...[
          StepHeading(
            title: 'Your claim',
            description: [
              'Your connected wallet signs a time-limited EIP-712 claim authorization, which pays your entitlement to the connected account whoever submits it. Submit it from your wallet, which pays the gas in ETH, or choose Gasless Submission in the last step: the relayer submits the claim and pays the gas.\nIf the claim is not processed by the deadline, you can sign another one later.',
            ],
          ),
          const SizedBox(height: 20),
          if (flow.isGeneratingIndividualCalldata) ...[
            const SizedBox(height: 16),
            const Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 10),
                Text('Reading the migration list and waiting for the wallet signature...'),
              ],
            ),
          ],
          if (flow.individualCalldataError case final error?) ...[
            const SizedBox(height: 10),
            Text(
              error,
              style: const TextStyle(color: Color(0xFFB3261E), height: 1.45),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: flow.isGeneratingIndividualCalldata
                  ? null
                  : flow.generateIndividualClaimCalldata,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Try signing again'),
            ),
          ],
          if (flow.individualCalldata case final calldata?) ...[
            const SizedBox(height: 18),
            _CopyableSubmissionValue(label: 'Claim calldata', value: calldata),
          ],
          if (flow.claimDeadline case final deadline?) ...[
            const SizedBox(height: 12),
            Text(
              'Deadline: ${DateTime.fromMillisecondsSinceEpoch(deadline * 1000).toUtc().toIso8601String()}',
              style: const TextStyle(color: ClaimColors.mutedInk),
            ),
          ],
        ],
      ],
    );
  }
}

class _ConfirmationStep extends StatelessWidget {
  const _ConfirmationStep({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    final draft = flow.draft;
    final legacyCalldata = draft.parsedLegacyCalldata;
    final walletAddress = draft.walletAddress ?? 'Not connected';
    final isLegacy = draft.accountType == ClaimAccountType.legacy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StepHeading(
          title: 'Review your information',
          description: [
            'Check the summary below before moving on. Specifically, check that the destination account corresponds to your linked wallet.\nYou can go back to make changes.',
          ],
        ),
        const SizedBox(height: 18),
        SummaryRow(label: 'Wallet provider', value: draft.walletName ?? '—'),
        SummaryRow(label: 'Account type', value: draft.accountType.label),
        SummaryRow(
          label: 'From',
          value: isLegacy
              ? legacyCalldata == null
                    ? 'Not available'
                    : ZilliqaAddress.fromHex(legacyCalldata.sourceAddress)
              : walletAddress,
        ),
        SummaryRow(
          label: 'To',
          value: isLegacy
              ? legacyCalldata?.destinationAddress ?? 'Not available'
              : walletAddress,
        ),
        _EntitlementSummary(flow: flow),
        if (flow.proofPaid) ...[
          const SizedBox(height: 12),
          const _ProofPaidNotice(),
        ],
        const SizedBox(height: 18),
        _CopyableSubmissionValue(
          label: 'Claim calldata',
          // what is submitted: a legacy claim is the ZKP app's proof with the source account's leaf
          value: flow.submissionCalldata ?? 'Not generated',
        ),
      ],
    );
  }
}

class _EntitlementSummary extends StatelessWidget {
  const _EntitlementSummary({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    // information only: the claim's calldata does not depend on it, and an error here does not stop the claim
    if (flow.entitlementError case final error?) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 11),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(
              width: 140,
              child: Text('Entitlement', style: TextStyle(color: ClaimColors.mutedInk)),
            ),
            Expanded(
              child: Text(
                error,
                key: const Key('entitlement-error'),
                style: const TextStyle(color: Color(0xFFB3261E), height: 1.45),
              ),
            ),
          ],
        ),
      );
    }
    final value = switch (flow.entitlement) {
      final entitlement? =>
        '${entitlement.claimable} wei (${NetworkBalance.success(entitlement.claimable).formattedAmount('ZIL')})',
      _ when flow.isLoadingEntitlement => 'Loading entitlement...',
      _ => 'Not loaded',
    };
    return SummaryRow(
      label: 'Entitlement',
      value: flow.claimsPaused ? '$value (claims are paused)' : value,
    );
  }
}

class _InstructionsStep extends StatelessWidget {
  const _InstructionsStep({required this.flow});

  final ClaimFlowService flow;

  @override
  Widget build(BuildContext context) {
    final calldata = flow.submissionCalldata;
    final submitting = flow.isSubmitting;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const StepHeading(
          title: 'Submit your claim',
          description: [
            'Copy the calldata and contract address for external submission, or submit directly with your linked wallet.',
          ],
        ),
        const SizedBox(height: 28),
        if (flow.claimsPaused) ...[
          const Text(
            'Claims are paused at the moment. Submitting with your wallet is disabled until they resume; a Gasless Submission waits in the relayer\'s queue until then.',
            key: Key('claims-paused-notice'),
            style: TextStyle(color: Color(0xFFB3261E), height: 1.45),
          ),
          const SizedBox(height: 16),
        ],
        if (flow.proofPaid) ...[
          const _ProofPaidNotice(),
          const SizedBox(height: 16),
        ],
        if (calldata != null)
          _CopyableSubmissionValue(label: 'Claim calldata', value: calldata)
        else
          const Text(
            'Calldata is unavailable. Go back and complete the claim details.',
            style: TextStyle(color: Color(0xFFB3261E), height: 1.45),
          ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed:
                !submitting &&
                    flow.submissionTxHash == null &&
                    calldata != null &&
                    !flow.proofPaid &&
                    flow.relayerAvailable == true
                ? flow.submitManually
                : null,
            icon: const Icon(Icons.cloud_upload_outlined),
            label: const Text('Gasless Submission'),
          ),
        ),
        if (flow.relayerAvailable != true) ...[
          const SizedBox(height: 8),
          Text(
            flow.relayerAvailable == null
                ? 'Checking the relayer...'
                : 'The relayer is unavailable at the moment, so Gasless Submission is disabled. Submit with your wallet, or come back later.',
            key: const Key('relayer-status'),
            style: TextStyle(
              color: flow.relayerAvailable == null ? ClaimColors.mutedInk : const Color(0xFFB3261E),
              height: 1.45,
            ),
          ),
        ],
        const SizedBox(height: 16),
        Text(
          'With Gasless Submission, the relayer submits your claim and pays the gas fees, for entitlements of at least ${EscrowConfig.relayerMinimumZil} ZIL; smaller ones are submitted with your wallet. The relayer sends claims while Ethereum gas is below its limit, so yours may wait in its queue until gas is low enough.${flow.draft.accountType == ClaimAccountType.individual ? ' Your signed claim stays valid for ${EscrowConfig.claimLifetime.inDays} days.' : ''}',
          style: const TextStyle(color: ClaimColors.mutedInk, fontSize: 12),
        ),
        const SizedBox(height: 8),
        const Divider(),
        const SizedBox(height: 18),
        const _CopyableSubmissionValue(
          label: 'Ethereum escrow contract',
          value: EscrowConfig.address,
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed:
                !submitting &&
                    flow.submissionTxHash == null &&
                    calldata != null &&
                    !flow.claimsPaused &&
                    !flow.proofPaid &&
                    flow.hasEthBalance
                ? flow.submitWithWallet
                : null,
            icon: const Icon(Icons.send_rounded),
            label: const Text('Submit on Ethereum'),
          ),
        ),
        const SizedBox(height: 16),
        const Text(
          'You may also submit the calldata to the Ethereum escrow contract yourself, without using this app.',
          style: TextStyle(color: ClaimColors.mutedInk, fontSize: 12),
        ),
        const SizedBox(height: 8),
        const Divider(),
        if (submitting) ...[
          const SizedBox(height: 14),
          const Row(
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 10),
              Text('Waiting for submission...'),
            ],
          ),
        ],
        if (flow.submissionError case final error?) ...[
          const SizedBox(height: 12),
          Text(error, style: const TextStyle(color: Color(0xFFB3261E))),
        ],
        if (flow.submissionTxHash case final txHash?) ...[
          const SizedBox(height: 12),
          SelectableText(
            flow.submittedToRelayer
                ? 'The relayer accepted your claim and will submit it. If your ZIL does not arrive after 24-hours, look the account up under "Check an address" on the overview page and, if it is still claimable, submit the claim again.'
                : 'Transaction submitted. Hash: $txHash',
            style: const TextStyle(color: Color(0xFF218652), height: 1.45),
          ),
        ],
      ],
    );
  }
}

/// For a legacy claim whose proof the escrow has paid: the claim cannot be submitted, and what to do instead.
class _ProofPaidNotice extends StatelessWidget {
  const _ProofPaidNotice();

  @override
  Widget build(BuildContext context) {
    return const Text(
      'The escrow has already paid this proof, and it pays a proof only once. To claim a correction, generate a new proof in the ZKP app for another destination address and link that address here.',
      key: Key('proof-paid-notice'),
      style: TextStyle(color: Color(0xFFB3261E), height: 1.45),
    );
  }
}

class _CopyableSubmissionValue extends StatelessWidget {
  const _CopyableSubmissionValue({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return TextField(
      maxLines: 5,
      minLines: 1,
      readOnly: true,
      controller: TextEditingController(text: value),
      decoration: InputDecoration(
        labelText: label,
        suffixIcon: IconButton(
          icon: Icon(Icons.content_copy),
          onPressed: () => _copyValue(context, label, value),
        ),
      ),
    );
  }

  Future<void> _copyValue(
    BuildContext context,
    String label,
    String value,
  ) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$label copied to clipboard.')));
  }
}
