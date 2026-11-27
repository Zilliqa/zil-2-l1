import 'dart:async';

import 'package:flutter/foundation.dart';

import '../config.dart';
import '../models/claim_account_type.dart';
import '../models/claim_draft.dart';
import '../models/legacy_claim_calldata.dart';
import '../models/network_balance.dart';
import '../models/claim_step.dart';
import '../models/ethereum_claim_calldata.dart';
import '../models/wallet_option.dart';
import 'account_balance_service.dart';
import 'ethereum_entitlement_service.dart';
import 'manual_submission_service.dart';
import 'wallet_connector.dart';

class ClaimFlowService extends ChangeNotifier {
  ClaimFlowService(
    this._walletConnector,
    this._balanceReader, {
    ManualSubmissionService? manualSubmissionService,
    EthereumEntitlementReader? ethereumReader,
  }) : _manualSubmissionService =
           manualSubmissionService ?? ManualSubmissionService(),
       _ethereumReader = ethereumReader ??
           EthereumEntitlementService(
             rpcUrl: EscrowConfig.rpcUrl,
             escrowAddress: EscrowConfig.address,
             listUrl: EscrowConfig.listUrl,
           );

  final WalletConnector _walletConnector;
  final AccountBalanceReader _balanceReader;
  final ManualSubmissionService _manualSubmissionService;

  /// Reads the account's leaf and proof from the published list files and its override from the escrow.
  final EthereumEntitlementReader _ethereumReader;

  /// The entitlement of the claim's source account, with the leaf its claim carries.
  EthereumEntitlement? _ethereumEntitlement;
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
  String? _chainId;
  NetworkBalance? _entitlement;
  bool _isLoadingEntitlement = false;
  int _entitlementRequest = 0;
  NetworkBalance? _ethBalance;
  bool _isLoadingSubmissionBalances = false;
  bool _isSubmitting = false;
  int _submissionBalanceRequest = 0;
  String? _submissionError;
  String? _submissionTxHash;
  bool _submittedToRelayer = false;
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
  String? get chainId => _chainId;
  NetworkBalance? get entitlement => _entitlement;
  bool get isLoadingEntitlement => _isLoadingEntitlement;
  /// The linked account's ETH, which a submission with the wallet needs for gas.
  NetworkBalance? get ethBalance => _ethBalance;
  bool get isLoadingSubmissionBalances => _isLoadingSubmissionBalances;
  bool get isSubmitting => _isSubmitting;
  String? get submissionError => _submissionError;
  String? get submissionTxHash => _submissionTxHash;
  /// Whether the relayer accepted the claim; [submissionTxHash] is then its ID for the claim, not a transaction hash.
  bool get submittedToRelayer => _submittedToRelayer;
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
  bool get claimsPaused => _ethereumEntitlement?.paused ?? false;

