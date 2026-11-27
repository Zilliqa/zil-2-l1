import 'package:flutter/foundation.dart';

/// The escrow the app claims from (L1Escrow): its chain, its address, where the list files are published, its EIP-712
/// settings and the relayer. Debug and profile builds use Ethereum Sepolia, release builds Ethereum mainnet.
class EscrowConfig {
  EscrowConfig._();

  static const address = String.fromEnvironment(
    'ESCROW_ADDRESS',
    defaultValue: '0x5555555555555555555555555555555555555555',
  );

  /// Where `shards/<prefix>.csv` and `top.txt` of `zil-snapshot merkle` are published.
  static const listUrl = String.fromEnvironment(
    'MIGRATION_LIST_URL',
    defaultValue: 'http://127.0.0.1:8080',
  );
  static const eip712Name = 'L1Escrow';

  /// A signed claim's lifetime: within the escrow's CLAIM_WINDOW (7 days), long enough to outlive the relayer's
  /// queue while gas is above its ceiling.
  static const claimLifetime = Duration(days: 6);

  /// The smallest entitlement the relayer sponsors (its default `--min-entitlement`), in ZIL.
  static const relayerMinimumZil = 1000;

  /// The relayer's JSON-RPC endpoint; the relayer also serves the app, so it is on the same origin.
  static const relayerUrl = '/rpc';

  // These public RPC URLs are free and rate-limited. Replace them with
  // production RPC endpoints if the app needs higher or guaranteed capacity.
  static const sepoliaRpc = 'https://ethereum-sepolia-rpc.publicnode.com';
  static const mainnetRpc = 'https://ethereum-rpc.publicnode.com';
  static const sepoliaChainId = 11155111;
  static const mainnetChainId = 1;

  static bool get useSepolia => !kReleaseMode;
  static int get chainId => useSepolia ? sepoliaChainId : mainnetChainId;
  static String get chainName => useSepolia ? 'Ethereum Sepolia' : 'Ethereum Mainnet';
  static String get rpcUrl => useSepolia ? sepoliaRpc : mainnetRpc;
}
