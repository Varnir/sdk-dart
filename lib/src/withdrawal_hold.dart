// The new-recipient withdrawal hold (the new-recipient hold design): the
// types VarnirClient reports a hold with, and the pure parsing and key rules
// behind them. Ported from the reference's withdrawal-hold.ts; no I/O here.
//
// Every shape is the one Varnir.CryptoTransfer writes: the `hold` block on an
// `l1.presign` or `l2.hold` stream, what `returnToRemote` carries, and the
// identity's `withdrawHold` setting. Until the contract's kill switch is on,
// nothing on the ledger carries a `hold`, so every parser answers null.

/// Hold length: the contract's HOLDMS (24 hours).
const int holdMs = 24 * 60 * 60 * 1000;

/// How long turning the protection off takes: the contract's
/// HOLDDISABLEDELAYMS (24 hours).
const int holdDisableDelayMs = 24 * 60 * 60 * 1000;

/// Wrong speed-up codes before speed-up locks: the contract's HOLDMAXATTEMPTS.
const int holdMaxAttempts = 5;

/// Items per `holdlearn` transaction: the contract's HOLDLEARNMAX, counting
/// `$r.sign<N>` streams and `umids` together.
const int holdLearnBatch = 20;

/// The speed-up code's shape: 16 characters from Varnir.Recovery's alphabet
/// (no 0, 1, I, L or O).
final RegExp holdCodePattern = RegExp(
  r'^[23456789ABCDEFGHJKMNPQRSTUVWXYZ]{16}$',
);

/// Where a hold stands.
enum TransferHoldState {
  /// Nothing has gone out yet; cancel or speed-up are still possible.
  held('held'),

  /// The owner redeemed the emailed code with the owner key.
  releasedEarly('released-early'),

  /// The full amount went back to the sender's balance.
  cancelled('cancelled'),

  /// `until` has passed. Implicit on the ledger (its state still says held);
  /// worked out here from the clock.
  released('released');

  const TransferHoldState(this.wire);

  /// The spelling every Varnir SDK uses.
  final String wire;
}

/// A payment the ledger accepted and debited, but holds for 24 hours because
/// it is this identity's first payment to that recipient.
class TransferHold {
  const TransferHold({
    required this.id,
    required this.until,
    required this.state,
    this.reason = 'new-address',
    this.emailed,
    required this.kind,
    required this.attemptsLeft,
  });

  /// The hold's own stream id: the `l1.presign` of a withdrawal, the `l2.hold`
  /// of a ledger transfer. What speedUpTransfer and cancelHeldTransfer take.
  final String id;

  /// ISO instant the hold ends by itself, on the ledger's consensus clock.
  final String until;

  final TransferHoldState state;

  /// Always "new-address".
  final String reason;

  /// True once the gateway recorded the email, false when there is no email
  /// on file, null when not known yet (a fresh send result is usually null).
  final bool? emailed;

  /// "l1" for an on-chain withdrawal, "l2" for a transfer on the ledger.
  final String kind;

  /// Wrong speed-up codes left before speed-up locks for good.
  final int attemptsLeft;

  /// The reference's JSON shape, field for field.
  Map<String, Object?> toJson() => {
    'id': id,
    'until': until,
    'state': state.wire,
    'reason': reason,
    'emailed': emailed,
    'kind': kind,
    'attemptsLeft': attemptsLeft,
  };

  /// Reads the reference's JSON shape back, or null when it is not one.
  static TransferHold? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final until = json['until'];
    final state = TransferHoldState.values
        .where((s) => s.wire == json['state'])
        .firstOrNull;
    if (id is! String || until is! String || state == null) return null;
    final kind = json['kind'] == 'l2' ? 'l2' : 'l1';
    final left = json['attemptsLeft'];
    return TransferHold(
      id: id,
      until: until,
      state: state,
      emailed: json['emailed'] is bool ? json['emailed'] as bool : null,
      kind: kind,
      attemptsLeft: left is num ? left.toInt() : holdMaxAttempts,
    );
  }
}

