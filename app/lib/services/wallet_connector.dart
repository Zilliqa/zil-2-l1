import '../models/wallet_option.dart';

abstract interface class WalletConnector {
  void discoverWallets(void Function(List<WalletOption> wallets) onUpdated);

  Future<String?> connect(String walletId);

  Future<void> revokePermissions();

  Future<String> getChainId();

  Future<void> switchChain(int chainId);

  Future<void> switchOrAddChain({
    required int chainId,
    required String chainName,
    required String rpcUrl,
  });

  Future<String> sendTransaction({
    required String account,
    required String to,
    required String data,
  });

  Future<String> signTransaction({
    required String account,
    required String to,
    required String data,
  });

  Future<String> signTypedData({
    required String account,
    required Map<String, Object?> typedData,
  });

  void subscribeToChanges({
    required void Function(List<String> accounts) onAccountsChanged,
    required void Function(String chainIdHex) onChainChanged,
  });

  void stopDiscovery();

  void disconnect();

  void dispose();
}
