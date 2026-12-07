import 'dart:async';

import 'package:flutter/foundation.dart';

import '../config.dart';
import '../models/claim_account_type.dart';
import '../models/claim_draft.dart';
import '../models/legacy_claim_calldata.dart';
import '../models/merkle_proof.dart';
import '../models/network_balance.dart';
import '../models/claim_step.dart';
import '../models/claim_calldata.dart';
import '../models/wallet_option.dart';
import 'account_balance_service.dart';
import 'entitlement_service.dart';
import 'manual_submission_service.dart';
import 'wallet_connector.dart';

class ClaimFlowService extends ChangeNotifier {
  ClaimFlowService(
    this._walletConnector,
    this._balanceReader, {
    ManualSubmissionService? manualSubmissionService,
    EntitlementReader? entitlementReader,
  }) : _manualSubmissionService =
           manualSubmissionService ?? ManualSubmissionService(),
       _entitlementReader = entitlementReader ?? EntitlementService.ofEscrow();

  final WalletConnector _walletConnector;
  final AccountBalanceReader _balanceReader;
  final ManualSubmissionService _manualSubmissionService;

  /// Reads the account's leaf and proof from the list files bundled with the app (for the calldata), and its
  /// entitlement from them and the escrow (for the confirmation, as information only).
  final EntitlementReader _entitlementReader;

  List<WalletOption> _wallets = [];
  bool _hasStarted = false;
  bool _isConnecting = false;
  bool _isDisconnecting = false;
  bool _isGeneratingIndividualCalldata = false;
  bool _isDisposed = false;
  String? _walletAddress;
  String? _walletName;
  String? _walletError;
  String? _individualCalldataError;
  String? _individualCalldata;
  int? _claimDeadline;
  /// The legacy source account's leaf, read from the list files once the ZKP app's calldata parses.
  LeafProof? _legacyLeaf;
  bool _hasLegacyLeaf = false;
  bool _isLoadingLegacyLeaf = false;
  String? _legacyLeafError;
  int _legacyLeafRequest = 0;
  /// The entitlement of the claim's source account, shown on the confirmation; the claim does not depend on it.
  Entitlement? _entitlement;
  String? _entitlementError;
  bool _isLoadingEntitlement = false;
  int _entitlementRequest = 0;
  NetworkBalance? _ethBalance;
  bool _isSubmitting = false;
  int _ethBalanceRequest = 0;
  String? _submissionError;
  String? _submissionTxHash;
  bool _submittedToRelayer = false;
  bool? _relayerAvailable;
  int _relayerCheck = 0;
  int _currentStep = ClaimStep.first;
  int _connectionAttempt = 0;
  int _claimSigningAttempt = 0;
  ClaimAccountType _accountType = ClaimAccountType.individual;
  String _legacyCalldata = '';

  bool get hasStarted => _hasStarted;
  bool get walletConnected => _walletAddress != null;
  bool get isConnecting => _isConnecting;
  bool get isDisconnecting => _isDisconnecting;
  bool get isGeneratingIndividualCalldata => _isGeneratingIndividualCalldata;
  List<WalletOption> get wallets => List.unmodifiable(_wallets);
  String? get walletAddress => _walletAddress;
  String? get walletName => _walletName;
  String? get walletError => _walletError;
  String? get individualCalldataError => _individualCalldataError;
  String? get individualCalldata => _individualCalldata;
  int? get claimDeadline => _claimDeadline;
  Entitlement? get entitlement => _entitlement;
  String? get entitlementError => _entitlementError;
  bool get isLoadingEntitlement => _isLoadingEntitlement;
  bool get isLoadingLegacyLeaf => _isLoadingLegacyLeaf;
  String? get legacyLeafError => _legacyLeafError;
  bool get isSubmitting => _isSubmitting;
  String? get submissionError => _submissionError;
  String? get submissionTxHash => _submissionTxHash;
  /// Whether the relayer accepted the claim; [submissionTxHash] is then its ID for the claim, not a transaction hash.
  bool get submittedToRelayer => _submittedToRelayer;
  /// Whether the relayer answered its health check: `null` while it is checked, and Gasless Submission is only
  /// offered when it is `true`.
  bool? get relayerAvailable => _relayerAvailable;
  /// Whether the linked account holds ETH, which a submission with the wallet needs for gas.
  bool get hasEthBalance => _hasPositiveBalance(_ethBalance);
  int get currentStep => _currentStep;
  ClaimAccountType get accountType => _accountType;
  String get legacyCalldata => _legacyCalldata;
  bool get isLastStep => _currentStep == ClaimStep.last;
  String? get submissionCalldata => switch (_accountType) {
    ClaimAccountType.legacy =>
      legacyCalldataError == null && _legacyCalldata.trim().isNotEmpty
          ? _zkCalldata
          : null,
    ClaimAccountType.individual => _individualCalldata,
  };

