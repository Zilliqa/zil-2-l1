import 'package:flutter_test/flutter_test.dart';

import 'package:claim_app/config.dart';
import 'package:claim_app/models/wallet_option.dart';

void main() {
  const metamask = WalletOption(id: 'uuid-1', name: 'MetaMask', icon: '');
  const trust = WalletOption(id: 'uuid-2', name: 'Trust Wallet', icon: '');

  test('WalletConnect precedes the browser wallets when it is enabled', () {
    final offered = WalletOption.offered([
      metamask,
      trust,
    ], walletConnectEnabled: true);
    expect(offered.map((wallet) => wallet.id), [
      'walletconnect',
      'uuid-1',
      'uuid-2',
    ]);
    expect(offered.first.isWalletConnect, isTrue);
    expect(offered.last.isWalletConnect, isFalse);
  });

  test('WalletConnect is offered alone when no browser wallet is found', () {
    expect(WalletOption.offered(const [], walletConnectEnabled: true), [
      WalletOption.walletConnect,
    ]);
  });

  test('only browser wallets are offered without WalletConnect', () {
    expect(WalletOption.offered([metamask], walletConnectEnabled: false), [
      metamask,
    ]);
    expect(
      WalletOption.offered(const [], walletConnectEnabled: false),
      isEmpty,
    );
  });

  test(
    'a discovered wallet cannot take WalletConnect\'s place or appear twice',
    () {
      const impostor = WalletOption(
        id: 'walletconnect',
        name: 'Not WalletConnect',
        icon: '',
      );
      expect(WalletOption.offered([impostor], walletConnectEnabled: true), [
        WalletOption.walletConnect,
      ]);
      expect(
        WalletOption.offered([impostor], walletConnectEnabled: false),
        isEmpty,
      );
    },
  );

  test('tests build without a WalletConnect project ID', () {
    expect(EscrowConfig.walletConnectEnabled, isFalse);
  });
}
