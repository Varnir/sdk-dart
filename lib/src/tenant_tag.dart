// Tenant-tagged transfers: the pure functions and the builder.
//
// A port of the TypeScript reference's tenant-tag.ts (the tenant-tag
// and node-reads port spec, sections 3 and 4). Each function
// mirrors the `tenant-fee` block the fee-taking contracts carry; the ledger
// recomputes every one of them, so these exist to build the exact transaction
// it expects and to refuse early, with a clear reason, when it would not.
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'errors.dart';

final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');
final RegExp _digits = RegExp(r'^[0-9]{1,40}$');
final BigInt _tenThousand = BigInt.from(10000);

String _sha256Hex(String v) => sha256.convert(utf8.encode(v)).toString();

/// JavaScript's `Number.isInteger` for a decoded JSON value.
bool _isInteger(Object? v) =>
    v is int || (v is double && v.isFinite && v == v.truncateToDouble());

/// JavaScript's `Number.isSafeInteger` for a decoded JSON value.
bool _isSafeInteger(Object? v) =>
    _isInteger(v) && (v as num).abs() <= 9007199254740991;

/// A JSON value as a whole number, as JavaScript's `BigInt(value)` takes it:
/// an integer or a string of digits. Anything else throws, which the callers
/// turn into VALIDATION.
BigInt _toBigInt(Object? v) {
  if (v is int) return BigInt.from(v);
  if (v is double && _isInteger(v)) return BigInt.from(v);
  if (v is String && RegExp(r'^-?[0-9]+$').hasMatch(v.trim())) {
    return BigInt.parse(v.trim());
  }
  throw FormatException('not a whole number: $v');
}

/// JavaScript truthiness of a decoded JSON value.
bool _truthy(Object? v) =>
    !(v == null || v == false || v == 0 || v == '' || (v is double && v.isNaN));

Map<String, dynamic>? _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : null;

/// The rate for [op]: null when there is none (absent or falsy), the map when
/// it is an object. A truthy rate that is not an object is malformed and
/// throws, as the TypeScript reference does when it reads `.bps` of it: the
/// caller refuses the transfer rather than quoting a fee of 0.
Map<String, dynamic>? _rateFor(Map<String, dynamic>? rates, String op) {
  final raw = rates?[op];
  if (!_truthy(raw)) return null;
  final m = _map(raw);
  if (m == null) throw FormatException('the rate for $op is malformed');
  return m;
}

/// Which shard a sender uses: the first 8 hex chars of sha256(sender stream
/// id), mod the shard count. Mirrors the contract's tenantShardIndex.
int shardIndex(String senderStreamId, int shards) {
  if (shards < 1) throw ArgumentError('shards must be a positive whole number');
  return int.parse(_sha256Hex(senderStreamId).substring(0, 8), radix: 16) %
      shards;
}

/// The id of a tenant's shard stream: sha256(tenantId + "tenant.shard." +
/// index). Mirrors tenantShardStreamId.
String shardStreamId(String tenantId, int index) =>
    _sha256Hex('${tenantId}tenant.shard.$index');

/// Reserved (priority) shards start here, past every hashed range.
const int reservedBase = 256;

/// The most reserved shards a tenant may have.
const int priorityShardsMax = 8;

/// Which shard a sender uses under [feeConfig]: its reserved shard when
/// `feeConfig.priority` names it, otherwise [shardIndex]. Refuses a malformed
/// priority map, as the contract does.
int shardIndexFor(String senderStreamId, Map<String, dynamic>? feeConfig) {
  final p = feeConfig?['priority'];
  if (p is Map && p.containsKey(senderStreamId)) {
    final i = p[senderStreamId];
    if (!_isInteger(i) ||
        (i as num) < reservedBase ||
        i >= reservedBase + priorityShardsMax) {
      throw StateError("the tenant's priority shard map is malformed");
    }
    return i.toInt();
  }
  final shards = feeConfig?['shards'];
  if (!_isInteger(shards)) {
    throw ArgumentError('shards must be a positive whole number');
  }
  return shardIndex(senderStreamId, (shards as num).toInt());
}

/// Every shard index a tenant ever created, hashed then reserved.
List<int> allShardIndexes(Map<String, dynamic>? master) {
  final created = master?['shardsCreated'];
  final reserved = master?['reservedCreated'];
  final n = _isInteger(created) && (created as num) > 0 ? created.toInt() : 0;
  final r = _isInteger(reserved) && (reserved as num) > 0
      ? reserved.toInt()
      : 0;
  return [
    for (var i = 0; i < n; i++) i,
    for (var k = 0; k < r; k++) reservedBase + k,
  ];
}

/// The shard-copy epoch Varnir.Tenants writes and trusts.
const int copyEpoch = 1;

/// How long before a copy's lease ends a builder goes back to the master read.
const int copyLeaseMarginMs = 15 * 60000;

