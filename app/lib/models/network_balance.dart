class NetworkBalance {
  const NetworkBalance._({required this.wei, this.error});

  const NetworkBalance.success(BigInt balanceWei) : this._(wei: balanceWei);

  const NetworkBalance.failure(String message)
    : this._(wei: null, error: message);

  final BigInt? wei;
  final String? error;

  bool get succeeded => wei != null;

  String formattedAmount(String tokenSymbol) {
    final balance = wei;
    if (balance == null) return 'Unavailable';

    final weiPerEther = BigInt.from(10).pow(18);
    final whole = balance ~/ weiPerEther;
    final fractional = (balance % weiPerEther)
        .toString()
        .padLeft(18, '0')
        .replaceFirst(RegExp(r'0+$'), '');
    return fractional.isEmpty
        ? '$whole $tokenSymbol'
        : '$whole.$fractional $tokenSymbol';
  }
}
