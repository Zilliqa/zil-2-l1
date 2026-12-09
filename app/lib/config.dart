import 'package:flutter/foundation.dart';

/// The escrow the app claims from (L1Escrow): its chain, its address, its EIP-712 settings and the relayer. Debug and
/// profile builds use Ethereum Sepolia, release builds Ethereum mainnet.
class EscrowConfig {
  EscrowConfig._();

  static const address = String.fromEnvironment(
    'ESCROW_ADDRESS',
    defaultValue: '0x5555555555555555555555555555555555555555',
  );

  static const eip712Name = 'L1Escrow';

  /// A signed claim's lifetime: within the escrow's CLAIM_WINDOW (7 days), long enough to outlive the relayer's
  /// queue while gas is above its ceiling.
  static const claimLifetime = Duration(days: 6);

  /// The smallest entitlement the relayer sponsors (its default `--min-entitlement`), in ZIL.
  static const relayerMinimumZil = 1000;

  /// The relayer's JSON-RPC endpoint (`--dart-define=RELAYER_URL=...`); by default `/rpc` on the app's own origin.
  static const relayerUrl = String.fromEnvironment('RELAYER_URL', defaultValue: '/rpc');

  /// The WalletConnect (Reown) project ID (`--dart-define=WALLETCONNECT_PROJECT_ID=...`), from dashboard.reown.com,
  /// whose allowlist must hold every origin that serves the app. Without it the app offers browser wallets only.
  /// WalletConnect also needs `web/walletconnect.js`, which `npm ci && npm run build` in `walletconnect/` writes.
  static const walletConnectProjectId = String.fromEnvironment('WALLETCONNECT_PROJECT_ID');

  /// The build's version (`--dart-define=APP_VERSION=...`), e.g. `git describe --tags --always --dirty`; `dev`
  /// without it.
  static const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: 'dev');

  static bool get walletConnectEnabled => walletConnectProjectId.isNotEmpty;

  // These public RPC URLs are free and rate-limited. Replace them with
  // production RPC endpoints if the app needs higher or guaranteed capacity.
  static const sepoliaRpc = String.fromEnvironment('ANVIL_URL', defaultValue: 'https://ethereum-sepolia-rpc.publicnode.com');
  static const mainnetRpc = 'https://ethereum-rpc.publicnode.com';
  static const sepoliaChainId = 11155111;
  static const mainnetChainId = 1;

  static bool get useSepolia => !kReleaseMode;
  static int get chainId => useSepolia ? sepoliaChainId : mainnetChainId;
  static String get chainName => useSepolia ? 'Ethereum Sepolia' : 'Ethereum Mainnet';
  static String get rpcUrl => useSepolia ? sepoliaRpc : mainnetRpc;
}