  /// The escrow's guardian paused the claims (read with the entitlement).
  bool get claimsPaused => _entitlement?.paused ?? false;

  /// The escrow has paid the legacy claim's proof (read with the entitlement): it refuses the proof from now on, so
  /// the claim is not submitted.
  bool get proofPaid => _entitlement?.proofPaid ?? false;

  /// The ZKP app's calldata with the source account's leaf, once the leaf is read from the list files.
  String? get _zkCalldata {
    if (!_hasLegacyLeaf) return null;
    return ClaimCalldata.encodeZk(
      zkpAppCalldata: _legacyCalldata.trim(),
      leaf: _legacyLeaf,
    );
  }

  bool _hasPositiveBalance(NetworkBalance? balance) =>
      balance?.succeeded == true && balance!.wei! > BigInt.zero;

  String? get legacyCalldataError {
    if (_legacyCalldata.trim().isEmpty) return null;
    final calldata = LegacyClaimCalldata.tryParse(_legacyCalldata);
    if (calldata == null) {
      return 'Enter the complete claim(uint256[2],uint256[2][2],uint256[2],uint256[4]) calldata.';
    }
    if (calldata.chainId != BigInt.from(EscrowConfig.chainId)) {
      return 'The calldata chain-id must be ${EscrowConfig.chainId} (${EscrowConfig.chainName}).';
    }
    if (_walletAddress == null ||
        calldata.destinationAddress.toLowerCase() !=
            _walletAddress!.toLowerCase()) {
      return 'The calldata destination must match the linked wallet address.';
    }
    return null;
  }

  bool get canContinue {
    if (_currentStep == ClaimStep.first) return walletConnected;
    if (_currentStep == ClaimStep.last && _isSubmitting) return false;
    if (!walletConnected) return false;
    if (_currentStep == ClaimStep.userInputs.index &&
        _accountType == ClaimAccountType.individual) {
      return _individualCalldata != null &&
          _individualCalldataError == null &&
          !_isGeneratingIndividualCalldata;
    }
    if (_currentStep == ClaimStep.userInputs.index &&
        _accountType == ClaimAccountType.legacy) {
      return _legacyCalldata.trim().isNotEmpty &&
          legacyCalldataError == null &&
          _hasLegacyLeaf;
    }
    if (_currentStep == ClaimStep.confirmation.index && proofPaid) return false;
    return true;
  }

  ClaimDraft get draft => ClaimDraft(
    walletAddress: _walletAddress,
    walletName: _walletName,
    accountType: _accountType,
    legacyCalldata: _legacyCalldata,
    individualCalldata: _individualCalldata,
    claimDeadline: _claimDeadline,
  );

  void beginClaim() {
    _resetClaim();
    _hasStarted = true;
    discoverWallets();
    notifyListeners();
  }