/// Whether the master records that EVERY shard holds its current copy of the
/// fee config, so a transfer can leave out `$r.tenant`.
bool shardsSynced(Map<String, dynamic>? master, {int? now}) {
  if (master == null) return false;
  final at = now ?? DateTime.now().millisecondsSinceEpoch;
  final seq = master['copySeq'];
  final synced = master['copySynced'];
  if (!_isSafeInteger(seq) || (seq as num) < 1 || synced is! List) {
    return false;
  }
  if (master['copyEpoch'] != copyEpoch) return false;
  final until = master['copyValidUntil'];
  if (!_isSafeInteger(until) || (until as num) <= at + copyLeaseMarginMs) {
    return false;
  }
  final all = allShardIndexes(master);
  return all.isNotEmpty && all.every(synced.contains);
}

/// The fee for [amount] under [op]: bps of the amount rounded down, plus the
/// flat part. `0` when [feeConfig] has no rate for [op].
String quoteFee(Map<String, dynamic>? feeConfig, String op, String amount) {
  if (!_digits.hasMatch(amount)) {
    throw ArgumentError('amount must be a whole-number string');
  }
  final rate = _rateFor(_map(feeConfig?['rates']), op);
  if (rate == null) return '0';
  return (_toBigInt(amount) * _toBigInt(rate['bps']) ~/ _tenThousand +
          _toBigInt(rate['flat']))
      .toString();
}

// ---- tenant deposit fee (the tenant deposit-fee decision) ----

/// The hard maximum of a deposit fee's percentage part, 3%
/// (DEPOSIT_FEE_BPS_MAX in Varnir.Tenants).
const int depositFeeBpsMax = 300;

/// Varnir's ceiling on a tenant it has set none for: 1%, no asset caps.
const Map<String, dynamic> depositFeeCeilingDefault = {
  'bps': 100,
  'assets': <String, dynamic>{},
};

final RegExp _rowDigits = RegExp(r'^[0-9]{1,30}$');
final RegExp _hexToken = RegExp(r'^(0x)?[0-9A-Fa-f]+$');

BigInt _lower(BigInt a, BigInt b) => a < b ? a : b;

/// The key a rule row is looked up under (Varnir.Deposit tdAssetKey):
/// `"<network>:<token>"`, a hex token in lower case, no token `"#native"`.
String _depositFeeKey(String assetKey) {
  final i = assetKey.indexOf(':');
  if (i < 0) return assetKey;
  var token = assetKey.substring(i + 1);
  if (token.isEmpty) token = '#native';
  if (_hexToken.hasMatch(token)) token = token.toLowerCase();
  return '${assetKey.substring(0, i)}:$token';
}

/// A rule's row for [key] as `(min, activation)`, or null for none or a
/// malformed one (Varnir.Deposit tdRow).
(BigInt, BigInt)? _depositFeeRow(Object? assets, String key) {
  final row = _map(_map(assets)?[key]);
  final min = row?['min'];
  final activation = row?['activation'];
  if (min is! String ||
      !_rowDigits.hasMatch(min) ||
      activation is! String ||
      !_rowDigits.hasMatch(activation)) {
    return null;
  }
  return (BigInt.parse(min), BigInt.parse(activation));
}

/// The fee on [a] under [bps] and a row (Varnir.Deposit tdFee).
BigInt _depositFeeOn(int bps, (BigInt, BigInt) row, BigInt a, bool first) {
  if (a <= BigInt.zero) return BigInt.zero;
  var fee = a * BigInt.from(bps) ~/ _tenThousand;
  if (fee < row.$1) fee = row.$1;
  if (first) fee += row.$2;
  return _lower(fee, a * BigInt.from(5000) ~/ _tenThousand);
}

/// `Number.isInteger(v) && v >= 0`.
bool _wholeBps(Object? v) => _isInteger(v) && (v as num) >= 0;

/// The lowest of [depositFeeBpsMax] and the given whole-number bps values.
int _bpsAtMost(List<Object?> values) => values
    .fold<num>(depositFeeBpsMax, (b, v) => (v as num) < b ? v : b)
    .toInt();

/// The tenant deposit fee on one credited amount under one rule (a fee
/// config's `depositFee` or a wallet's `depositFeeRule`), in the asset's
/// smallest unit: max(floor(amount x min(bps, 300) / 10000), min), plus the
/// activation when [first], never more than half the amount. A hex token in
/// [assetKey] (`"<network>:<token>"`) is looked up in lower case. No rule, a
/// bps that is not a whole number >= 0, no row (or a malformed row) for the
/// asset, or a zero amount: '0'. Mirrors Varnir.Deposit tdFee; for what a
/// deposit to a wallet is actually charged, use [depositFeeCharged].
String quoteDepositFee(
  Object? rule,
  String assetKey,
  String amount,
  bool first,
) {
  if (!_digits.hasMatch(amount)) {
    throw ArgumentError('amount must be a whole-number string');
  }
  final r = _map(rule);
  if (r == null || !_wholeBps(r['bps'])) return '0';
  final row = _depositFeeRow(r['assets'], _depositFeeKey(assetKey));
  if (row == null) return '0';
  return _depositFeeOn(
    _bpsAtMost([r['bps']]),
    row,
    BigInt.parse(amount),
    first,
  ).toString();
}

