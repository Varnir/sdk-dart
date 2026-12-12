/// Converts a human decimal amount to the asset's smallest unit.
///
/// The amount is a STRING on purpose, and there is no `double` overload. A
/// double cannot hold 18 decimal places; at wei scale the rounding error is
/// whole tokens. Every Varnir SDK makes the same choice.
///
/// Excess precision is an error rather than truncation: truncating moves a
/// different amount than the caller wrote. So is an amount that comes to zero.
/// Exponent notation ("1e-7", what formatting through a double produces) is
/// refused as not a plain decimal.
///
/// Throws [FormatException].
String toRawAmount(String amount, int decimals) {
  if (decimals < 0) {
    throw FormatException('decimals must not be negative, got $decimals');
  }
  final trimmed = amount.trim();
  if (trimmed.isEmpty ||
      trimmed == '.' ||
      !RegExp(r'^\d*(\.\d*)?$').hasMatch(trimmed)) {
    throw FormatException(
      "'$trimmed' is not a plain non-negative decimal amount.",
    );
  }
  final dot = trimmed.indexOf('.');
  final whole = dot < 0 ? trimmed : trimmed.substring(0, dot);
  final fraction = dot < 0 ? '' : trimmed.substring(dot + 1);
  if (fraction.length > decimals) {
    throw FormatException(
      "Amount '$trimmed' has more than $decimals decimal places, which this "
      'asset can\'t represent. Refusing rather than truncating, because '
      'truncating would move a different amount than you wrote.',
    );
  }
  final raw =
      '${whole.isEmpty ? '0' : whole}${fraction.padRight(decimals, '0')}'
          .replaceFirst(RegExp(r'^0+(?=\d)'), '');
  if (raw == '0') throw FormatException("Amount '$trimmed' rounds to zero.");
  return raw;
}

/// The inverse of [toRawAmount]: a smallest-unit integer as a human decimal
/// string, with no trailing zeros and no trailing dot.
///
/// A value that is not a plain non-negative integer is returned unchanged,
/// as the reference does - this is for display, and a display that throws on
/// an unexpected row shows nothing at all.
String fromRawAmount(String raw, int decimals) {
  if (!RegExp(r'^\d+$').hasMatch(raw)) return raw;
  final padded = raw.padLeft(decimals + 1, '0');
  final split = padded.length - decimals;
  final whole = padded.substring(0, split);
  final fraction = padded.substring(split).replaceFirst(RegExp(r'0+$'), '');
  return fraction.isEmpty ? whole : '$whole.$fraction';
}