/// Upper-cased, spaces and dashes removed - the normalisation Varnir.Recovery
/// applies to a guardian code.
String normaliseHoldCode(String code) =>
    code.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');

/// Whether a code could possibly be right. A code that fails this is never
/// sent, so it never costs an attempt.
bool isPlausibleHoldCode(String code) =>
    holdCodePattern.hasMatch(normaliseHoldCode(code));

/// The network half of a known-recipient key: Varnir.CryptoTransfer's own
/// `canonicalNetwork()` (TRX-NILE and niles are one network).
String holdKeyNetwork(String network) {
  final lower = network.toLowerCase();
  switch (lower) {
    case 'trx-nile':
    case 'niles':
      return 'niles';
    case 'trx-shasta':
    case 'shasta':
      return 'shasta';
    default:
      return lower;
  }
}

final RegExp _evmAddress = RegExp(r'^0x[0-9a-fA-F]{40}$');

/// The `withdrawHold.known` key for an L1 address: `<network>:<address>`,
/// an EVM address lower-cased, anything else kept exactly (after trimming).
String withdrawalHoldKey(String network, String address) {
  final trimmed = address.trim();
  final addr = _evmAddress.hasMatch(trimmed) ? trimmed.toLowerCase() : trimmed;
  return '${holdKeyNetwork(network)}:$addr';
}

/// The `withdrawHold.known` key for a Varnir identity paid on the ledger.
String ledgerHoldKey(String identity) => 'ledger:${identity.toLowerCase()}';

/// A parseable instant, or null. The reference's `Date.parse` check.
DateTime? _instant(Object? value) =>
    value is String && value.isNotEmpty ? DateTime.tryParse(value) : null;

/// Reads a raw `hold` block, or null when it is not one.
///
/// FAILS SAFE: an unknown `state` reads as held (or released once `until`
/// has passed), never as released early, so a shape change can only make a
/// payment look less settled than it is. The ledger never records "no email
/// on file", so [TransferHold.emailed] is true or null here.
TransferHold? parseTransferHold(
  Object? raw, {
  String? id,
  String? kind,
  DateTime? now,
}) {
  if (raw is! Map) return null;
  final untilText = raw['until'];
  final until = _instant(untilText);
  if (until == null) return null;
  final holdId = raw['id'] is String && (raw['id'] as String).isNotEmpty
      ? raw['id'] as String
      : raw['stream'] is String && (raw['stream'] as String).isNotEmpty
      ? raw['stream'] as String
      : id;
  if (holdId == null || holdId.isEmpty) return null;

  final at = now ?? DateTime.now();
  final TransferHoldState state;
  switch (raw['state']) {
    case 'cancelled':
      state = TransferHoldState.cancelled;
    case 'released-early':
      state = TransferHoldState.releasedEarly;
    case 'released':
      state = TransferHoldState.released;
    default:
      state = until.isAfter(at)
          ? TransferHoldState.held
          : TransferHoldState.released;
  }

  final notify = raw['notify'];
  final emailed =
      notify is Map &&
          notify['sentAt'] is String &&
          (notify['sentAt'] as String).isNotEmpty
      ? true
      : null;
  final failedRaw = raw['failedAttempts'];
  final failed = failedRaw is num && failedRaw.isFinite ? failedRaw.floor() : 0;
  final holdKind = raw['kind'] == 'l1' || raw['kind'] == 'l2'
      ? raw['kind'] as String
      : (kind ?? 'l1');
  final left = holdMaxAttempts - (failed < 0 ? 0 : failed);
  return TransferHold(
    id: holdId,
    until: untilText as String,
    state: state,
    emailed: emailed,
    kind: holdKind,
    attemptsLeft: left < 0 ? 0 : left,
  );
}

