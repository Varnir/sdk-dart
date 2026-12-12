// Approved exchange orders (treasury trading design, sections 5 and 5.14):
// what the client reads off the ledger for them. Ported from the reference's
// order-proposals.ts; pure, so testable without a network.
//
// An order that needs a second key's approval is raised with Varnir.Swap
// `proposeOrder`, approved with `approveOrder` (which moves the whole give out
// of the balance into `orderHold[orderHash]` on the identity's own stream),
// and then settles from that hold.

/// An order proposal, read off its own `swap.order-proposal` stream - the
/// authority on its terms.
class OrderProposal {
  const OrderProposal({
    required this.id,
    required this.identity,
    required this.order,
    required this.sig,
    required this.orderHash,
    this.proposedBy,
    this.at,
    this.expiresAt,
    required this.isExpired,
    this.approved,
    this.approvedAt,
    this.approvedBy,
    this.voided,
    this.voidedAt,
    this.voidedBy,
  });

  /// The proposal's stream id - what approveOrder and voidOrderProposal take.
  final String id;

  /// The identity the order is for.
  final String identity;

  /// The signed order, as stored (maker, give, want, expire, salt, domain).
  final Map<String, dynamic> order;

  /// The order signature, by the proposing key.
  final String sig;
  final String orderHash;

  /// The hash of the key that raised it. The approver must be another key.
  final String? proposedBy;

  /// When it was raised (the ledger's consensus time), as stored.
  final String? at;

  /// When it stops being approvable.
  final String? expiresAt;

  /// Past [expiresAt] (a missing one reads as expired, as Varnir.Swap reads
  /// it) or past the order's own `expire`.
  final bool isExpired;

  /// The approving transaction's umid, else null.
  final String? approved;
  final String? approvedAt;
  final String? approvedBy;

  /// The voiding transaction's umid, else null.
  final String? voided;
  final String? voidedAt;
  final String? voidedBy;
}

/// An order proposal waiting for an approving key, as summarised on the
/// identity's own stream.
class PendingOrderApproval {
  const PendingOrderApproval({
    required this.id,
    required this.orderHash,
    required this.give,
    required this.want,
    this.expire,
    this.proposedBy,
    this.at,
    this.expiresAt,
    required this.isExpired,
  });

  final String id;
  final String orderHash;

  /// `{network, token, amount}`, raw units.
  final Map<String, dynamic> give;
  final Map<String, dynamic> want;

  /// The order's own expiry, ms since the epoch.
  final int? expire;
  final String? proposedBy;
  final String? at;
  final String? expiresAt;
  final bool isExpired;
}

String? _str(Object? v) => v is String && v.isNotEmpty ? v : null;

/// FAIL-CLOSED, as the contract reads it: a missing or unreadable instant is
/// already past.
bool isInstantPast(String? at, DateTime now) {
  if (at == null || at.isEmpty) return true;
  final parsed = DateTime.tryParse(at);
  return parsed == null || !now.isBefore(parsed);
}

/// An order proposal from its stream document, or null when the document is
/// not one (`kind: "swap-order"`).
OrderProposal? orderProposalFromDoc(
  String id,
  Map<String, dynamic>? doc, {
  DateTime? now,
}) {
  if (doc == null || doc['kind'] != 'swap-order' || doc['order'] is! Map) {
    return null;
  }
  final at = now ?? DateTime.now();
  final order = (doc['order'] as Map).cast<String, dynamic>();
  final expiresAt = _str(doc['expiresAt']);
  final expire = num.tryParse('${order['expire']}');
  return OrderProposal(
    id: id,
    identity: _str(doc['identity']) ?? '',
    order: order,
    sig: _str(doc['sig']) ?? '',
    orderHash: _str(doc['orderHash']) ?? '',
    proposedBy: _str(doc['proposedBy']),
    at: _str(doc['at']),
    expiresAt: expiresAt,
    isExpired:
        isInstantPast(expiresAt, at) ||
        !(expire != null && expire > at.millisecondsSinceEpoch),
    approved: _str(doc['approved']),
    approvedAt: _str(doc['approvedAt']),
    approvedBy: _str(doc['approvedBy']),
    voided: _str(doc['voided']),
    voidedAt: _str(doc['voidedAt']),
    voidedBy: _str(doc['voidedBy']),
  );
}