/// What the ledger charges on one deposit of [amount] in [assetKey] to a
/// tenant deposit wallet, from the wallet's stream state (`tenant`,
/// `depositFeeRule`, `depositFeeActivated`), the tenant's current rule
/// (`feeConfig.depositFee`) and Varnir's ceiling (the master's
/// `depositFeeCeiling`; not a map is the 1% default, no asset caps). Mirrors
/// Varnir.Deposit tdRuleOf, tdAssetKey, tdRow, tdFee and tdTake: the snapshot
/// counts only on a wallet whose `tenant` is the snapshot's `tenantId`; the
/// activation only when the snapshot row has one and the wallet has no
/// `depositFeeActivated`; the fee is the lower of the snapshot's and the
/// current rule's clamped to the ceiling (a malformed current row is no row).
/// A second deposit to a new wallet in the same ledger transaction pays no
/// activation: pass the wallet with `depositFeeActivated` set for it.
String depositFeeCharged(
  Object? walletState,
  Object? current,
  Object? ceiling,
  String assetKey,
  String amount,
) {
  if (!_digits.hasMatch(amount)) {
    throw ArgumentError('amount must be a whole-number string');
  }
  final a = BigInt.parse(amount);
  final w = _map(walletState);
  final tenant = w?['tenant'];
  if (w == null || tenant is! String || !_hex64.hasMatch(tenant)) return '0';
  final r = _map(w['depositFeeRule']);
  if (r == null || r['tenantId'] != tenant || _map(r['assets']) == null) {
    return '0';
  }
  final snapBps = r['bps'];
  if (!_wholeBps(snapBps) || (snapBps as num) > depositFeeBpsMax) return '0';
  final key = _depositFeeKey(assetKey);
  final snapRow = _depositFeeRow(r['assets'], key);
  if (snapRow == null || a <= BigInt.zero) return '0';
  final first = snapRow.$2 > BigInt.zero && !_truthy(w['depositFeeActivated']);
  final c = _map(ceiling) ?? depositFeeCeilingDefault;
  final cur = _map(current);
  var curFee = BigInt.zero;
  if (cur != null && _wholeBps(cur['bps']) && _wholeBps(c['bps'])) {
    final curRow = _depositFeeRow(cur['assets'], key);
    if (curRow != null) {
      final capRow =
          _depositFeeRow(c['assets'], key) ?? (BigInt.zero, BigInt.zero);
      curFee = _depositFeeOn(
        _bpsAtMost([cur['bps'], c['bps']]),
        (_lower(curRow.$1, capRow.$1), _lower(curRow.$2, capRow.$2)),
        a,
        first,
      );
    }
  }
  return _lower(
    _depositFeeOn(_bpsAtMost([snapBps]), snapRow, a, first),
    curFee,
  ).toString();
}

/// The `depositFeeRule` snapshot a tenant deposit wallet carries, read from
/// its stream state as `{tenantId, version, bps, assets}`, or null when it is
/// absent, not for the wallet's tenant (the wallet's `tenant` not a tenant id
/// or not the rule's `tenantId`: the ledger charges nothing then) or
/// malformed: version not a whole number >= 0, bps not a whole number 0..300,
/// assets not an object, or a row's min or activation not a whole-number
/// string.
Map<String, dynamic>? parseDepositFeeRule(Map<String, dynamic>? walletState) {
  final r = _map(walletState?['depositFeeRule']);
  if (r == null) return null;
  final tenant = walletState?['tenant'];
  if (tenant is! String || !_hex64.hasMatch(tenant)) return null;
  final tenantId = r['tenantId'];
  final version = r['version'];
  final bps = r['bps'];
  if (tenantId != tenant || !_isSafeInteger(version) || (version as num) < 0) {
    return null;
  }
  if (!_isInteger(bps) || (bps as num) < 0 || bps > depositFeeBpsMax) {
    return null;
  }
  final raw = _map(r['assets']);
  if (raw == null) return null;
  final assets = <String, dynamic>{};
  for (final entry in raw.entries) {
    final row = _map(entry.value);
    final min = row?['min'];
    final activation = row?['activation'];
    if (min is! String ||
        !_rowDigits.hasMatch(min) ||
        activation is! String ||
        !_rowDigits.hasMatch(activation)) {
      return null;
    }
    assets[entry.key] = {'min': min, 'activation': activation};
  }
  return {
    'tenantId': tenantId,
    'version': version.toInt(),
    'bps': bps.toInt(),
    'assets': assets,
  };
}

