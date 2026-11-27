import 'dart:js_interop';
import 'dart:convert';

import 'package:web/web.dart' as web;

import '../models/wallet_option.dart';
import 'wallet_connector.dart';

@JS()
extension type EIP1193Provider._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(JSObject args);
  external void on(String eventName, JSFunction listener);
  external void removeListener(String eventName, JSFunction listener);
}

@JS()
extension type EIP6963ProviderInfo._(JSObject _) implements JSObject {
  external String get uuid;
  external String get name;
  external String get icon; // Data URI (SVG/PNG)
  external String get rdns; // e.g., "io.metamask", "com.trustwallet.app"
}

@JS()
extension type EIP6963ProviderDetail._(JSObject _) implements JSObject {
  external EIP6963ProviderInfo get info;
  external EIP1193Provider get provider;
}

@JS()
extension type EIP6963AnnounceEvent._(web.CustomEvent _)
    implements web.CustomEvent {
  external EIP6963ProviderDetail get detail;
}

WalletConnector createWalletConnector() => BrowserWalletConnector();

const _supportedWalletRdns = {
  'io.metamask',
  'io.bearby',
  'com.binance.wallet',
  'com.trustwallet.app',
  // Add more supported RDNS identifiers here
};

class BrowserWalletConnector implements WalletConnector {
  final Map<String, EIP6963ProviderDetail> _discoveredProviders = {};
  JSFunction? _discoveryListener;
  EIP1193Provider? _activeProvider;
  JSFunction? _accountsChangedListener;
  JSFunction? _chainChangedListener;

  @override
  void discoverWallets(void Function(List<WalletOption>) onUpdated) {
    stopDiscovery();
    _discoveredProviders.clear();
    _discoveryListener = (web.Event event) {
      final detail = (event as EIP6963AnnounceEvent).detail;
      final info = detail.info;

      // Filter: Skip if UUID is empty, already discovered, or wallet is not supported
      if (info.uuid.isEmpty ||
          _discoveredProviders.containsKey(info.uuid) ||
          !_supportedWalletRdns.contains(info.rdns)) {
        return;
      }

      _discoveredProviders[info.uuid] = detail;
      onUpdated([
        for (final provider in _discoveredProviders.values)
          WalletOption(
            id: provider.info.uuid,
            name: provider.info.name,
            icon: provider.info.icon,
          ),
      ]);
    }.toJS;
    web.window.addEventListener('eip6963:announceProvider', _discoveryListener);

    web.window.dispatchEvent(web.CustomEvent('eip6963:requestProvider'));
  }

  @override
  Future<String?> connect(String walletId) async {
    final detail = _discoveredProviders[walletId];
    if (detail == null) {
      throw StateError('The selected wallet is no longer available.');
    }

    _removeProviderListeners();
    final provider = detail.provider;
    _activeProvider = provider;
    final result = await provider
        .request({'method': 'eth_requestAccounts'}.jsify() as JSObject)
        .toDart;

    final accounts = (result.dartify() as List?)?.cast<String>() ?? [];
    if (accounts.isEmpty) return null;
    return accounts.first;
  }

  @override
  Future<void> revokePermissions() async {
    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    await provider
        .request(
          {
                'method': 'wallet_revokePermissions',
                'params': [
                  {'eth_accounts': <String, Object?>{}},
                ],
              }.jsify()
              as JSObject,
        )
        .toDart;
  }

  @override
  Future<String> getChainId() async {
    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    final result = await provider
        .request({'method': 'eth_chainId'}.jsify() as JSObject)
        .toDart;
    final chainId = result.dartify();
    if (chainId is! String || !RegExp(r'^0x[0-9a-fA-F]+$').hasMatch(chainId)) {
      throw StateError('The wallet returned an invalid chain ID.');
    }
    return chainId;
  }

  @override
  Future<void> switchChain(int chainId) async {
    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    await provider
        .request(
          {
                'method': 'wallet_switchEthereumChain',
                'params': [
                  {'chainId': '0x${chainId.toRadixString(16)}'},
                ],
              }.jsify()
              as JSObject,
        )
        .toDart;
  }