/// JavaScript's `BigInt(string)`: surrounding whitespace ignored, an empty
/// string is zero, anything else unparseable is null.
BigInt? _bigOrNull(Object? v) {
  if (v is! String) return null;
  final t = v.trim();
  return t.isEmpty ? BigInt.zero : BigInt.tryParse(t);
}

/// Whether an order giving [give] (`{network, token, amount}`, raw units)
/// needs a second key's approval before it can trade - Varnir.Swap's rule
/// (spec 5.9), as far as the identity's [state] and the signing key's
/// [stake] and [policy] let the client judge it:
///
/// - a treasury identity (`hasTreasury`) and a non-owner key (stake below
///   100), with the WHOLE give over `requiresTreasury` (a string, or keyed
///   `<network>.<token>`; "-1" never, "0" or missing always); or
/// - the key's own `coSignOver`, per asset first and then the top-level
///   value, armed at 0 and above, exceeded by the give.
///
/// The contract stays the authority; this decides whether to propose.
bool orderNeedsApproval(Map? state, int stake, Map? policy, Map give) {
  final amount = BigInt.parse('${give['amount']}');
  final network = '${give['network']}';
  final token = '${give['token']}';
  final hasTreasury = state?['hasTreasury'];
  if (hasTreasury != null &&
      hasTreasury != false &&
      hasTreasury != 0 &&
      hasTreasury != '' &&
      stake < 100) {
    final req = state!['requiresTreasury'];
    final Object? min = req is String
        ? req
        : req is Map
        ? (req['$network.$token'] ?? '0')
        : '0';
    if (min != '-1') {
      final threshold = _bigOrNull(min is String ? min : '$min');
      if (threshold == null || threshold == BigInt.zero || threshold < amount) {
        return true;
      }
    }
  }
  if (policy != null) {
    Map? rule;
    final rules = policy['rules'];
    if (rules is Map) {
      for (final ruleKey in rules.keys) {
        final key = '$ruleKey';
        final sep = key.indexOf(':');
        // A key with no ':' compares its whole self minus the last character
        // as the network, as String.slice(0, -1) does in the reference.
        final net = sep < 0
            ? key.substring(0, key.length - 1)
            : key.substring(0, sep);
        final tok = key.substring(sep + 1);
        if (net.toLowerCase() == network.toLowerCase() &&
            tok.toLowerCase() == token.toLowerCase()) {
          rule = rules[ruleKey] is Map ? rules[ruleKey] as Map : const {};
          break;
        }
      }
    }
    final coSignOver = rule != null && rule['coSignOver'] != null
        ? rule['coSignOver']
        : policy['coSignOver'];
    if (coSignOver != null) {
      // An unreadable threshold is the contract's to judge.
      final threshold = _bigOrNull('$coSignOver');
      if (threshold != null && threshold >= BigInt.zero && amount > threshold) {
        return true;
      }
    }
  }
  return false;
}

/// What an identity's approved orders hold, per partition key
/// (`<network>:<token>`), raw units. Empty for a recovered identity
/// (`recoveredTo` set): recovery moves its holds to the new identity.
Map<String, BigInt> heldByPartition(Map? state) {
  final held = <String, BigInt>{};
  if (state == null) return held;
  final recovered = state['recoveredTo'];
  if (recovered is String && recovered.isNotEmpty) return held;
  final holds = state['orderHold'];
  if (holds is! Map) return held;
  for (final hold in holds.values) {
    if (hold is! Map || hold['network'] is! String) continue;
    final token =
        hold['token'] is String && (hold['token'] as String).isNotEmpty
        ? hold['token'] as String
        : '#native';
    final amount = BigInt.tryParse('${hold['amount']}'.trim());
    if (amount == null) continue;
    final key = '${hold['network']}:$token';
    held[key] = (held[key] ?? BigInt.zero) + amount;
  }
  return held;
}

/// The order hashes an identity holds funds for - its approved orders, which
/// `reserved` must not count again.
Set<String> heldOrderHashes(Map? state) {
  final holds = state?['orderHold'];
  return holds is Map ? {for (final k in holds.keys) '$k'} : <String>{};
}