  /// The ZKP app's calldata with the source account's leaf, once its entitlement is loaded.
  String? get _zkCalldata {
    final entitlement = _ethereumEntitlement;
    if (entitlement == null) return null;
    return EthereumClaimCalldata.encodeZk(
      zkpAppCalldata: _legacyCalldata.trim(),
      leaf: entitlement.leaf,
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
    if (calldata.chainId != BigInt.from(LegacyClaimCalldata.expectedChainId)) {
      return 'The calldata chain-id must be 32769.';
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
      return _legacyCalldata.trim().isNotEmpty && legacyCalldataError == null;
    }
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

    try {
      final account = await _walletConnector.connect(wallet.id);
      if (_isDisposed || attempt != _connectionAttempt) return;
      if (account == null || account.isEmpty) {
        _walletError = 'The wallet did not return an EVM account.';
        return;
      }

      final escrowChainId = EscrowConfig.chainId;
      final expectedChain = '0x${escrowChainId.toRadixString(16)}';
      var chainId = await _walletConnector.getChainId();
      if (chainId.toLowerCase() != expectedChain.toLowerCase()) {
        await _walletConnector.switchOrAddChain(
          chainId: escrowChainId,
          chainName: EscrowConfig.chainName,
          rpcUrl: EscrowConfig.rpcUrl,
        );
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
      _chainId = chainId;
      _walletConnector.stopDiscovery();
      _walletConnector.subscribeToChanges(
        onAccountsChanged: _handleAccountsChanged,
        onChainChanged: (chainId) {
          if (_isDisposed) return;
          _chainId = chainId;
          notifyListeners();
        },
      );
    } catch (error) {
      if (_isDisposed || attempt != _connectionAttempt) return;
      _walletError = 'Wallet connection failed: $error';
    } finally {
      if (!_isDisposed && attempt == _connectionAttempt) {
        _isConnecting = false;
        notifyListeners();
      }
    }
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
      _chainId = null;
      _individualCalldataError = null;
      _individualCalldata = null;
      _claimDeadline = null;
      _invalidateEntitlement();
      _invalidateSubmissionBalances();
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
      _chainId = null;
      _invalidateEntitlement();
      _isGeneratingIndividualCalldata = false;
      _individualCalldata = null;
      _claimDeadline = null;
      _individualCalldataError = null;
      _invalidateSubmissionBalances();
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
      _invalidateSubmissionBalances();
      if (_currentStep == ClaimStep.confirmation.index) {
        _loadEntitlement();
      }
      if (_currentStep == ClaimStep.last) {
        unawaited(loadSubmissionBalances());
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
    _ethereumEntitlement = null;
    _isLoadingEntitlement = false;
  }

  Future<void> _loadEntitlement() async {
    final source = _entitlementSource;
    if (source == null || _walletAddress == null) return;

    final request = ++_entitlementRequest;
    _entitlement = null;
    _isLoadingEntitlement = true;
    notifyListeners();

    final EthereumEntitlement ethereum;
    try {
      ethereum = await _ethereumReader.fetch(account: source);
    } on Object catch (error) {
      if (_isDisposed || request != _entitlementRequest) return;
      _entitlement = NetworkBalance.failure('Could not read the entitlement: $error');
      _isLoadingEntitlement = false;
      notifyListeners();
      return;
    }

    if (_isDisposed || request != _entitlementRequest) return;
    _entitlement = NetworkBalance.success(ethereum.claimable);
    _ethereumEntitlement = ethereum;
    _isLoadingEntitlement = false;
    notifyListeners();
  }

  Future<void> loadSubmissionBalances() async {
    final account = _walletAddress;
    if (account == null) return;

    final request = ++_submissionBalanceRequest;
    _ethBalance = null;
    _isLoadingSubmissionBalances = true;
    _submissionError = null;
    notifyListeners();

    final balance = await _balanceReader.fetchBalance(rpcUrl: EscrowConfig.rpcUrl, address: account);

    if (_isDisposed || request != _submissionBalanceRequest) return;
    _ethBalance = balance;
    _isLoadingSubmissionBalances = false;
    notifyListeners();
  }

  void _invalidateSubmissionBalances() {
    _submissionBalanceRequest++;
    _ethBalance = null;
    _isLoadingSubmissionBalances = false;
    _submissionError = null;
    _submissionTxHash = null;
    _submittedToRelayer = false;
  }

  /// Submits the claim with the linked wallet; the account pays the gas.
  Future<void> submitWithWallet() async {
    final account = _walletAddress;
    final transactionData = submissionCalldata;
    if (_isSubmitting || !hasEthBalance || transactionData == null) return;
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
        await _walletConnector.switchOrAddChain(
          chainId: chainId,
          chainName: EscrowConfig.chainName,
          rpcUrl: EscrowConfig.rpcUrl,
        );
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
    if (_isSubmitting || calldata == null) return;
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
      unawaited(loadSubmissionBalances());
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
      unawaited(loadSubmissionBalances());
    }
  }

  void selectAccountType(ClaimAccountType accountType) {
    if (_accountType == accountType) return;
    _accountType = accountType;
    _invalidateEntitlement();
    _invalidateSubmissionBalances();
    notifyListeners();
  }

  void updateLegacyCalldata(String value) {
    _legacyCalldata = value;
    _invalidateEntitlement();
    _invalidateSubmissionBalances();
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

    try {
      // the claim carries the account's leaf and proof, so they are read before signing
      final ethereum = await _ethereumReader.fetch(account: account);
      if (_isDisposed || attempt != _claimSigningAttempt) return;
      if (ethereum.claimable == BigInt.zero) {
        throw StateError('This account has nothing to claim.');
      }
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

      if (_isDisposed || attempt != _claimSigningAttempt) return;
      if (_walletAddress?.toLowerCase() != account.toLowerCase() ||
          _accountType != ClaimAccountType.individual) {
        return;
      }
      _individualCalldata = EthereumClaimCalldata.encodeSigned(
        account: account,
        deadline: deadline,
        signature: signature,
        leaf: ethereum.leaf,
      );
      _claimDeadline = deadline;
    } catch (error) {
      if (_isDisposed || attempt != _claimSigningAttempt) return;
      _individualCalldataError = 'Could not generate claim calldata: $error';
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
    _submissionBalanceRequest++;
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
    _chainId = null;
    _entitlement = null;
    _ethereumEntitlement = null;
    _isLoadingEntitlement = false;
    _ethBalance = null;
    _isLoadingSubmissionBalances = false;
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
    _ethereumReader.dispose();
    _manualSubmissionService.dispose();
    super.dispose();
  }
}
