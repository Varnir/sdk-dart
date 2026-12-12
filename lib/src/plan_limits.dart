// The plan-limit refusal every gate answers with, and where Advanced (MPC)
// wallets are offered. Ported from @varnir/plan-limits (parsePlanLimit,
// planLimitMessage, advancedOffered) and the reference's advanced-wallets.ts.
import 'networks.dart';

/// The display name of each published plan.
const Map<String, String> planNames = {
  'free': 'Free',
  'lite': 'Lite',
  'hobbyist': 'Hobbyist',
  'trader': 'Trader',
  'enterprise': 'Enterprise',
};

const List<String> _limitNames = [
  'standardWallets',
  'advancedWallets',
  'pendingInvoices',
  'openOrders',
  'csvExport',
];

/// Whether MPC (Advanced wallets) is switched on per environment. Off on
/// production until the MPC replacement ships.
const Map<String, bool> mpcEnabled = {'testnet': true, 'production': false};

/// Which chain families have Advanced (MPC) wallets at all.
const Map<String, bool> advancedFamilies = {
  'evm': true,
  'tron': true,
  'solana': false,
  'bitcoin': true,
};

/// A plan cap's refusal, rebuilt locally from the server's facts.
class PlanLimitRefusal {
  const PlanLimitRefusal({
    required this.limit,
    required this.planId,
    required this.planName,
    required this.count,
    required this.cap,
    this.network,
    this.stale = false,
    this.over = false,
    required this.error,
  });

  /// Always "plan_limit".
  String get code => 'plan_limit';

  /// standardWallets, advancedWallets, pendingInvoices, openOrders or
  /// csvExport.
  final String limit;
  final String planId;

  /// The plan's display name ("Free", "Acme Desk Pro").
  final String planName;

  /// How many the identity already has.
  final num count;
  final num cap;

  /// Set for a per-network wallet cap.
  final String? network;

  /// The plan could not be read, so Free's limits were applied.
  final bool stale;

  /// The account is already PAST this wallet cap.
  final bool over;

  /// The neutral sentence for the refusal (planLimitMessage).
  final String error;

  Map<String, Object?> toJson() => {
    'code': code,
    'limit': limit,
    'planId': planId,
    'planName': planName,
    'count': count,
    'cap': cap,
    'network': ?network,
    if (stale) 'stale': true,
    if (over) 'over': true,
    'error': error,
  };
}

String _plural(num n, String one, String many) =>
    '${_num(n)} ${n == 1 ? one : many}';

/// A JSON number as JavaScript prints it: no ".0" on a whole number.
String _num(num n) => n == n.truncate() ? '${n.truncate()}' : '$n';

/// The plain sentence for a refusal. Neutral on purpose: it names the limit
/// and the count, never a price, a plan to buy or a link (App Store rule
/// 3.1.1).
String planLimitMessage({
  required String limit,
  required String planName,
  required num count,
  required num cap,
  String? network,
  bool stale = false,
  bool over = false,
}) {
  if (stale) {
    return "This account's plan couldn't be checked just now, so the Free "
        "plan's limits were applied. Try again shortly.";
  }
  final plan = 'The $planName plan';
  final where = network != null && network.isNotEmpty
      ? ' on ${network.toUpperCase()}'
      : '';
  if (over && (limit == 'standardWallets' || limit == 'advancedWallets')) {
    final kind = limit == 'standardWallets' ? 'Standard' : 'Advanced';
    return '$plan allows ${_plural(cap, '$kind wallet', '$kind wallets')}$where, '
        'and this account has ${_num(count)}. New wallets, invoices and orders are '
        'paused while it has more than that. Deposits and withdrawals keep working.';
  }
  switch (limit) {
    case 'pendingInvoices':
      return '$plan allows ${_plural(cap, 'pending invoice', 'pending invoices')}, '
          'and this account has ${_num(count)}. An invoice stops counting once it '
          'is paid, cancelled or expired.';
    case 'openOrders':
      return '$plan allows ${_plural(cap, 'open order', 'open orders')} on the '
          'book, and this account has ${_num(count)}. Cancel one, or wait for one '
          'to fill or expire.';
    case 'standardWallets':
      return '$plan allows ${_plural(cap, 'Standard wallet', 'Standard wallets')}'
          '$where, and this account has ${_num(count)}.';
    case 'advancedWallets':
      return cap == 0
          ? 'Advanced (MPC-TSS) wallets are not included in the $planName plan.'
          : '$plan allows ${_plural(cap, 'Advanced wallet', 'Advanced wallets')}'
                '$where, and this account has ${_num(count)}.';
    default:
      return 'CSV export is not included in the $planName plan.';
  }
}

/// A `plan_limit` refusal out of any parsed response body, or null.
///
/// The sentence is rebuilt locally rather than trusting the server's words,
/// so a client always shows the same neutral sentence whatever was sent.
PlanLimitRefusal? parsePlanLimit(Object? body) {
  if (body is! Map) return null;
  if (body['code'] != 'plan_limit') return null;
  final limit = body['limit'];
  if (limit is! String || !_limitNames.contains(limit)) return null;
  final planId = body['planId'];
  final count = body['count'];
  final cap = body['cap'];
  if (planId is! String || planId.isEmpty || count is! num || cap is! num) {
    return null;
  }
  final given = body['planName'];
  final planName = given is String && given.isNotEmpty
      ? (given.length > 60 ? given.substring(0, 60) : given)
      : planNames[planId] ?? 'current';
  final network =
      body['network'] is String && (body['network'] as String).isNotEmpty
      ? body['network'] as String
      : null;
  final stale = body['stale'] == true;
  final over = body['over'] == true;
  return PlanLimitRefusal(
    limit: limit,
    planId: planId,
    planName: planName,
    count: count,
    cap: cap,
    network: network,
    stale: stale,
    over: over,
    error: planLimitMessage(
      limit: limit,
      planName: planName,
      count: count,
      cap: cap,
      network: network,
      stale: stale,
      over: over,
    ),
  );
}

/// Whether Advanced (MPC) wallets are offered on [networkCode] in
/// [environment] ("testnet" or "production"). A network the registry does
/// not know is refused.
bool advancedOfferedOn(String networkCode, String environment) {
  final family = networkFamily(networkCode);
  return (mpcEnabled[environment] ?? false) &&
      family != null &&
      advancedFamilies[family] == true;
}

/// Whether the network's chain has Advanced wallets at all, in any
/// environment.
bool advancedSupportedOn(String networkCode) {
  final family = networkFamily(networkCode);
  return family != null && advancedFamilies[family] == true;
}
