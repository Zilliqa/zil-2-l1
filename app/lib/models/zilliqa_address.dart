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

  /// The 20-byte hex address (lowercase `0x…`) of a bech32 `zil1…` address. Throws a [FormatException] for anything
  /// else: another prefix, mixed case, a character outside the bech32 alphabet, a wrong length or a bad checksum.
  static String toHex(String address) {
    if (address != address.toLowerCase() && address != address.toUpperCase()) {
      throw FormatException('A bech32 address is all lowercase or all uppercase.');
    }
    final lower = address.toLowerCase();
    const prefix = '${_humanReadablePart}1';
    // 20 bytes = 32 five-bit values, plus a 6-value checksum
    if (!lower.startsWith(prefix) || lower.length != prefix.length + 32 + 6) {
      throw FormatException('Expected a zil1… address.');
    }
    final values = [
      for (final char in lower.substring(prefix.length).split(''))
        _charset.contains(char) ? _charset.indexOf(char) : throw FormatException('Not a bech32 character: $char.'),
    ];
    final expandedHrp = [
      for (final codeUnit in _humanReadablePart.codeUnits) codeUnit >> 5,
      0,
      for (final codeUnit in _humanReadablePart.codeUnits) codeUnit & 31,
    ];
    if (_polymod([...expandedHrp, ...values]) != 1) {
      throw FormatException('The zil1… address has a bad checksum.');
    }
    // 32 values carry 160 bits exactly: no padding to drop
    final bytes = _convertBits(values.sublist(0, 32), 5, 8);
    return '0x${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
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
