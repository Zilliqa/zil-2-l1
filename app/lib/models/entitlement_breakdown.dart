/// Where an entitlement comes from, as `zil-snapshot merkle --components` publishes it (`components/<prefix>.csv`,
/// rows `key,balance,stake,unbonding,rewards,commission,lst_value,escrow` in wei). Only entries that are more than a
/// wallet balance have a row. The Merkle root does not cover these files, so a breakdown counts only if its parts add
/// up to the entry's amount in the list.
class EntitlementBreakdown {
  const EntitlementBreakdown(this.amounts);

  /// What each part is, in the order of [amounts] and of the published columns.
  static const parts = [
    'Wallet balance',
    'Staked in a delegation pool',
    'Unstaked, not yet withdrawn',
    'Unclaimed staking rewards',
    'Unpaid validator commission',
    'Liquid staking tokens, valued in ZIL',
    'Moved to the Zilliqa 2 escrow: the legacy account\'s balance and its Zilliqa 1 stake, pending withdrawals, unclaimed rewards and validator commissions',
  ];

  final List<BigInt> amounts;

  /// The parts with an amount, as (label, wei) in the published order.
  List<(String, BigInt)> get nonZero => [
        for (var i = 0; i < parts.length; i++)
          if (amounts[i] > BigInt.zero) (parts[i], amounts[i]),
      ];

  /// The breakdown of [keyHex] (`0x…`, lowercase) in a components file, or null if it has none or its parts do not
  /// add up to [total].
  static EntitlementBreakdown? find({required String csv, required String keyHex, required BigInt total}) {
    for (final line in csv.split('\n')) {
      final fields = line.trim().split(',');
      if (fields.length != parts.length + 1 || fields[0].toLowerCase() != keyHex) continue;
      final amounts = fields.skip(1).map(BigInt.tryParse).toList();
      if (amounts.any((a) => a == null || a < BigInt.zero)) return null;
      final breakdown = EntitlementBreakdown(amounts.cast<BigInt>());
      return breakdown.amounts.fold(BigInt.zero, (a, b) => a + b) == total ? breakdown : null;
    }
    return null;
  }
}
