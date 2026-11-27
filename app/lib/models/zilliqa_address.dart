class ZilliqaAddress {
  ZilliqaAddress._();

  static const _humanReadablePart = 'zil';
  static const _charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
  static const _generators = [
    0x3b6a57b2,
    0x26508e6d,
    0x1ea119fa,
    0x3d4233dd,
    0x2a1462b3,
  ];

  static String fromHex(String address) {
    if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(address)) {
      throw FormatException('Expected a 20-byte hex address.');
    }

    final bytes = [
      for (var index = 2; index < address.length; index += 2)
        int.parse(address.substring(index, index + 2), radix: 16),
    ];
    final data = _convertBits(bytes, 8, 5);
    final expandedHrp = [
      for (final codeUnit in _humanReadablePart.codeUnits) codeUnit >> 5,
      0,
      for (final codeUnit in _humanReadablePart.codeUnits) codeUnit & 31,
    ];
    final polymod = _polymod([...expandedHrp, ...data, 0, 0, 0, 0, 0, 0]) ^ 1;
    final checksum = [
      for (var index = 0; index < 6; index++)
        (polymod >> (5 * (5 - index))) & 31,
    ];

    return '$_humanReadablePart'
        '1${[...data, ...checksum].map((value) => _charset[value]).join()}';
  }

  static List<int> _convertBits(List<int> values, int from, int to) {
    var accumulator = 0;
    var bits = 0;
    final result = <int>[];
    final maxValue = (1 << to) - 1;

    for (final value in values) {
      accumulator = (accumulator << from) | value;
      bits += from;
      while (bits >= to) {
        bits -= to;
        result.add((accumulator >> bits) & maxValue);
      }
    }

    if (bits > 0) {
      result.add((accumulator << (to - bits)) & maxValue);
    }
    return result;
  }

  static int _polymod(List<int> values) {
    var checksum = 1;
    for (final value in values) {
      final top = checksum >> 25;
      checksum = ((checksum & 0x1ffffff) << 5) ^ value;
      for (var index = 0; index < _generators.length; index++) {
        if (((top >> index) & 1) != 0) {
          checksum ^= _generators[index];
        }
      }
    }
    return checksum;
  }
}
