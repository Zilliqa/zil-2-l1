import 'legacy_claim_calldata.dart';
import 'merkle_proof.dart';

/// Calldata of the escrow's (L1Escrow's) claims, each with the account's leaf: its amount and Merkle proof. Without a leaf (a key added by a correction only) it is sent as amount 0 and no proof, which the
/// escrow accepts for a key with an override and the relayer refuses.
class EthereumClaimCalldata {
  const EthereumClaimCalldata._();

  /// claim(address,uint64,bytes,uint256,bytes32[])
  static const signedSelector = 'c9b5c5ca';

  /// claim(uint256[2],uint256[2][2],uint256[2],uint256[4],uint256,bytes32[])
  static const zkSelector = 'dbe45fa3';

  /// claim(uint256,bytes32[]): the account's own transaction
  static const directSelector = '2f52ebb7';

  /// The EIP-712 claim: head (account, deadline, signature offset, amount, proof offset), then the signature and
  /// the proof.
  static String encodeSigned({
    required String account,
    required int deadline,
    required String signature,
    required LeafProof? leaf,
  }) {
    final normalizedAccount = account.toLowerCase();
    if (!RegExp(r'^0x[0-9a-f]{40}$').hasMatch(normalizedAccount)) {
      throw const FormatException('The claim account is not a valid EVM address.');
    }
    final sig = signature.startsWith('0x') ? signature.substring(2) : signature;
    if (!RegExp(r'^[0-9a-fA-F]{130}$').hasMatch(sig)) {
      throw const FormatException('The EIP-712 signature must be 65 bytes.');
    }
    const signatureWords = 3; // 65 bytes, padded to 96
    final signatureOffset = 5 * 32;
    final proofOffset = signatureOffset + 32 + signatureWords * 32;
    return '0x$signedSelector'
        '${_pad(normalizedAccount.substring(2))}'
        '${_word(BigInt.from(deadline))}'
        '${_word(BigInt.from(signatureOffset))}'
        '${_word(leaf?.amount ?? BigInt.zero)}'
        '${_word(BigInt.from(proofOffset))}'
        '${_word(BigInt.from(65))}'
        '${sig.toLowerCase().padRight(signatureWords * 64, '0')}'
        '${_array(leaf)}';
  }

  /// The ZK claim from the ZKP app's calldata (its `claim(uint256[2],uint256[2][2],uint256[2],uint256[4])`), with
  /// the source account's leaf appended.
  static String encodeZk({required String zkpAppCalldata, required LeafProof? leaf}) {
    if (LegacyClaimCalldata.tryParse(zkpAppCalldata) == null) {
      throw const FormatException('Not the ZKP app\'s claim calldata.');
    }
    var hex = zkpAppCalldata.trim();
    if (hex.startsWith('0x') || hex.startsWith('0X')) hex = hex.substring(2);
    final proofWords = hex.substring(LegacyClaimCalldata.selector.length).toLowerCase(); // 12 static words
    return '0x$zkSelector$proofWords'
        '${_word(leaf?.amount ?? BigInt.zero)}'
        '${_word(BigInt.from(14 * 32))}'
        '${_array(leaf)}';
  }

  /// The account's own claim, sent from its wallet.
  static String encodeDirect({required LeafProof? leaf}) =>
      '0x$directSelector'
      '${_word(leaf?.amount ?? BigInt.zero)}'
      '${_word(BigInt.from(2 * 32))}'
      '${_array(leaf)}';

  static String _array(LeafProof? leaf) {
    final proof = leaf?.proof ?? const [];
    return '${_word(BigInt.from(proof.length))}'
        '${proof.map((p) => MerkleProof.toHex(p).substring(2)).join()}';
  }

  static String _word(BigInt value) => value.toRadixString(16).padLeft(64, '0');

  static String _pad(String hex) => hex.padLeft(64, '0');
}