/// A parent's rates for [op] adjusted for one partner: bps and flat each
/// scaled by (10000 + adjust) / 10000, rounded down, the factor never below 0
/// and bps never above 10000.
Map<String, dynamic> adjustedBase(
  Map<String, dynamic>? rates,
  String op,
  Object? adjust,
) {
  if (!_isInteger(adjust) || (adjust as num) < -10000 || adjust > 10000) {
    throw ArgumentError("the partner's baseAdjustBps is malformed");
  }
  final rate = _rateFor(rates, op);
  if (rate == null) return {'rates': <String, dynamic>{}};
  final f = 10000 + adjust.toInt();
  final factor = BigInt.from(f < 0 ? 0 : f);
  final bps = _toBigInt(rate['bps']) * factor ~/ _tenThousand;
  return {
    'rates': {
      op: {
        'bps': (bps > _tenThousand ? _tenThousand : bps).toInt(),
        'flat': (_toBigInt(rate['flat']) * factor ~/ _tenThousand).toString(),
      },
    },
  };
}

/// What a sender under a sub-tenant pays for [amount]: `base` from the
/// parent's current rates adjusted by the sub's terms, `overlay` from the
/// sub's own rates, each rounded down on its own.
({String base, String overlay, String fee}) quoteSplit(
  Map<String, dynamic>? sub,
  Map<String, dynamic>? parent,
  String op,
  String amount,
) {
  final subCfg = _map(sub?['feeConfig']);
  final terms = _map(subCfg?['terms']) ?? const <String, dynamic>{};
  final base = quoteFee(
    adjustedBase(
      _map(_map(parent?['feeConfig'])?['rates']),
      op,
      terms['baseAdjustBps'] ?? 0,
    ),
    op,
    amount,
  );
  final overlay = quoteFee(subCfg, op, amount);
  return (
    base: base,
    overlay: overlay,
    fee: (BigInt.parse(base) + BigInt.parse(overlay)).toString(),
  );
}

/// How a tenant (or sub-tenant) proves a sender belongs to it: absent is
/// "live", as on the ledger.
String signingMode(Map<String, dynamic>? master) {
  final s = master?['signing'];
  if (s == null) return 'live';
  if (s is! Map || (s['mode'] != 'live' && s['mode'] != 'membership')) {
    throw StateError("the tenant's signing mode is malformed");
  }
  return s['mode'] as String;
}

/// The membership record's hash `join` writes for [senderId] under [master]:
/// sha256(tenantId|subId|senderId|"varnir.tenant.member"), where a sub names
/// its parent and itself and a tenant with no parent names itself and "".
String tenantMemberHash(Map<String, dynamic>? master, String senderId) {
  final parentId = master?['parentId'];
  final isSub = parentId is String;
  final own = master?['tenantId'];
  final tenantId = isSub ? parentId : own;
  final subId = isSub ? own : '';
  return _sha256Hex('$tenantId|$subId|$senderId|varnir.tenant.member');
}

/// Why [senderState] holds no usable membership of [master] at [at] (ms), or
/// null. The same three checks as the contract, in its order.
VarnirError? membershipProblem(
  Map<String, dynamic>? master,
  String senderId,
  Map<String, dynamic>? senderState,
  int at,
) {
  final tm = _map(senderState?['tm']);
  final tenantId = master?['tenantId'];
  if (tm == null || tm['h'] != tenantMemberHash(master, senderId)) {
    return VarnirError(
      VarnirErrorCode.tenantNotMember,
      'This identity is not a member of tenant $tenantId: join it first '
      "(through the tenant's own app or gateway).",
    );
  }
  // No membership lease (2026-11-30): tm.expires is not read.
  final revoked = master?['revokedBefore'];
  final before = _isSafeInteger(revoked) ? (revoked as num) : 0;
  final issued = tm['issued'];
  if (!_isSafeInteger(issued) || !((issued as num) > before)) {
    return VarnirError(
      VarnirErrorCode.tenantNotMember,
      "This identity's membership of tenant $tenantId was revoked: join "
      'again.',
    );
  }
  return null;
}

/// The fee a tagged transfer carries as `maxFee`, and what it costs in all.
class TenantQuote {
  const TenantQuote({
    required this.fee,
    required this.total,
    this.base,
    this.overlay,
  });

  /// The most the sender signs for, in the transfer's own asset.
  final String fee;

  /// amount + fee.
  final String total;

  /// Sub-tenant only: the parent's share.
  final String? base;

  /// Sub-tenant only: the sub-tenant's own share.
  final String? overlay;

  /// The reference's quote object, key order and all.
  Map<String, String> toJson() => {
    'fee': fee,
    'total': total,
    'base': ?base,
    'overlay': ?overlay,
  };
}

/// What [buildMembershipTransfer] and [buildMemberWithdrawal] return.
class MembershipTransfer {
  const MembershipTransfer({
    required this.tx,
    required this.shardId,
    required this.quote,
    required this.entryLabel,
  });

