// Prediction-markets access and tenant membership: the pure halves. Ported
// from the reference's markets-access-message.ts and tenant-membership.ts.

/// The tag line that starts a markets join request.
const String marketsAccessJoinPrefix = 'Markets access: join\n';

/// The tag line that starts a markets leave request.
const String marketsAccessLeavePrefix = 'Markets access: leave\n';

/// An operator name as a brand may spell it: 1 to 32 letters, digits,
/// spaces or . & ' -
final RegExp marketsOperatorName = RegExp(r"^[A-Za-z0-9 .&'-]{1,32}$");

/// The text a user signs (as a Varnir signed message) to join an operator's
/// prediction markets, or with [leave] to leave them. A join can never be
/// replayed as a leave: the texts differ. [at] is ms since the epoch.
String marketsAccessMessage({
  required String operator,
  required String tenant,
  required String identity,
  required String nonce,
  required int at,
  bool leave = false,
}) {
  final words = leave
      ? '${marketsAccessLeavePrefix}Leave $operator markets: stop showing my activity on its scanner.'
      : '${marketsAccessJoinPrefix}Join $operator markets and show my activity on its scanner.';
  return '$words\ntenant: $tenant\nidentity: $identity\nnonce: $nonce\ntime: $at';
}

final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// The tenant master id a membership record names (`tm.m`), or null for an
/// older record without one, a malformed value, or no record. Pass the `tm`
/// field of an identity stream, not the whole stream.
String? membershipMasterOf(Object? tm) {
  if (tm is! Map) return null;
  final m = tm['m'];
  return m is String && _hex64.hasMatch(m) ? m : null;
}