  void discoverWallets() {
    _walletError = null;
    _walletConnector.discoverWallets((wallets) {
      if (_isDisposed) return;
      _wallets = wallets;
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> connectWallet(WalletOption wallet) async {
    if (_isConnecting || _isDisconnecting) return;

    final attempt = ++_connectionAttempt;
    _isConnecting = true;
    _walletError = null;
    notifyListeners();

    var linked = false;
    try {
      final account = await _walletConnector.connect(wallet.id);
      if (_isDisposed || attempt != _connectionAttempt) return;
      linked = true;
      if (account == null || account.isEmpty) {
        _walletError = 'The wallet did not return an EVM account.';
        _endUnusedSession(wallet);
        return;
      }

      final escrowChainId = EscrowConfig.chainId;
      final expectedChain = '0x${escrowChainId.toRadixString(16)}';
      var chainId = await _walletConnector.getChainId();
      if (chainId.toLowerCase() != expectedChain.toLowerCase()) {
        await _walletConnector.switchChain(escrowChainId);
        chainId = await _walletConnector.getChainId();
      }
      if (_isDisposed || attempt != _connectionAttempt) return;
      if (chainId.toLowerCase() != expectedChain.toLowerCase()) {
        throw StateError(
          'The wallet did not switch to ${EscrowConfig.chainName} (chain ID $escrowChainId).',
        );
      }
      _walletAddress = account;
      _walletName = wallet.name;
      _walletConnector.stopDiscovery();
      _walletConnector.subscribeToChanges(
        onAccountsChanged: _handleAccountsChanged,
        onChainChanged: (_) {},
      );
    } catch (error) {
      if (_isDisposed || attempt != _connectionAttempt) return;
      _walletError = 'Wallet connection failed: $error';
      if (linked) _endUnusedSession(wallet);
    } finally {
      if (!_isDisposed && attempt == _connectionAttempt) {
        _isConnecting = false;
        notifyListeners();
      }
    }
  }

  /// A WalletConnect session that the app could not use (the wrong chain, no account) stays open, and linking again
  /// would resume it without the QR code: end it, so that the next attempt pairs afresh. A browser wallet keeps its
  /// permission, as before.
  void _endUnusedSession(WalletOption wallet) {
    if (!wallet.isWalletConnect) return;
    unawaited(_walletConnector.revokePermissions().catchError((_) {}));
  }

  Future<void> disconnectWallet() async {
    if (!walletConnected || _isDisconnecting) return;

    final attempt = ++_connectionAttempt;
    _isDisconnecting = true;
    _walletError = null;
    notifyListeners();

    try {
      await _walletConnector.revokePermissions();
      if (_isDisposed || attempt != _connectionAttempt) return;

      _claimSigningAttempt++;
      _walletConnector.disconnect();
      _isConnecting = false;
      _isGeneratingIndividualCalldata = false;
      _walletAddress = null;
      _walletName = null;
      _individualCalldataError = null;
      _individualCalldata = null;
      _claimDeadline = null;
      _invalidateEntitlement();
      _invalidateSubmission();
    } catch (error) {
      if (_isDisposed || attempt != _connectionAttempt) return;
      _walletError =
          'Could not revoke wallet access: $error. You may need to remove '
          "this site from your wallet's connected sites settings.";
    } finally {
      if (!_isDisposed && attempt == _connectionAttempt) {
        _isDisconnecting = false;
        notifyListeners();
      }
    }
  }

  void _handleAccountsChanged(List<String> accounts) {
    if (_isDisposed) return;
    if (accounts.isEmpty) {
      _claimSigningAttempt++;
      _walletAddress = null;
      _walletName = null;
      _invalidateEntitlement();
      _isGeneratingIndividualCalldata = false;
      _individualCalldata = null;
      _claimDeadline = null;
      _individualCalldataError = null;
      _invalidateSubmission();
      _walletError = 'The wallet was disconnected.';
    } else {
      _claimSigningAttempt++;
      _walletAddress = accounts.first;
      _isGeneratingIndividualCalldata = false;
      _individualCalldata = null;
      _claimDeadline = null;
      _individualCalldataError = null;
      _walletError = null;
      _invalidateEntitlement();
      _invalidateSubmission();
      if (_currentStep == ClaimStep.confirmation.index) {
        _loadEntitlement();
      }
      if (_currentStep == ClaimStep.last) {
        unawaited(loadEthBalance());
      }
      _generateIndividualCalldataIfOnInputStep();
    }
    notifyListeners();
  }

  String? get _entitlementSource {
    if (_accountType == ClaimAccountType.legacy) {
      return LegacyClaimCalldata.tryParse(_legacyCalldata)?.sourceAddress;
    }
    if (_accountType == ClaimAccountType.individual) return _walletAddress;
    return null;
  }

  void _invalidateEntitlement() {
    _entitlementRequest++;
    _entitlement = null;
    _entitlementError = null;
    _isLoadingEntitlement = false;
  }

  Future<void> _loadEntitlement() async {
    final source = _entitlementSource;
    if (source == null || _walletAddress == null) return;

    final request = ++_entitlementRequest;
    _entitlement = null;
    _entitlementError = null;
    _isLoadingEntitlement = true;
    notifyListeners();

    try {
      final entitlement = await _entitlementReader.fetch(
        account: source,
        // a legacy claim's proof: the escrow pays it only once
        proof: _accountType == ClaimAccountType.legacy ? LegacyClaimCalldata.tryParse(_legacyCalldata) : null,
      );
      if (_isDisposed || request != _entitlementRequest) return;
      _entitlement = entitlement;
    } on Object catch (error) {
      if (_isDisposed || request != _entitlementRequest) return;
      _entitlementError = 'Could not read the entitlement: $error';
    }
    _isLoadingEntitlement = false;
    notifyListeners();
  }

  /// Reads the linked account's ETH balance for the submission step.
  Future<void> loadEthBalance() async {
    final account = _walletAddress;
    if (account == null) return;

    final request = ++_ethBalanceRequest;
    _ethBalance = null;
    _submissionError = null;
    notifyListeners();

    final balance = await _balanceReader.fetchBalance(address: account);

    if (_isDisposed || request != _ethBalanceRequest) return;
    _ethBalance = balance;
    notifyListeners();
  }

  /// Checks the relayer's `GET /health` for the submission step.
  Future<void> checkRelayer() async {
    final request = ++_relayerCheck;
    _relayerAvailable = null;
    notifyListeners();

    final available = await _manualSubmissionService.isAvailable(endpoint: EscrowConfig.relayerUrl);

    if (_isDisposed || request != _relayerCheck) return;
    _relayerAvailable = available;
    notifyListeners();
  }

  /// Forgets the ETH balance and the submission's result, e.g. after the account or the claim changed.
  void _invalidateSubmission() {
    _ethBalanceRequest++;
    _ethBalance = null;
    _submissionError = null;
    _submissionTxHash = null;
    _submittedToRelayer = false;
  }

  /// Submits the claim with the linked wallet; the account pays the gas.
  Future<void> submitWithWallet() async {
    final account = _walletAddress;
    final transactionData = submissionCalldata;
    if (_isSubmitting || !hasEthBalance || transactionData == null || proofPaid) return;
    if (account == null) {
      _submissionError = 'Connect a wallet before submitting.';
      notifyListeners();
      return;
    }
    await _runSubmission(() async {
      final chainId = EscrowConfig.chainId;
      final expectedChain = '0x${chainId.toRadixString(16)}';
      final selectedChain = await _walletConnector.getChainId();
      if (selectedChain.toLowerCase() != expectedChain.toLowerCase()) {
        await _walletConnector.switchChain(chainId);
      }
      final verifiedChain = await _walletConnector.getChainId();
      if (verifiedChain.toLowerCase() != expectedChain.toLowerCase()) {
        throw StateError(
          'Switch the linked wallet to chain $chainId to continue.',
        );
      }
      return _walletConnector.sendTransaction(
        account: account,
        to: EscrowConfig.address,
        data: transactionData,
      );
    });
  }

  Future<void> submitManually() async {
    final calldata = submissionCalldata;
    final account = _walletAddress;
    if (_isSubmitting || calldata == null || proofPaid || _relayerAvailable != true) return;
    if (account == null) {
      _submissionError = 'Connect a wallet before submitting.';
      notifyListeners();
      return;
    }

    await _runSubmission(toRelayer: true, () {
      final String from;
      final String to;
      switch (_accountType) {
        case ClaimAccountType.individual:
          // `calldata` is the account's EIP-712 claim, signed when it was generated
          from = account;
          to = account;
        case ClaimAccountType.legacy:
          // the accounts come from the ZKP app's calldata; `calldata` is its re-encoding with the leaf
          final legacyCalldata = LegacyClaimCalldata.tryParse(_legacyCalldata);
          if (legacyCalldata == null) {
            throw const FormatException(
              'The legacy claim calldata is invalid.',
            );
          }
          from = legacyCalldata.sourceAddress;
          to = legacyCalldata.destinationAddress;
      }

      return _manualSubmissionService.submit(
        endpoint: EscrowConfig.relayerUrl,
        from: from,
        to: to,
        data: calldata,
      );
    });
  }

  /// The account's EIP-712 authorization of `Claim(account, deadline)` with a deadline [EscrowConfig.claimLifetime]
  /// ahead, so the claim outlives the relayer's queue while gas is above its ceiling. Anyone can send the signed
  /// claim, the relayer or the account's own wallet; the escrow pays the account either way.
  Future<({String signature, int deadline})> _signClaim(String account) async {
    final deadline = DateTime.now().millisecondsSinceEpoch ~/ 1000 + EscrowConfig.claimLifetime.inSeconds;
    final signature = await _walletConnector.signTypedData(
      account: account,
      typedData: {
        'types': {
          'EIP712Domain': [
            {'name': 'name', 'type': 'string'},
            {'name': 'version', 'type': 'string'},
            {'name': 'chainId', 'type': 'uint256'},
            {'name': 'verifyingContract', 'type': 'address'},
          ],
          'Claim': [
            {'name': 'account', 'type': 'address'},
            {'name': 'deadline', 'type': 'uint64'},
          ],
        },
        'primaryType': 'Claim',
        'domain': {
          'name': EscrowConfig.eip712Name,
          'version': '1',
          'chainId': EscrowConfig.chainId,
          'verifyingContract': EscrowConfig.address,
        },
        'message': {'account': account, 'deadline': deadline},
      },
    );
    return (signature: signature, deadline: deadline);
  }

  Future<void> _runSubmission(Future<String> Function() submit, {bool toRelayer = false}) async {
    _isSubmitting = true;
    _submissionError = null;
    _submissionTxHash = null;
    _submittedToRelayer = false;
    notifyListeners();

    try {
      _submissionTxHash = await submit();
      _submittedToRelayer = toRelayer;
    } catch (error) {
      _submissionError = 'Submission failed: $error';
    } finally {
      _isSubmitting = false;
      notifyListeners();
    }
  }

  void continueFlow() {
    if (!canContinue) return;

    if (isLastStep) {
      _resetClaim();
      notifyListeners();
      return;
    }

    _currentStep++;
    notifyListeners();
    _generateIndividualCalldataIfOnInputStep();
    if (_currentStep == ClaimStep.confirmation.index) {
      unawaited(_loadEntitlement());
    }
    if (_currentStep == ClaimStep.last) {
      unawaited(loadEthBalance());
      unawaited(checkRelayer());
    }
  }

  void _generateIndividualCalldataIfOnInputStep() {
    if (_currentStep == ClaimStep.userInputs.index &&
        _accountType == ClaimAccountType.individual &&
        _walletAddress != null) {
      unawaited(generateIndividualClaimCalldata());
    }
  }

  void goBack() {
    if (_currentStep == ClaimStep.first) return;
    _currentStep--;
    notifyListeners();
  }

  void returnToOverview() {
    _resetClaim();
    notifyListeners();
  }

  void goToStep(int step) {
    if (step < ClaimStep.first || step > _currentStep) return;
    _currentStep = step;
    notifyListeners();
    if (_currentStep == ClaimStep.last) {
      unawaited(loadEthBalance());
      unawaited(checkRelayer());
    }
  }

  void selectAccountType(ClaimAccountType accountType) {
    if (_accountType == accountType) return;
    _accountType = accountType;
    _invalidateEntitlement();
    _invalidateSubmission();
    notifyListeners();
  }

  void updateLegacyCalldata(String value) {
    _legacyCalldata = value;
    _invalidateEntitlement();
    _invalidateSubmission();
    _invalidateLegacyLeaf();
    notifyListeners();
    if (LegacyClaimCalldata.tryParse(value) case final calldata?) {
      unawaited(_loadLegacyLeaf(calldata.sourceAddress));
    }
  }

  void _invalidateLegacyLeaf() {
    _legacyLeafRequest++;
    _legacyLeaf = null;
    _hasLegacyLeaf = false;
    _isLoadingLegacyLeaf = false;
    _legacyLeafError = null;
  }

  /// Reads the source account's leaf from the list files: a key not in the list gets a claim without one.
  Future<void> _loadLegacyLeaf(String source) async {
    final request = ++_legacyLeafRequest;
    _isLoadingLegacyLeaf = true;
    notifyListeners();
    try {
      final leaf = await _entitlementReader.leaf(account: source);
      if (_isDisposed || request != _legacyLeafRequest) return;
      _legacyLeaf = leaf;
      _hasLegacyLeaf = true;
    } on Object catch (error) {
      if (_isDisposed || request != _legacyLeafRequest) return;
      _legacyLeafError = 'Could not read the migration list: $error';
    }
    _isLoadingLegacyLeaf = false;
    notifyListeners();
  }

  Future<void> generateIndividualClaimCalldata() async {
    final account = _walletAddress;
    if (account == null ||
        _accountType != ClaimAccountType.individual ||
        _isGeneratingIndividualCalldata) {
      return;
    }

    final attempt = ++_claimSigningAttempt;
    _isGeneratingIndividualCalldata = true;
    _individualCalldataError = null;
    _individualCalldata = null;
    _claimDeadline = null;
    notifyListeners();

    var leafRead = false;
    try {
      // the claim carries the account's leaf and proof, read from the list files alone: whatever the account's
      // entitlement is (the confirmation shows it), the calldata is generated, without a leaf for a key not in the list
      final leaf = await _entitlementReader.leaf(account: account);
      leafRead = true;
      if (_isDisposed || attempt != _claimSigningAttempt) return;
      if (_walletAddress?.toLowerCase() != account.toLowerCase() ||
          _accountType != ClaimAccountType.individual) {
        return;
      }
      // the EIP-712 claim, which anyone can send (the relayer or the wallet); the direct claim
      // (`claim(uint256,bytes32[])`, which pays its sender) is reserved for an account's own transaction
      final signed = await _signClaim(account);
      if (_isDisposed || attempt != _claimSigningAttempt) return;
      if (_walletAddress?.toLowerCase() != account.toLowerCase() ||
          _accountType != ClaimAccountType.individual) {
        return;
      }
      _claimDeadline = signed.deadline;
      _individualCalldata = ClaimCalldata.encodeSigned(
        account: account,
        deadline: signed.deadline,
        signature: signed.signature,
        leaf: leaf,
      );
    } catch (error) {
      if (_isDisposed || attempt != _claimSigningAttempt) return;
      _individualCalldataError = leafRead
          ? 'Could not sign the claim: $error'
          : 'Could not read the migration list: $error';
    } finally {
      if (!_isDisposed && attempt == _claimSigningAttempt) {
        _isGeneratingIndividualCalldata = false;
        notifyListeners();
      }
    }
  }

  void _resetClaim() {
    _claimSigningAttempt++;
    _connectionAttempt++;
    _entitlementRequest++;
    _ethBalanceRequest++;
    _relayerCheck++;
    _relayerAvailable = null;
    _invalidateLegacyLeaf();
    _walletConnector.disconnect();
    _wallets = [];
    _hasStarted = false;
    _isConnecting = false;
    _isDisconnecting = false;
    _isGeneratingIndividualCalldata = false;
    _walletAddress = null;
    _walletName = null;
    _walletError = null;
    _individualCalldataError = null;
    _individualCalldata = null;
    _claimDeadline = null;
    _entitlement = null;
    _entitlementError = null;
    _isLoadingEntitlement = false;
    _ethBalance = null;
    _isSubmitting = false;
    _submissionError = null;
    _submissionTxHash = null;
    _submittedToRelayer = false;
    _currentStep = ClaimStep.first;
    _accountType = ClaimAccountType.individual;
    _legacyCalldata = '';
  }

  @override
  void dispose() {
    _isDisposed = true;
    _walletConnector.dispose();
    _balanceReader.dispose();
    _entitlementReader.dispose();
    _manualSubmissionService.dispose();
    super.dispose();
  }
}
