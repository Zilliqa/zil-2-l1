class LegacyClaimCalldata {
  const LegacyClaimCalldata({
    required this.sourceAddress,
    required this.destinationAddress,
    required this.chainId,
    required this.publicInputs,
  });

  static const selector = 'cf1c9461';
  static const _argumentWordCount = 12;

  final String sourceAddress;
  final String destinationAddress;
  final BigInt chainId;

  /// The proof's four public inputs [oldAddress, newAddress, domain, isHardened] as their ABI words (256 hex digits):
  /// the escrow pays a proof with these inputs only once.
  final String publicInputs;

  static LegacyClaimCalldata? tryParse(String calldata) {
    var hex = calldata.trim();
    if (hex.startsWith('0x') || hex.startsWith('0X')) {
      hex = hex.substring(2);
    }

    if (hex.length != selector.length + _argumentWordCount * 64 ||
        !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex) ||
        hex.substring(0, selector.length).toLowerCase() != selector) {
      return null;
    }

    final firstSignal = selector.length + 8 * 64;
    final sourceWord = hex.substring(firstSignal, firstSignal + 64);
    final destinationWord = hex.substring(firstSignal + 64, firstSignal + 128);
    final chainWord = hex.substring(firstSignal + 128, firstSignal + 192);

    return LegacyClaimCalldata(
      sourceAddress: '0x${sourceWord.substring(24)}',
      destinationAddress: '0x${destinationWord.substring(24)}',
      chainId: BigInt.parse(chainWord, radix: 16),
      publicInputs: hex.substring(firstSignal).toLowerCase(),
    );
  }
}
