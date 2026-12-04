class WalletOption {
  const WalletOption({
    required this.id,
    required this.name,
    required this.icon,
  });

  /// WalletConnect: wallets that are not browser extensions (Fireblocks, mobile wallets), linked with a QR code or a
  /// pasted pairing link. Offered when the build has a WalletConnect project ID.
  static const walletConnect = WalletOption(
    id: 'walletconnect',
    name: 'WalletConnect',
    icon: '',
  );

  final String id;
  final String name;
  final String icon;

  bool get isWalletConnect => id == walletConnect.id;

  /// The wallets to offer: WalletConnect first when it is enabled, then the browser wallets found (EIP-6963).
  static List<WalletOption> offered(
    Iterable<WalletOption> discovered, {
    required bool walletConnectEnabled,
  }) => [
    if (walletConnectEnabled) walletConnect,
    ...discovered.where((wallet) => !wallet.isWalletConnect),
  ];
}