/// Which kind of hold a stream document is: an `l1.presign` carries the
/// withdrawal's `toAddress` / `wallet` (or `preSignedStream`); an `l2.hold`
/// carries none of them. The contract's own `hold.kind` wins over this.
String holdKindOfDoc(Map doc) =>
    doc['toAddress'] is String ||
        doc['wallet'] is String ||
        doc['preSignedStream'] is String
    ? 'l1'
    : 'l2';

/// The invoice wallet a held ledger payment of an invoice reserves, or null
/// for any other hold. A held `payinvoice` (Varnir.CryptoTransfer) records
/// `invoice: {id, wallet, key, tenantId}` on its `l2.hold` stream, and the
/// contract refuses a cancel or release of that hold unless it names this
/// wallet as `$o.wallet`. Ported from `heldInvoiceWallet` in
/// withdrawal-hold.ts.
String? heldInvoiceWallet(Object? doc) {
  if (doc is! Map) return null;
  final invoice = doc['invoice'];
  if (invoice is! Map) return null;
  final wallet = invoice['wallet'];
  return wallet is String && wallet.isNotEmpty ? wallet : null;
}

/// The hold a transaction's `$responses` report, if any: one level into each
/// response, and into arrays, for an object with a `hold` block.
TransferHold? holdFromResponses(
  Object? responses,
  String kind, {
  DateTime? now,
}) {
  if (responses is! List) return null;
  TransferHold? visit(Object? value, int depth) {
    if (value == null || depth > 2) return null;
    if (value is List) {
      for (final item in value) {
        final found = visit(item, depth + 1);
        if (found != null) return found;
      }
      return null;
    }
    if (value is! Map) return null;
    final hold = value['hold'];
    if (hold is Map) {
      return parseTransferHold(
        hold,
        id: value['id'] is String ? value['id'] as String : null,
        kind: kind,
        now: now,
      );
    }
    return null;
  }

  for (final response in responses) {
    final found = visit(response, 0);
    if (found != null) return found;
  }
  return null;
}

/// The protection setting, read off the identity stream (`withdrawHold`).
class WithdrawalHoldSetting {
  const WithdrawalHoldSetting({
    required this.enabled,
    this.disableAt,
    required this.configured,
    required this.known,
  });

  /// Whether new recipients are held right now.
  final bool enabled;

  /// When a turn-off takes effect, while it is still pending; else null.
  final String? disableAt;

  /// Whether the identity has ever written a setting. False: the default
  /// applies, which is off until the owner turns it on.
  final bool configured;

  /// The known-recipient keys ([withdrawalHoldKey] / [ledgerHoldKey]) that
  /// are settled, not a pending entry still inside its own hold.
  final List<String> known;

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'disableAt': disableAt,
    'configured': configured,
    'known': known,
  };
}

/// Reads `withdrawHold` off an identity stream document.
///
/// A turn-off applies only from `disableAt`: still in the future reads as on
/// now; passed, or `enabled: false` with no `disableAt`, reads as off. An
/// absent block, or one without `enabled: true`, reads as off.
WithdrawalHoldSetting readWithdrawalHoldSetting(
  Object? stream, {
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  final block = stream is Map && stream['withdrawHold'] is Map
      ? stream['withdrawHold'] as Map
      : null;
  final known = <String>[];
  final knownMap = block != null && block['known'] is Map
      ? block['known'] as Map
      : const {};
  for (final entry in knownMap.entries) {
    final until = entry.value is Map ? _instant(entry.value['until']) : null;
    // A pending entry becomes known only once its own hold has run out.
    if (until == null || !until.isAfter(at)) known.add('${entry.key}');
  }
  if (block == null) {
    return WithdrawalHoldSetting(
      enabled: false,
      configured: false,
      known: known,
    );
  }
  final disableAt = _instant(block['disableAt']);
  if (disableAt != null) {
    final pending = disableAt.isAfter(at);
    return WithdrawalHoldSetting(
      enabled: pending,
      disableAt: pending ? block['disableAt'] as String : null,
      configured: true,
      known: known,
    );
  }
  return WithdrawalHoldSetting(
    enabled: block['enabled'] == true,
    configured: true,
    known: known,
  );
}