  /// The unsigned `$tx`, in the key order the signature covers.
  final Map<String, dynamic> tx;
  final String shardId;
  final TenantQuote quote;

  /// The entry-node label: the tenant family root (the parent's id for a
  /// sub-tenant).
  final String entryLabel;
}

VarnirError _refuse(String message) => validationError(message);

/// The unsigned tagged transfer a member signs in `membership` signing,
/// shaped exactly as the tenant gateway's /v1/prepare builds it.
///
/// Throws [VarnirError]: TENANT_NEEDS_GATEWAY for a `live` tenant,
/// TENANT_NOT_MEMBER (no record, another hash, or revoked; no lease) when the sender's `tm`
/// record would be refused, NOT_FOUND / CONTRACT_REJECTED for a master that
/// is not one or is suspended, and VALIDATION for anything else. The check
/// order is the reference's, so the same input fails with the same code.
MembershipTransfer buildMembershipTransfer({
  required String cryptoTransferId,
  required String namespace,
  required String from,
  required String to,
  required String network,
  required String token,
  required String amount,
  required String tenantId,
  required Map<String, dynamic>? master,
  Map<String, dynamic>? parent,
  required Map<String, dynamic>? senderState,
  required int expire,
  int? now,
  Map<String, Object?>? ownerExtra,
  Map<String, Object?>? toExtra,
}) {
  final at = now ?? DateTime.now().millisecondsSinceEpoch;
  if (!_hex64.hasMatch(tenantId)) {
    throw _refuse(
      'tenant.id must be the 64-character hex id of a tenant master',
    );
  }
  if (!_hex64.hasMatch(from) || !_hex64.hasMatch(to)) {
    throw _refuse('from and to must be 64-character hex identity ids');
  }
  if (!_digits.hasMatch(amount) || _toBigInt(amount) < BigInt.one) {
    throw _refuse('amount must be a positive whole-number string');
  }
  if (master == null ||
      master['kind'] != 'varnir.tenant' ||
      master['tenantId'] != tenantId) {
    throw VarnirError(
      VarnirErrorCode.notFound,
      '$tenantId is not a tenant stream',
    );
  }
  if (_truthy(master['suspended'])) {
    throw VarnirError(
      VarnirErrorCode.contractRejected,
      'This tenant is suspended: its tagged transfers are refused.',
    );
  }
  final cfg = _map(master['feeConfig']);
  if (cfg == null ||
      !_isInteger(cfg['version']) ||
      !_isInteger(cfg['shards'])) {
    throw _refuse('The tenant has no usable fee config.');
  }
  final String mode;
  try {
    mode = signingMode(master);
  } on StateError catch (e) {
    throw _refuse(e.message);
  }
  if (mode != 'membership') {
    throw VarnirError(
      VarnirErrorCode.tenantNeedsGateway,
      'This tenant signs every transfer (signing live): its tenant key must '
      'sign the shard, so send through the tenant gateway (/v1/prepare and '
      '/v1/submit).',
    );
  }

  final parentId = master['parentId'];
  final isSub = parentId is String;
  if (parentId != null && !isSub) {
    throw _refuse("the tenant's parentId is malformed");
  }
  Map<String, dynamic>? parentCfg;
  if (isSub) {
    final rawParentCfg = parent?['feeConfig'];
    parentCfg = _map(rawParentCfg);
    if (parent == null ||
        parent['kind'] != 'varnir.tenant' ||
        parent['tenantId'] != parentId ||
        !_truthy(rawParentCfg)) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        "The sub-tenant's parent master could not be read.",
      );
    }
    if (parent['parentId'] != null) {
      throw _refuse("A sub-tenant's parent cannot itself be a sub-tenant.");
    }
    if (parent['suspended'] != false) {
      throw VarnirError(
        VarnirErrorCode.contractRejected,
        "This sub-tenant's parent is suspended: its tagged transfers are "
        'refused.',
      );
    }
    if (parentCfg == null || !_isInteger(parentCfg['version'])) {
      throw _refuse('The parent has no usable fee config.');
    }
  }

  // The ledger checks the lease at its own clock, at most at $expire: refuse
  // a lease that ends before then.
  final member = membershipProblem(
    master,
    from,
    senderState,
    at > expire ? at : expire,
  );
  if (member != null) throw member;

  ({String base, String overlay, String fee})? split;
  final String fee;
  final int index;
  try {
    split = isSub ? quoteSplit(master, parent, 'transfer', amount) : null;
    fee = split != null ? split.fee : quoteFee(cfg, 'transfer', amount);
    index = shardIndexFor(from, cfg);
  } on VarnirError {
    rethrow;
  } catch (e) {
    throw _refuse(
      e is StateError
          ? e.message
          : e is ArgumentError
          ? '${e.message}'
          : '$e',
    );
  }
  final shardId = shardStreamId(tenantId, index);
  final tag = <String, Object?>{
    'id': tenantId,
    'version': cfg['version'],
    if (isSub) 'parentVersion': parentCfg!['version'],
    'maxFee': fee,
  };
  // Built in the gateway's key order, including where `$r` lands when it is
  // dropped and re-added for a synced sub-tenant (after `$expire`), so the
  // JSON the sender signs is the same bytes.
  final tx = <String, dynamic>{
    r'$contract': cryptoTransferId.contains('@')
        ? cryptoTransferId
        : '$cryptoTransferId@1',
    r'$namespace': namespace,
    r'$entry': 'transfer',
    r'$i': {
      'owner': <String, Object?>{
        r'$stream': from,
        'network': network,
        'token': token,
        'amount': amount,
        'tenant': tag,
        ...?ownerExtra,
      },
    },
    r'$o': {
      'to': <String, Object?>{r'$stream': to, ...?toExtra},
      'tenant': {r'$stream': shardId},
    },
    r'$r': {'tenant': tenantId},
    r'$expire': expire,
  };
  if (shardsSynced(master, now: at)) tx.remove(r'$r');
  if (isSub) {
    tx[r'$r'] = <String, Object?>{
      ...?(tx[r'$r'] as Map<String, Object?>?),
      'parent': parentId,
    };
  }
  final total = (_toBigInt(amount) + BigInt.parse(fee)).toString();
  return MembershipTransfer(
    tx: tx,
    shardId: shardId,
    quote: TenantQuote(
      fee: fee,
      total: total,
      base: split?.base,
      overlay: split?.overlay,
    ),
    entryLabel: isSub ? parentId : tenantId,
  );
}