  @override
  Future<void> switchOrAddChain({
    required int chainId,
    required String chainName,
    required String rpcUrl,
  }) async {
    try {
      await switchChain(chainId);
      return;
    } catch (error) {
      final msg = error.toString();
      if (!msg.contains('4902') && // metamask
          !msg.contains("wallet_addEthereumChain") && // trust
          !msg.contains("object Object") // bearby, binance
          ) {
        rethrow;
      }
    }

    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    await provider
        .request(
          {
                'method': 'wallet_addEthereumChain',
                'params': [
                  {
                    'chainId': '0x${chainId.toRadixString(16)}',
                    'chainName': chainName,
                    'rpcUrls': [rpcUrl],
                    'nativeCurrency': {
                      'name': 'Zilliqa',
                      'symbol': 'ZIL',
                      'decimals': 18,
                    },
                  },
                ],
              }.jsify()
              as JSObject,
        )
        .toDart;
    await switchChain(chainId);
  }

  @override
  Future<String> sendTransaction({
    required String account,
    required String to,
    required String data,
  }) async {
    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    final result = await provider
        .request(
          {
                'method': 'eth_sendTransaction',
                'params': [
                  {'from': account, 'to': to, 'data': data},
                ],
              }.jsify()
              as JSObject,
        )
        .toDart;
    final hash = result.dartify();
    if (hash is! String || !RegExp(r'^0x[0-9a-fA-F]{64}$').hasMatch(hash)) {
      throw StateError('The wallet returned an invalid transaction hash.');
    }
    return hash;
  }

  @override
  Future<String> signTransaction({
    required String account,
    required String to,
    required String data,
  }) async {
    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    final result = await provider
        .request(
          {
                'method': 'eth_signTransaction',
                'params': [
                  {'from': account, 'to': to, 'data': data},
                ],
              }.jsify()
              as JSObject,
        )
        .toDart;
    final signedTransaction = result.dartify();
    if (signedTransaction is! String ||
        !RegExp(r'^0x(?:[0-9a-fA-F]{2})+$').hasMatch(signedTransaction)) {
      throw StateError('The wallet returned an invalid signed transaction.');
    }
    return signedTransaction;
  }

  @override
  Future<String> signTypedData({
    required String account,
    required Map<String, Object?> typedData,
  }) async {
    final provider = _activeProvider;
    if (provider == null) {
      throw StateError('No wallet is connected.');
    }

    final result = await provider
        .request(
          {
                'method': 'eth_signTypedData_v4',
                'params': [account, jsonEncode(typedData)],
              }.jsify()
              as JSObject,
        )
        .toDart;
    final signature = result.dartify();
    if (signature is! String ||
        !RegExp(r'^0x[0-9a-fA-F]{130}$').hasMatch(signature)) {
      throw StateError('The wallet returned an invalid EIP-712 signature.');
    }
    return signature;
  }

  @override
  void subscribeToChanges({
    required void Function(List<String> accounts) onAccountsChanged,
    required void Function(String chainIdHex) onChainChanged,
  }) {
    final provider = _activeProvider;
    if (provider == null) return;

    _removeProviderListeners();
    _accountsChangedListener = ((JSArray<JSString> accounts) {
      onAccountsChanged(accounts.toDart.map((e) => e.toDart).toList());
    }).toJS;
    _chainChangedListener = ((JSString chainId) {
      onChainChanged(chainId.toDart);
    }).toJS;

    provider.on('accountsChanged', _accountsChangedListener!);
    provider.on('chainChanged', _chainChangedListener!);
  }

  void _removeProviderListeners() {
    final provider = _activeProvider;
    if (provider != null) {
      final accountListener = _accountsChangedListener;
      if (accountListener != null) {
        provider.removeListener('accountsChanged', accountListener);
      }
      final chainListener = _chainChangedListener;
      if (chainListener != null) {
        provider.removeListener('chainChanged', chainListener);
      }
    }
    _accountsChangedListener = null;
    _chainChangedListener = null;
  }

  @override
  void stopDiscovery() {
    final listener = _discoveryListener;
    if (listener != null) {
      web.window.removeEventListener('eip6963:announceProvider', listener);
      _discoveryListener = null;
    }
  }

  @override
  void disconnect() {
    stopDiscovery();
    _removeProviderListeners();
    _activeProvider = null;
  }

  @override
  void dispose() {
    disconnect();
    _discoveredProviders.clear();
  }
}
