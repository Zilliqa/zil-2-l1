import '../models/wallet_option.dart';
import 'wallet_connector.dart';

WalletConnector createWalletConnector() => _UnsupportedWalletConnector();

class _UnsupportedWalletConnector implements WalletConnector {
  Never _unsupported() => throw UnsupportedError(
    'Browser wallet connection is only available in the web app.',
  );

  @override
  void discoverWallets(void Function(List<WalletOption> wallets) onUpdated) =>
      _unsupported();

  @override
  Future<String?> connect(String walletId) async => _unsupported();

  @override
  Future<void> revokePermissions() async => _unsupported();

  @override
  Future<String> getChainId() async => _unsupported();

  @override
  Future<void> switchChain(int chainId) async => _unsupported();

  @override
  Future<void> switchOrAddChain({
    required int chainId,
    required String chainName,
    required String rpcUrl,
  }) async => _unsupported();

  @override
  Future<String> sendTransaction({
    required String account,
    required String to,
    required String data,
  }) async => _unsupported();

  @override
  Future<String> signTransaction({
    required String account,
    required String to,
    required String data,
  }) async => _unsupported();

  @override
  Future<String> signTypedData({
    required String account,
    required Map<String, Object?> typedData,
  }) async => _unsupported();

  @override
  void subscribeToChanges({
    required void Function(List<String> accounts) onAccountsChanged,
    required void Function(String chainIdHex) onChainChanged,
  }) => _unsupported();

  @override
  void stopDiscovery() {}

  @override
  void disconnect() {}

  @override
  void dispose() {}
}