// ---- tag-free tenancy fees, client side (plan
// the tenancy-leave and tag-free-fees design B7;
// review M3/M4/R2 in the backlog). Mirrors chain-client tenant-tag.ts. ----

/// The tenancy the sender's own membership record names (`tm.m`, 64
/// lowercase hex), or null.
String? membershipTenancyId(Map<String, dynamic>? senderState) {
  final tm = _map(senderState?['tm']);
  final m = tm?['m'];
  return m is String && _hex64.hasMatch(m) ? m : null;
}

/// The tenancy whose shard a send with no caller-named tenancy must name, or
/// null to send untagged as before. Mirrors Varnir.CryptoTransfer's
/// `tenantOfIdentity`: the record names `tm.m`; [master] is the tenant master
/// there; `tm.h` hashes to it; `tm.issued` is after its `revokedBefore`;
/// `suspended` is exactly false; a sub's [parent] is a tenant master at its
/// `parentId` that is not suspended; and it signs in `membership` mode. Never
/// names a tenancy the sender is not a member of.
String? identityTenancy(
  String senderId,
  Map<String, dynamic>? senderState,
  Map<String, dynamic>? master,
  Map<String, dynamic>? parent,
) {
  final m = membershipTenancyId(senderState);
  if (m == null) return null;
  final tm = _map(senderState!['tm'])!;
  if (master == null ||
      master['kind'] != 'varnir.tenant' ||
      master['tenantId'] != m)
    return null;
  if (tm['h'] != tenantMemberHash(master, senderId)) return null;
  final revoked = master['revokedBefore'];
  final before = _isSafeInteger(revoked) ? (revoked as num) : 0;
  final issued = tm['issued'];
  if (!_isSafeInteger(issued) || !((issued as num) > before)) return null;
  if (master['suspended'] != false) return null;
  final parentId = master['parentId'];
  if (parentId is String) {
    if (parent == null ||
        parent['kind'] != 'varnir.tenant' ||
        parent['tenantId'] != parentId)
      return null;
    if (parent['suspended'] != false) return null;
  }
  try {
    if (signingMode(master) != 'membership') return null;
  } catch (_) {
    return null;
  }
  return m;
}

/// The ledger's refusals of a tagged transfer that mean tag-free fees
/// (`tenantFeeFromIdentity`) are off: a tag the client added on its own is
/// then sent once more untagged.
final List<RegExp> switchOffTagRefusals = [
  RegExp(r'a shard named without a tenant id needs tag-free fees'),
  RegExp(r'a tenant-tagged transfer cannot be held for co-signing yet'),
  RegExp(r'a key with a spending policy cannot send a tenant-tagged transfer'),
  RegExp(r'this tenant is out of credits'),
];

/// Whether a ledger refusal is one of [switchOffTagRefusals].
bool isSwitchOffTagRefusal(String message) =>
    switchOffTagRefusals.any((r) => r.hasMatch(message));

/// The untagged retry's refusal once tag-free fees are on: the first refusal
/// is then the one thrown.
final RegExp nameItsShardRefusal = RegExp(
  r'belongs to a tenancy: name its shard',
);

