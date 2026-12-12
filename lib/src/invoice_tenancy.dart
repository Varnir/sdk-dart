// The tenancy side of paying a ledger invoice (Varnir.CryptoTransfer
// `payinvoice`, ledgerInvoiceFeeContext): which invoices name a shard, which
// shard is the creator's, and whether the tenancy can price the payment now.
//
// A port of the TypeScript reference's invoice-tenancy.ts (itself a copy of
// the minigate's hold-invoice.ts), pinned by pay-invoice-tenancy.json.
// Pure apart from the `readStream` callback, which the caller backs with
// agreed ledger node reads.
import 'tenant_tag.dart';

final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');

bool _isInt(Object? v) =>
    v is int || (v is double && v.isFinite && v == v.truncateToDouble());

bool _isSafeInt(Object? v) => _isInt(v) && (v as num).abs() <= 9007199254740991;

Map<String, dynamic>? _obj(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : null;

/// How an invoice is paid on the ledger.
enum PayInvoiceKind {
  /// No tenancy (`tenantId` null or absent): `$o.invoiceTenant` must NOT be named.
  hub('hub'),

  /// A tenancy invoice the ledger pays fee-free: left unnamed.
  malformed('malformed'),

  /// A tenancy invoice: it names the creator's shard.
  tenancy('tenancy');

  const PayInvoiceKind(this.wire);
  final String wire;
}

/// Whether [inv] is a tenancy invoice that must name `$o.invoiceTenant`
/// (ledgerInvoiceFeeContext): hub (`tenantId` null), malformed (not checked:
/// paid fee-free, named or not; left unnamed) or tenancy (the creator's shard).
PayInvoiceKind invoiceTenancyOf(Map<String, dynamic> inv) {
  final tenantId = inv['tenantId'];
  if (tenantId == null && inv.containsKey('tenantId')) {
    return PayInvoiceKind.hub;
  }
  final fees = inv['fees'];
  if (tenantId is! String ||
      !_hex64.hasMatch(tenantId) ||
      fees is! Map ||
      fees['service'] is! Map) {
    return PayInvoiceKind.malformed;
  }
  return PayInvoiceKind.tenancy;
}

/// The refusal [invoiceCreatorShard] raises, with the reference's text.
class InvoiceShardError implements Exception {
  const InvoiceShardError(this.message);
  final String message;
  @override
  String toString() => message;
}

Map<String, dynamic>? _copyFeeConfig(Map<String, dynamic>? st, String tid) {
  final copy = _obj(st?['copy']);
  if (copy == null || copy['tenantId'] != tid) return null;
  return _obj(copy['feeConfig']);
}

bool _isShardOf(Map<String, dynamic>? st, String tid, int index) =>
    st != null &&
    st['kind'] == 'varnir.tenant.shard' &&
    st['tenantId'] == tid &&
    st['index'] is num &&
    (st['index'] as num) == index;

/// A shard's id and its state, as read.
typedef InvoiceShard = ({String id, Map<String, dynamic> state});

Future<InvoiceShard> _followCopies(
  String tid,
  String creator,
  int index,
  Future<Map<String, dynamic>?> Function(String id) readStream,
) async {
  final tried = <int>[];
  for (;;) {
    tried.add(index);
    final id = shardStreamId(tid, index);
    final st = await readStream(id);
    if (!_isShardOf(st, tid, index)) {
      throw const InvoiceShardError(
        'the creator shard is not a shard of the tenancy',
      );
    }
    final fc = _copyFeeConfig(st, tid);
    if (fc == null) return (id: id, state: st!);
    int next;
    try {
      next = shardIndexFor(creator, fc);
    } catch (_) {
      // The copy cannot place anyone: the contract reads it as malformed and
      // pays fee-free from any shard of the tenancy.
      return (id: id, state: st!);
    }
    if (next == index) return (id: id, state: st!);
    if (tried.contains(next) || tried.length >= 3) {
      throw const InvoiceShardError(
        "the tenancy's shard copies disagree on the creator's shard",
      );
    }
    index = next;
  }
}

/// The creator's shard of the invoice's tenancy, as the contract proves it:
/// the shard whose own copy's fee config places the creator on it. Starts
/// from the master's fee config, then follows the shard's copy (during a
/// reshard the copy may still place the creator elsewhere). The contract never
/// reads the master, so when the master cannot be read, cannot place the
/// creator, or points at a shard the node does not have yet, it starts again
/// from shard 0's copy. A shard without a fee config copy is named as the
/// master places it. Throws [InvoiceShardError] (or whatever [readStream]
/// throws).
Future<InvoiceShard> invoiceCreatorShard(
  String tenantId,
  String creator,
  Future<Map<String, dynamic>?> Function(String id) readStream,
) async {
  Object first;
  try {
    final master = await readStream(tenantId);
    if (master == null ||
        master['kind'] != 'varnir.tenant' ||
        master['tenantId'] != tenantId) {
      throw const InvoiceShardError('not the tenant master');
    }
    return await _followCopies(
      tenantId,
      creator,
      shardIndexFor(creator, _obj(master['feeConfig'])),
      readStream,
    );
  } catch (e) {
    first = e;
  }
  int start;
  try {
    final s0 = await readStream(shardStreamId(tenantId, 0));
    final fc = _isShardOf(s0, tenantId, 0)
        ? _copyFeeConfig(s0, tenantId)
        : null;
    if (fc == null) throw first;
    start = shardIndexFor(creator, fc);
  } catch (_) {
    throw first;
  }
  return _followCopies(tenantId, creator, start, readStream);
}

/// Why the contract would refuse a payment of an open invoice priced from
/// shard state [st] as "retry later", or null. Mirrors ledgerInvoiceFeeContext:
/// the copy must be usable (epoch, validUntil, shape), and unless the tenancy
/// is off (suspended, a sub-tenant) it needs an invoice.service credit price of
/// 1 to 1,000,000.
String? invoiceUnpriceable(
  Map<String, dynamic>? st,
  String tenantId,
  int nowMs,
) {
  final copy = _obj(st?['copy']);
  if (copy == null) return 'the shard holds no fee config copy yet';
  if (copy['epoch'] != copyEpoch) {
    return "the shard's fee config copy is from another contract epoch";
  }
  final validUntil = copy['validUntil'];
  if (!_isSafeInt(validUntil) || !(nowMs <= (validUntil as num))) {
    return "the shard's fee config copy has lapsed";
  }
  final fc = _obj(copy['feeConfig']);
  if (copy['tenantId'] != tenantId ||
      !_isSafeInt(copy['seq']) ||
      fc == null ||
      !_isInt(fc['version'])) {
    return "the shard's fee config copy is malformed";
  }
  if (copy['suspended'] != false || copy['parentId'] is String) return null;
  final prices = _obj(copy['creditPrices']) ?? const <String, dynamic>{};
  final cp = prices['invoice.service'];
  if (!_isInt(cp) || (cp as num) < 1 || cp > 1000000) {
    return 'the tenancy has no invoice.service credit price';
  }
  return null;
}