/// R2: the shard a confirm of a co-sign proposal must name as `$o.tenant`
/// (its tenancy fee is held in escrow, `tenantFee.state == "held"`), or null.
String? proposalEscrowShard(Map<String, dynamic>? proposalDoc) {
  final e = _map(proposalDoc?['tenantFee']);
  if (e == null || e['state'] != 'held') return null;
  final shard = e['shard'];
  return shard is String && _hex64.hasMatch(shard) ? shard : null;
}

/// The shape a member's self-tagged transfer is sent in (chain-client
/// `feeBoundShape`), from the gateway-shape [tx] [buildMembershipTransfer]
/// returns, the fee quoted at build time and the caller's OPTIONAL cap
/// [maxFee] (smallest unit; optional by Adam's decision of 2026-11-30, HIGHLY
/// RECOMMENDED: pass the fee the user was shown). The ledger: no cap, the send
/// processes (refused if the fee is above 3% of the amount, and refused right after a
/// fee rise until a cap is signed); fee <= cap, it processes; fee > cap, it
/// fails.
///
/// - A cap: the tagged form, `maxFee` = the cap (`id` and `$r.tenant` kept).
///   Below the quote, or not a whole-number string: VALIDATION, nothing signed.
/// - No cap: the tag-free form: no `id`, no `maxFee`, no `$r.tenant`
///   (`parentVersion` and `$r.parent` kept for a sub). Returns a copy.
Map<String, dynamic> feeBoundShape(
  Map<String, dynamic> tx,
  String quoteFee,
  String? maxFee,
) {
  final out = jsonDecode(jsonEncode(tx)) as Map<String, dynamic>;
  final tag =
      (out[r'$i'] as Map<String, dynamic>)['owner']['tenant']
          as Map<String, dynamic>;
  if (maxFee != null) {
    if (!_digits.hasMatch(maxFee)) {
      throw _refuse(
        "maxTenantFee must be a whole-number string in the asset's smallest unit",
      );
    }
    if (BigInt.parse(quoteFee) > BigInt.parse(maxFee)) {
      throw _refuse(
        "This identity's tenancy now charges a fee of $quoteFee on this transfer, above the $maxFee agreed. "
        'Nothing was signed; review the fee and send again.',
      );
    }
    tag['maxFee'] = maxFee;
    return out;
  }
  tag.remove('id');
  tag.remove('maxFee');
  final r = out[r'$r'];
  if (r is Map<String, dynamic>) {
    r.remove('tenant');
    if (r.isEmpty) out.remove(r'$r');
  }
  return out;
}

// ---- W2, the member-paid L1 withdrawal (plan
// the tenancy-leave and tag-free-fees design B6;
// the W2 port spec). Mirrors chain-client
// tenant-tag.ts quoteMemberFee and buildMemberWithdrawal. ----

/// The tenancy fee one operation carries, in the asset's smallest unit.
class TenantFee {
  const TenantFee({required this.fee, this.base, this.overlay});

  /// What the sender pays the tenancy.
  final String fee;

  /// Sub-tenancy only: the parent's share (its rate adjusted by the sub's
  /// terms).
  final String? base;

  /// Sub-tenancy only: the sub-tenancy's own share.
  final String? overlay;

  /// The reference's object, key order and all: `{base, overlay, fee}` for a
  /// sub-tenancy, `{fee}` otherwise.
  Map<String, String> toJson() => {
    'base': ?base,
    'overlay': ?overlay,
    'fee': fee,
  };
}

/// The fee [op] (`"transfer"` or `"withdrawal"`) carries for [amount] under
/// [master] (and [parent] for a sub-tenancy): [quoteSplit] for a sub,
/// [quoteFee] otherwise. Throws what those throw for a fee config the quote
/// cannot use.
TenantFee quoteMemberFee(
  Map<String, dynamic>? master,
  Map<String, dynamic>? parent,
  String op,
  String amount,
) {
  if (master?['parentId'] is String) {
    final s = quoteSplit(master, parent, op, amount);
    return TenantFee(fee: s.fee, base: s.base, overlay: s.overlay);
  }
  return TenantFee(fee: quoteFee(_map(master?['feeConfig']), op, amount));
}

/// W2, the member-paid L1 withdrawal: from the plain withdrawal [tx]
/// (`$entry` "sign", as `sendTx` builds it; not changed), a copy that names
/// the member's shard UNSIGNED in `$o.tenant` with the fee bound
/// `$i.owner.tenant = {version, [parentVersion,] [maxFee]}`: never an `id`
/// (that would be the tenant-paid kind) and never `$r.tenant`. A sub-tenancy
/// adds `parentVersion` and `$r.parent`. `$expire` stays last (key order is
/// the signed bytes). The quote is priced from `rates.withdrawal`.
///
/// [maxFee] (optional): the caller's cap, signed as `maxFee`; malformed or
/// below the fee quoted now is refused (VALIDATION, nothing signed).
///
/// Throws [VarnirError]: VALIDATION (a bad id or amount, an unusable fee
/// config, a bad or exceeded cap), NOT_FOUND (not a tenant master, or a
/// sub's parent unreadable), TENANT_NEEDS_GATEWAY (`live` signing),
/// TENANT_NOT_MEMBER. The check order is the reference's.
MembershipTransfer buildMemberWithdrawal({
  required Map<String, dynamic> tx,
  required String from,
  required String amount,
  required String tenantId,
  required Map<String, dynamic>? master,
  Map<String, dynamic>? parent,
  required Map<String, dynamic>? senderState,
  String? maxFee,
  int? now,
}) {
  final at = now ?? DateTime.now().millisecondsSinceEpoch;
  if (!_hex64.hasMatch(tenantId)) {
    throw _refuse(
      'the tenancy id must be the 64-character hex id of a tenant master',
    );
  }
  if (!_digits.hasMatch(amount) || BigInt.parse(amount) < BigInt.one) {
    throw _refuse('amount must be a positive whole-number string');
  }
  if (master == null ||
      master['kind'] != 'varnir.tenant' ||
      master['tenantId'] != tenantId) {
    throw VarnirError(
      VarnirErrorCode.notFound,
      '$tenantId is not a tenant stream',
    );
  }
  final cfg = _map(master['feeConfig']);
  if (cfg == null ||
      !_isInteger(cfg['version']) ||
      !_isInteger(cfg['shards'])) {
    throw _refuse('The tenant has no usable fee config.');
  }
  final String mode;
  try {
    mode = signingMode(master);
  } on StateError catch (e) {
    throw _refuse(e.message);
  }
  if (mode != 'membership') {
    throw VarnirError(
      VarnirErrorCode.tenantNeedsGateway,
      'This tenant signs every operation (signing live): withdraw through the '
      'tenant gateway.',
    );
  }
  final parentId = master['parentId'];
  final isSub = parentId is String;
  final parentCfg = _map(parent?['feeConfig']);
  if (isSub &&
      (parent == null ||
          parent['kind'] != 'varnir.tenant' ||
          parent['tenantId'] != parentId ||
          !_truthy(parent['feeConfig']) ||
          !_isInteger(parentCfg?['version']))) {
    throw VarnirError(
      VarnirErrorCode.notFound,
      "The sub-tenant's parent master could not be read.",
    );
  }
  final member = membershipProblem(master, from, senderState, at);
  if (member != null) throw member;

  final TenantFee quote;
  final int index;
  try {
    quote = quoteMemberFee(master, parent, 'withdrawal', amount);
    index = shardIndexFor(from, cfg);
  } catch (e) {
    // Every failure here is VALIDATION with the plain message, as the
    // reference's refuse(e.message).
    throw _refuse(
      e is VarnirError
          ? e.message
          : e is StateError
          ? e.message
          : e is ArgumentError
          ? '${e.message}'
          : e is FormatException
          ? e.message
          : '$e',
    );
  }
  if (maxFee != null) {
    if (!_digits.hasMatch(maxFee)) {
      throw _refuse(
        "maxTenantFee must be a whole-number string in the asset's smallest unit",
      );
    }
    if (BigInt.parse(quote.fee) > BigInt.parse(maxFee)) {
      throw _refuse(
        "This identity's tenancy now charges a fee of ${quote.fee} on this "
        'withdrawal, above the $maxFee agreed. Nothing was signed; review the '
        'fee and send again.',
      );
    }
  }
  final shardId = shardStreamId(tenantId, index);
  final out = jsonDecode(jsonEncode(tx)) as Map<String, dynamic>;
  (out[r'$i'] as Map<String, dynamic>)['owner']['tenant'] = <String, Object?>{
    'version': cfg['version'],
    if (isSub) 'parentVersion': parentCfg!['version'],
    'maxFee': ?maxFee,
  };
  out[r'$o'] = <String, Object?>{
    ...?(out[r'$o'] as Map<String, dynamic>?),
    'tenant': {r'$stream': shardId},
  };
  final r = out[r'$r'];
  if (r is Map<String, dynamic>) r.remove('tenant');
  if (isSub) {
    out[r'$r'] = <String, Object?>{
      ...?(out[r'$r'] as Map<String, dynamic>?),
      'parent': parentId,
    };
  }
  // The reference stamps `$expire` at signing, after `$o` is added: keep it
  // last, as the signed bytes follow key order.
  if (out.containsKey(r'$expire')) out[r'$expire'] = out.remove(r'$expire');
  return MembershipTransfer(
    tx: out,
    shardId: shardId,
    quote: TenantQuote(
      fee: quote.fee,
      total: (BigInt.parse(amount) + BigInt.parse(quote.fee)).toString(),
      base: quote.base,
      overlay: quote.overlay,
    ),
    entryLabel: isSub ? parentId : tenantId,
  );
}
