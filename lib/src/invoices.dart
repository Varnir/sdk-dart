/// Invoices on the ledger: the pure helpers (Varnir.Invoices).
///
/// Ported from the TypeScript SDK's src/invoices.ts, by way of the Python
/// reference port; the shared vectors (test/vectors/invoices.json, generated
/// from that file) pin every answer here, so every language port is checked
/// against the same bytes.
///
/// The ledger (Varnir.Invoices) is the authority. These mirror it so a client
/// can build the unsigned create / cancel, name the invoice's id and see a
/// clash before anything is signed.
///
/// What the ledger holds for an invoice is exactly network, token, amount and
/// expires (plus the wallet it is paid to and its creator). The name,
/// description, reference and webhook URL are NOT on the ledger: they are the
/// scanner's display copy (POST /api/invoices with ledgerInvoiceId).
///
/// Amounts are decimal STRINGS of smallest units, and every comparison or
/// increment here is done in [BigInt]: Dart's `int` is 64-bit, and an invoice
/// amount may be 30 digits (the vectors carry 2^128).
///
/// KEY ORDER IS THE CONTRACT (see transactions.dart): the order below is the
/// TypeScript builder's, `$namespace` first, `$expire` last.
library;

import 'package:activeledger/activeledger.dart' as al;
import 'package:crypto/crypto.dart' show sha256;
import 'dart:convert';

import 'errors.dart' show VarnirErrorCode;
import 'invoice_tenancy.dart';
import 'markets_access.dart' show membershipMasterOf;
import 'networks.dart' show registryEntry;
import 'order_proposals.dart' show orderNeedsApproval;
import 'tenant_tag.dart'
    show MembershipTransfer, buildMembershipTransfer, tenantMemberHash;
import 'transactions.dart';

/// How long an invoice stays open when the caller names no expiry. The ledger
/// allows at most 30 days (INVOICE_EXPIRY_MAX_MS, on the CONSENSUS clock), so
/// the default leaves an hour for this machine's clock to be ahead.
const int invoiceDefaultTtlMs = 30 * 24 * 60 * 60 * 1000 - 60 * 60 * 1000;

/// The Varnir.Invoices id of the testnet. Single-node invoice reads are
/// allowed only for it, or by explicit opt-in
/// (`VarnirClientOptions.allowSingleNodeInvoiceReads`).
const String testnetInvoicesContract =
    '6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e';

final RegExp _invoiceHex = RegExp(r'^(0x)?[0-9A-Fa-f]+$');
final RegExp _amountTakenValue = RegExp(
  r'INVOICE_AMOUNT_TAKEN ([1-9][0-9]{0,29})\b',
);

/// The contracts' canonicalNetwork: lower case, the Tron spellings folded.
String _canonicalInvoiceNetwork(String network) {
  final n = network.toLowerCase();
  switch (n) {
    case 'trx-nile':
      return 'niles';
    case 'trx-shasta':
      return 'shasta';
  }
  return n;
}

/// A token as invoices key it: a hex address in lower case (the 0x kept),
/// anything else as given. Empty means `#native`. The WHOLE string is matched:
/// `0xAB\n` is not an address.
String invoiceToken(String? token) {
  final t = (token == null || token.isEmpty) ? '#native' : token;
  return _invoiceHex.hasMatch(t) ? t.toLowerCase() : t;
}

/// Varnir.Invoices' indexKey: `<canonical network>:<token>:<amount>`, a hex
/// token in lower case without its 0x. An empty token is `#native`.
String invoiceIndexKey(String network, String? token, String amount) {
  var t = invoiceToken(token);
  if (_invoiceHex.hasMatch(t) && t.startsWith('0x')) t = t.substring(2);
  return '${_canonicalInvoiceNetwork(network)}:$t:$amount';
}

/// The ledger id of the invoice a create makes: `sha256(umid + "invoice")`,
/// hex.
String invoiceIdOf(String umid) =>
    sha256.convert(utf8.encode('${umid}invoice')).toString();

/// A whole number from decoded JSON, or null. Node reads decode numbers as
/// `int` or `double`; a double that is not a whole number (or is beyond 2^63)
/// is no timestamp.
int? invoiceIntOf(Object? v) {
  if (v is int) return v;
  if (v is double) {
    if (!v.isFinite ||
        v != v.truncateToDouble() ||
        v.abs() >= 9.223372036854775807e18) {
      return null;
    }
    return v.toInt();
  }
  return null;
}

Map<String, dynamic>? _openIndex(Object? wallet) {
  if (wallet is! Map) return null;
  final idx = wallet['openInvoices'];
  return idx is Map ? idx.cast<String, dynamic>() : null;
}

/// One entry of a wallet's open-invoice index.
class OpenInvoice {
  const OpenInvoice({
    required this.key,
    required this.invoiceId,
    required this.expires,
    this.reserved,
  });

  final String key;
  final String invoiceId;

  /// Milliseconds since the epoch.
  final int expires;

  /// The `l2.hold` id of the held ledger payment (`payinvoice`) reserving this
  /// invoice, else null.
  final String? reserved;
}

/// Varnir.Invoices openIndexOf's keep rule for one index entry: unexpired, or
/// reserved by a held ledger payment.
bool _isOpenEntry(Object? e, int now) {
  if (e is! Map || e['invoiceId'] is! String) return false;
  final exp = invoiceIntOf(e['expires']);
  return exp != null && (exp > now || e.containsKey('reserved'));
}

/// The wallet's open invoices, sorted by key: unexpired entries, and entries a
/// held ledger payment reserves (`reserved: <l2.hold id>`) also past their
/// expiry. [wallet] is the wallet's decoded ledger state.
List<OpenInvoice> openInvoicesOf(Object? wallet, int now) {
  final idx = _openIndex(wallet);
  if (idx == null) return const [];
  final keys = idx.keys.toList()..sort();
  final out = <OpenInvoice>[];
  for (final key in keys) {
    final e = idx[key];
    if (!_isOpenEntry(e, now)) continue;
    final m = e as Map;
    final r = m['reserved'];
    out.add(
      OpenInvoice(
        key: key,
        invoiceId: m['invoiceId'] as String,
        expires: invoiceIntOf(m['expires'])!,
        reserved: r is String ? r : null,
      ),
    );
  }
  return out;
}

/// Whether [amount] is free on the wallet for this asset: null when it is
/// free, else the next free amount - the amount plus one smallest unit, then
/// plus two, ... : the one the ledger's clash refusal names. Expired entries
/// do not count, unless a held ledger payment reserves them: a reserved entry
/// stays taken past its expiry, as Varnir.Invoices openIndexOf keeps it.
String? nextFreeInvoiceAmount(
  Object? wallet,
  String network,
  String? token,
  String amount,
  int now,
) {
  final idx = _openIndex(wallet);
  bool taken(String a) =>
      _isOpenEntry(idx?[invoiceIndexKey(network, token, a)], now);

  if (!taken(amount)) return null;
  var n = BigInt.tryParse(amount);
  if (n == null) return null;
  final one = BigInt.one;
  while (true) {
    n = n! + one;
    if (!taken(n.toString())) return n.toString();
  }
}

/// The next free amount an `INVOICE_AMOUNT_TAKEN <n>` refusal names, or null.
///
/// For the shared vectors and for a caller's own diagnostics ONLY: the number
/// comes from one unauthenticated node, and `createInvoice` never follows it
/// (it recomputes the free amount from an agreed read of the wallet).
String? parseInvoiceAmountTaken(String message) =>
    _amountTakenValue.firstMatch(message)?.group(1);

String _contractRef(String id) => id.contains('@') ? id : '$id@1';

/// The tenancy part of a tenancy invoice's `create`: the creator's tenancy,
/// its fee config version, the creator's shard and the fee terms that apply
/// ([invoiceTermsFor]). The shard is a signed input (`$i.tenant`, signed by
/// the tenancy's key: its gateway) unless [memberSigned]: then it is named as
/// an unsigned output (`$o.tenant`), which the ledger takes only from a
/// tenancy whose current invoice fee rule has `memberSigned: true`.
typedef InvoiceCreateTenant = ({
  String id,
  int version,
  String shardId,
  Json fees,
  bool memberSigned,
});

/// A Varnir.Invoices `create`: `$namespace, $contract, $entry,
/// $i{owner{$stream, invoice{network, token, amount, expires}}},
/// $o{wallet{$stream}}, $expire`. A tenancy invoice ([tenant]) adds
/// `owner.tenant{id, version, maxFee: "0", invoiceFee}` and its shard as
/// `$i.tenant` or (member-signed) `$o.tenant`; createInvoice then appends
/// `$r.tenant` after `$expire`.
///
/// [contract] is the bare Varnir.Invoices id; the builder writes `id@1`.
/// [wallet] is the wallet stream id the invoice is paid to; [network] the
/// ledger code (`TRX-NILE`), [token] `#native` or the registry address,
/// [amount] raw units. [expires] is the invoice's own expiry (ms), [expire]
/// the transaction's.
Json invoiceCreateTx({
  required String contract,
  required String creator,
  required String wallet,
  required String network,
  required String token,
  required String amount,
  required int expires,
  required String namespace,
  required int expire,
  InvoiceCreateTenant? tenant,
}) {
  final owner = <String, dynamic>{
    r'$stream': creator,
    'invoice': {
      'network': network,
      'token': token,
      'amount': amount,
      'expires': expires,
    },
  };
  final i = <String, dynamic>{'owner': owner};
  final o = <String, dynamic>{
    'wallet': {r'$stream': wallet},
  };
  if (tenant != null) {
    owner['tenant'] = {
      'id': tenant.id,
      'version': tenant.version,
      'maxFee': '0',
      'invoiceFee': tenant.fees,
    };
    (tenant.memberSigned ? o : i)['tenant'] = {r'$stream': tenant.shardId};
  }
  return {
    r'$namespace': namespace,
    r'$contract': _contractRef(contract),
    r'$entry': 'create',
    r'$i': i,
    r'$o': o,
    r'$expire': expire,
  };
}

/// The umids a signed entry can have on the ledger (Activeledger
/// TransactionId.of): at network build 51103 or more `sha256($tx)`, below it
/// sha256 of the whole entry as sent (`$sigs` included). Both are tried: the
/// client does not know the nodes' build. Each is taken over THIS SDK's own
/// bytes: [al.Transaction.toString] is what is posted (`$sigs` before
/// `$tx`), and the ledger hashes the body it parsed in that order.
List<String> entryUmidCandidates(al.Transaction entry) => [
  sha256.convert(utf8.encode(entry.signedString)).toString(),
  sha256.convert(utf8.encode(entry.toString())).toString(),
];

final RegExp _feeDigits = RegExp(r'^[0-9]{1,30}$');

/// Varnir.Invoices' default ceilings when Varnir has set none: 1.2% service,
/// 1% deposit, no asset caps.
const Map<String, dynamic> invoiceDefaultCeiling = {
  'service': {'bps': 120, 'assets': <String, dynamic>{}},
  'deposit': {'bps': 100, 'assets': <String, dynamic>{}},
};

bool _wholeNumber(Object? v) =>
    v is int || (v is double && v.isFinite && v == v.truncateToDouble());

/// JavaScript's `/re/.test(v)` coerces [v] to a string: a JSON number is
/// tested by its digits.
bool _feeDigitsOf(Object? v) =>
    _feeDigits.hasMatch(v is double && _wholeNumber(v) ? '${v.toInt()}' : '$v');

BigInt _feeBigOf(Object? v) =>
    BigInt.parse(v is double ? '${v.toInt()}' : '$v');

Json? _clampInvoiceFee(Object? part, Object? cap, String assetKey) {
  StateError malformed() =>
      StateError("the tenancy's invoice fee is malformed");
  if (part is! Map ||
      !_wholeNumber(part['bps']) ||
      (part['bps'] as num) < 0 ||
      (part['bps'] as num) > 300 ||
      part['assets'] is! Map) {
    throw malformed();
  }
  final row = (part['assets'] as Map)[assetKey];
  if (row == null) return null;
  if (row is! Map || !_feeDigitsOf(row['min']) || !_feeDigitsOf(row['flat'])) {
    throw malformed();
  }
  final c = cap is Map && cap['assets'] is Map
      ? (cap['assets'] as Map)[assetKey]
      : null;
  BigInt capOf(String f) =>
      c is Map && _feeDigitsOf(c[f]) ? _feeBigOf(c[f]) : BigInt.zero;
  final capBps = cap is Map && _wholeNumber(cap['bps'])
      ? (cap['bps'] as num).toInt()
      : 0;
  BigInt lower(BigInt a, BigInt b) => a < b ? a : b;
  final bps = (part['bps'] as num).toInt();
  return {
    'bps': bps < capBps ? bps : capBps,
    'min': lower(_feeBigOf(row['min']), capOf('min')).toString(),
    'flat': lower(_feeBigOf(row['flat']), capOf('flat')).toString(),
  };
}

/// The fees a tenancy invoice snapshots now (Varnir.Invoices tenancyTerms):
/// the tenancy's `invoiceFee` at fee config [version] (the master's current
/// or previous config) for `network:token` ([network] the wallet's ledger
/// code), clamped to Varnir's `invoiceFeeCeiling`. `{service: {bps, min,
/// flat}, deposit: {...} or null}`. Throws a [StateError] with the ledger's
/// reason when the tenancy has no invoice fee, does not invoice this asset,
/// or would charge a service fee minimum of 0.
Json invoiceTermsFor(
  Object? master,
  int version,
  String network,
  String? token,
) {
  if (master is! Map) throw StateError('the tenancy could not be read');
  final current = master['feeConfig'];
  final previous = master['previousFeeConfig'];
  final fc = current is Map && current['version'] == version
      ? current
      : previous is Map && previous['version'] == version
      ? previous
      : null;
  final rule = fc?['invoiceFee'];
  if (rule is! Map || rule['service'] is! Map) {
    throw StateError(
      'this tenancy has set no invoice fee: its members cannot create '
      'invoices until it does',
    );
  }
  final ceiling = master['invoiceFeeCeiling'] ?? invoiceDefaultCeiling;
  Object? capOf(String part) => ceiling is Map ? ceiling[part] : null;
  final assetKey = '$network:${invoiceToken(token)}';
  final service = _clampInvoiceFee(rule['service'], capOf('service'), assetKey);
  if (service == null) {
    throw StateError('this tenancy does not invoice $assetKey');
  }
  if (service['min'] == '0') {
    throw StateError(
      "Varnir's ceiling for this tenancy allows no service fee minimum on "
      '$assetKey: no invoice in it until Varnir lists it',
    );
  }
  var deposit = rule['deposit'] == null
      ? null
      : _clampInvoiceFee(rule['deposit'], capOf('deposit'), assetKey);
  if (deposit != null &&
      deposit['bps'] == 0 &&
      deposit['min'] == '0' &&
      deposit['flat'] == '0') {
    deposit = null;
  }
  return {'service': service, 'deposit': deposit};
}

// ---- the deposit minimum ---------------------------------------------------
//
// A port of the network-codes package's deposit-minimum.ts's DEFAULTS (owner
// rulings 2026-11-10 and 2026-11-23): l1-relay and minigate drop a deposit
// below its asset's minimum, so an invoice for less could never be paid. A
// gateway's DEPOSIT_MINIMUMS override is server config this client cannot
// see: no overrides here.

/// Rough US$1 of each native coin, in whole units, by registry nativeSymbol.
const Map<String, String> nativeDepositMinimums = {
  'ETH': '0.0003',
  'BNB': '0.0015',
  'TRX': '3',
  'POL': '4',
};

/// Testnet native minimums, in whole units, by registry canonical code; used
/// only when the registry marks the network `environment: 'testnet'`.
const Map<String, String> testnetNativeDepositMinimums = {
  'sep': '0.00001',
  'base-sepolia': '0.00001',
  'arb-sepolia': '0.00001',
  'tbnb': '0.0001',
  'niles': '0.1',
  'shasta': '0.1',
  'polygon-amoy': '0.01',
};

/// Dollar stablecoins by upper-case registry symbol: one whole unit at the
/// token's own decimals.
const List<String> depositMinimumStablecoins = [
  'USDT',
  'TETHER',
  'USDC',
  'VUSDC',
];

final RegExp _wholeUnits = RegExp(r'^\d+(\.\d+)?$');

BigInt? _wholeToRaw(String whole, int decimals) {
  if (!_wholeUnits.hasMatch(whole) || decimals < 0) return null;
  final parts = whole.split('.');
  final frac = parts.length > 1 ? parts[1] : '';
  if (frac.length > decimals) return null;
  return BigInt.parse(parts[0] + frac.padRight(decimals, '0'));
}

/// Why an invoice of [amountRaw] cannot be paid on the network [ledgerCode]
/// (whose display name is [label]), or null. [tokenKey] is `#native` or the
/// registry address, [symbol] the registry's (the chain's native symbol for
/// native), [decimals] the token's. Bitcoin, Solana, unknown networks and a
/// token with no known value are not gated.
String? ledgerInvoiceMinimumProblem(
  String ledgerCode,
  String label,
  String tokenKey,
  String symbol,
  int decimals,
  String amountRaw,
) {
  final facts = registryEntry(ledgerCode);
  if (facts == null ||
      (facts['family'] != 'evm' && facts['family'] != 'tron')) {
    return null;
  }
  final String? whole;
  final int scale;
  if (tokenKey == '#native') {
    scale = facts['nativeDecimals'] as int;
    whole =
        (facts['environment'] == 'testnet'
            ? testnetNativeDepositMinimums[facts['canonical']]
            : null) ??
        nativeDepositMinimums['${facts['nativeSymbol']}'.toUpperCase()];
  } else {
    scale = decimals;
    whole = depositMinimumStablecoins.contains(symbol.trim().toUpperCase())
        ? '1'
        : null;
  }
  final raw = whole == null ? null : _wholeToRaw(whole, scale);
  if (raw == null || BigInt.parse(amountRaw) >= raw) return null;
  return 'The minimum payment on $label is $whole $symbol. Smaller deposits '
      'are not registered, so this invoice could never be paid. Nothing was '
      'signed.';
}

/// A Varnir.Invoices `cancel`: the creator closes its open invoice and frees
/// the amount.
Json invoiceCancelTx({
  required String contract,
  required String creator,
  required String invoice,
  required String wallet,
  required String namespace,
  required int expire,
}) => {
  r'$namespace': namespace,
  r'$contract': _contractRef(contract),
  r'$entry': 'cancel',
  r'$i': {
    'owner': {r'$stream': creator},
  },
  r'$o': {
    'invoice': {r'$stream': invoice},
    'wallet': {r'$stream': wallet},
  },
  r'$expire': expire,
};

/// A Varnir.CryptoTransfer `payinvoice`, signed by the payer: the invoice's
/// exact amount, network and token, `ref` = the invoice id, and the invoice,
/// its wallet and its creator as outputs. An untagged payer (not a tenancy
/// member). A tenancy invoice also names the creator's shard of its tenancy as
/// `$o.invoiceTenant` (last, so a hub invoice's bytes are unchanged); a member
/// payer signs [memberPayInvoiceTx] instead.
///
/// Key order is the TypeScript builder's (`buildPayInvoice`): the signed bytes.
Json invoicePayTx({
  required String contract,
  required String payer,
  required String invoice,
  required String wallet,
  required String creator,
  required String network,
  required String token,
  required String amount,
  required String namespace,
  required int expire,
  String? invoiceTenant,
}) => {
  r'$namespace': namespace,
  r'$contract': _contractRef(contract),
  r'$entry': 'payinvoice',
  r'$i': {
    'owner': {
      r'$stream': payer,
      'network': network,
      'token': token,
      'amount': amount,
      'invoiceId': invoice,
      'ref': invoice,
    },
  },
  r'$o': {
    'invoice': {r'$stream': invoice},
    'wallet': {r'$stream': wallet},
    'to': {r'$stream': creator},
    if (invoiceTenant != null) 'invoiceTenant': {r'$stream': invoiceTenant},
  },
  r'$expire': expire,
};

/// The `payinvoice` a tenancy MEMBER signs (the TypeScript `buildMemberPayInvoice`):
/// its tagged transfer ([buildMembershipTransfer]: the tag with maxFee, its own
/// shard as `$o.tenant`, `$r` as needed) to the invoice's creator with
/// `invoiceId` and `ref` on `$i.owner`, `$entry: payinvoice`, and the invoice,
/// its wallet and (a tenancy invoice) the creator's shard as
/// `$o.invoiceTenant`. The payer is debited the amount plus `quote.fee`.
MembershipTransfer memberPayInvoiceTx({
  required String contract,
  required String payer,
  required String invoice,
  required String wallet,
  required String creator,
  required String network,
  required String token,
  required String amount,
  required String namespace,
  required int expire,
  required String tenantId,
  required Map<String, dynamic>? master,
  Map<String, dynamic>? parent,
  required Map<String, dynamic>? payerState,
  int? now,
  String? invoiceTenant,
}) {
  final built = buildMembershipTransfer(
    cryptoTransferId: contract,
    namespace: namespace,
    from: payer,
    to: creator,
    network: network,
    token: token,
    amount: amount,
    tenantId: tenantId,
    master: master,
    parent: parent,
    senderState: payerState,
    expire: expire,
    now: now,
    ownerExtra: {'invoiceId': invoice, 'ref': invoice},
  );
  return MembershipTransfer(
    tx: {
      ...built.tx,
      r'$entry': 'payinvoice',
      r'$o': {
        ...(built.tx[r'$o'] as Map<String, dynamic>),
        'invoice': {r'$stream': invoice},
        'wallet': {r'$stream': wallet},
        if (invoiceTenant != null) 'invoiceTenant': {r'$stream': invoiceTenant},
      },
    },
    shardId: built.shardId,
    quote: built.quote,
    entryLabel: built.entryLabel,
  );
}

/// A refusal before anything is signed: the SDK error [code] and its [message].
class PayInvoiceRefusal {
  const PayInvoiceRefusal(this.code, this.message);
  final VarnirErrorCode code;
  final String message;
}

/// What a payment is built from, read off the invoice document.
class PayInvoiceFields {
  const PayInvoiceFields({
    required this.wallet,
    required this.creator,
    required this.network,
    required this.token,
    required this.amount,
    required this.key,
    this.kind = PayInvoiceKind.hub,
    this.tenantId,
    this.fees,
  });
  final String wallet;
  final String creator;
  final String network;
  final String token;
  final String amount;
  final Object? key;

  /// How the invoice is paid: hub, tenancy (names the creator's shard) or
  /// malformed (a tenancy invoice the ledger pays fee-free).
  final PayInvoiceKind kind;

  /// The invoice's tenancy and the fee terms it snapshotted ([PayInvoiceKind.tenancy] only).
  final String? tenantId;
  final Map<String, dynamic>? fees;
}

/// The result of [payInvoiceDocProblem]: exactly one of [refusal] and [fields].
class PayInvoiceDocCheck {
  const PayInvoiceDocCheck.refused(PayInvoiceRefusal this.refusal)
    : fields = null;
  const PayInvoiceDocCheck.ok(PayInvoiceFields this.fields) : refusal = null;
  final PayInvoiceRefusal? refusal;
  final PayInvoiceFields? fields;
}

final RegExp _payHex64 = RegExp(r'^[0-9a-f]{64}$');
final RegExp _payAmount = RegExp(r'^[1-9][0-9]*$');
final RegExp _payDigits = RegExp(r'^[0-9]+$');

/// Pay-an-invoice checks that depend only on the invoice document (vectors:
/// pay-invoice.json, checks 1-7; with [tenancy] true pay-invoice-tenancy.json),
/// in order, the first hit wins. [now] in ms. Without [tenancy] a tenancy
/// invoice (any `tenantId` but null or absent) is refused.
PayInvoiceDocCheck payInvoiceDocProblem(
  String invoiceId,
  String payer,
  Map<String, dynamic> doc,
  int now, {
  bool tenancy = false,
}) {
  PayInvoiceDocCheck refuse(VarnirErrorCode c, String m) =>
      PayInvoiceDocCheck.refused(PayInvoiceRefusal(c, m));
  if (doc['kind'] != 'varnir.invoice') {
    return refuse(VarnirErrorCode.notFound, '$invoiceId is not an invoice.');
  }
  if (doc['creator'] == payer) {
    return refuse(
      VarnirErrorCode.validation,
      'an invoice cannot be paid by its own creator.',
    );
  }
  if (doc['state'] != 'open') {
    return refuse(
      VarnirErrorCode.alreadySettled,
      'this invoice is ${_jsText(doc['state'])}, not open.',
    );
  }
  final expires = doc['expires'];
  if (expires is! num || expires <= now) {
    return refuse(VarnirErrorCode.alreadySettled, 'this invoice has expired.');
  }
  final kind = doc['tenantId'] == null
      ? PayInvoiceKind.hub
      : invoiceTenancyOf(doc);
  if (kind != PayInvoiceKind.hub && !tenancy) {
    return refuse(
      VarnirErrorCode.validation,
      'this invoice belongs to a tenancy: paying it from a balance is not '
      'supported yet, pay its address on L1. Nothing was signed.',
    );
  }
  final wallet = doc['wallet'];
  final creator = doc['creator'];
  if (wallet is! String ||
      !_payHex64.hasMatch(wallet) ||
      creator is! String ||
      !_payHex64.hasMatch(creator)) {
    return refuse(
      VarnirErrorCode.validation,
      'the invoice names no wallet or creator.',
    );
  }
  final network = doc['network'];
  final token = doc['token'];
  final amount = doc['amount'];
  if (network is! String ||
      token is! String ||
      amount is! String ||
      !_payAmount.hasMatch(amount)) {
    return refuse(
      VarnirErrorCode.validation,
      'the invoice has no readable asset or amount.',
    );
  }
  return PayInvoiceDocCheck.ok(
    PayInvoiceFields(
      wallet: wallet,
      creator: creator,
      network: network,
      token: token,
      amount: amount,
      key: doc['key'],
      kind: kind,
      tenantId: kind == PayInvoiceKind.tenancy
          ? doc['tenantId'] as String
          : null,
      fees: kind == PayInvoiceKind.tenancy
          ? (doc['fees'] as Map).cast<String, dynamic>()
          : null,
    ),
  );
}

/// The wallet-index and balance checks (vectors checks 8-10), after
/// [payInvoiceDocProblem]: a refusal or null. [walletDoc] and [payerDoc] are
/// null when unreadable. [payerFee] is the payer's own tenancy fee `t` (a
/// member's tag), taken on top of the amount: the balance must cover both.
PayInvoiceRefusal? payInvoiceFundsProblem(
  String invoiceId,
  PayInvoiceFields fields,
  Map<String, dynamic>? walletDoc,
  Map<String, dynamic>? payerDoc, {
  String payerFee = '0',
}) {
  final index = walletDoc?['openInvoices'];
  final key = fields.key;
  final entry = index is Map && key is String ? index[key] : null;
  if (entry is! Map || entry['invoiceId'] != invoiceId) {
    return const PayInvoiceRefusal(
      VarnirErrorCode.alreadySettled,
      "the merchant's wallet no longer lists this invoice as open.",
    );
  }
  if (entry.containsKey('reserved')) {
    return const PayInvoiceRefusal(
      VarnirErrorCode.validation,
      'a payment of this invoice is already held; it is paid or returned '
      'when that hold ends.',
    );
  }
  final layer2 = payerDoc?['layer2'];
  final net = layer2 is Map ? layer2[fields.network] : null;
  final tok = net is Map ? net[fields.token] : null;
  final text = tok is Map ? tok['balance'] : '0';
  final balance = text is String && _payDigits.hasMatch(text)
      ? BigInt.parse(text)
      : BigInt.zero;
  if (balance < BigInt.parse(fields.amount)) {
    return const PayInvoiceRefusal(
      VarnirErrorCode.insufficientBalance,
      'the balance is below the invoice amount (a payment is never split '
      'between the balance and L1). Nothing was signed.',
    );
  }
  if (balance < BigInt.parse(fields.amount) + BigInt.parse(payerFee)) {
    return PayInvoiceRefusal(
      VarnirErrorCode.insufficientBalance,
      "the balance is below the invoice amount plus this identity's tenancy "
      'fee of $payerFee (a payment is never split between the balance and '
      'L1). Nothing was signed.',
    );
  }
  return null;
}

String _jsText(Object? v) => v == null ? 'undefined' : '$v';

// -- Tenancy payers (decisions 2026-11-29, Q1 Q2 Q4; pay-invoice-tenancy.json) --

bool _payIsSafeInt(Object? v) =>
    (v is int || (v is double && v.isFinite && v == v.truncateToDouble())) &&
    (v as num).abs() <= 9007199254740991;

/// The payer's membership record (`tm`), or null. No lease (2026-11-30): any
/// record counts, as the ledger counts it; `tm.expires` is not read. [at] is
/// kept for callers.
Map<String, dynamic>? _liveRecord(Map<String, dynamic>? payerDoc, int at) {
  final tm = payerDoc?['tm'];
  if (tm is! Map) return null;
  return tm.cast<String, dynamic>();
}

/// What [payInvoicePayerTenancy] decided: exactly one of [error], [lookup] or
/// the answer ([tenantId], null for an untagged payer, and whether the caller
/// [named] it).
class PayInvoicePayer {
  const PayInvoicePayer.tenancy(this.tenantId, {required this.named})
    : error = null,
      lookup = null;
  const PayInvoicePayer.lookup(String this.lookup)
    : tenantId = null,
      named = false,
      error = null;
  const PayInvoicePayer.refused(PayInvoiceRefusal this.error)
    : tenantId = null,
      named = false,
      lookup = null;
  final String? tenantId;
  final bool named;
  final String? lookup;
  final PayInvoiceRefusal? error;
}

String _suspendedMessage(String tenantId) =>
    "This identity's tenancy $tenantId is suspended, so a payment tagged with "
    "it is refused (revoked or suspended): leave the tenancy, or pay the "
    "invoice's address on L1. Nothing was signed.";

/// The text for a suspended tenancy (shared with the client).
String payInvoiceSuspendedMessage(String tenantId) =>
    _suspendedMessage(tenantId);

/// Whether the payer pays as a tenancy member, from the payer's own document
/// (decisions Q1, Q2): a member's payment always carries its tenancy's tag.
/// [at] is the latest time the payment can reach the ledger: max(now, $expire).
///
/// [named] (the caller's `tenant.id`) is taken as given. No `tm`, or a lease
/// that ends by [at], pays untagged. A record whose hash is the invoice's own
/// tenancy's is tagged automatically. Any other record naming its tenancy
/// (`tm.m`) asks for that master first (`lookup`); pass it as [recordMaster]
/// (null when the nodes agree it is absent). Then: absent or revoked pays
/// untagged, a suspended tenancy is CONTRACT_REJECTED, a record that does not
/// match is VALIDATION, and a live membership must be named by the caller.
PayInvoicePayer payInvoicePayerTenancy(
  Map<String, dynamic> invoice,
  String payer,
  Map<String, dynamic>? payerDoc,
  int at, {
  String? named,
  bool recordMasterGiven = false,
  Map<String, dynamic>? recordMaster,
}) {
  if (named != null) return PayInvoicePayer.tenancy(named, named: true);
  final tm = _liveRecord(payerDoc, at);
  if (tm == null) return const PayInvoicePayer.tenancy(null, named: false);
  final invTenant = invoice['tenantId'];
  final own = invTenant is String && _payHex64.hasMatch(invTenant)
      ? invTenant
      : null;
  if (own != null && tm['h'] == tenantMemberHash({'tenantId': own}, payer)) {
    return PayInvoicePayer.tenancy(own, named: false);
  }
  final m = membershipMasterOf(tm);
  PayInvoicePayer refuse(VarnirErrorCode c, String message) =>
      PayInvoicePayer.refused(PayInvoiceRefusal(c, message));
  if (m == null) {
    return refuse(
      VarnirErrorCode.validation,
      'This identity belongs to a tenancy that its membership record does not '
      "name, and a member's payment carries its tenancy's tag: pass tenant: "
      '{id} naming that tenancy. Nothing was signed.',
    );
  }
  if (!recordMasterGiven) return PayInvoicePayer.lookup(m);
  final rm = recordMaster;
  if (rm == null || rm['kind'] != 'varnir.tenant' || rm['tenantId'] != m) {
    return const PayInvoicePayer.tenancy(null, named: false);
  }
  if (tm['h'] != tenantMemberHash(rm, payer)) {
    return refuse(
      VarnirErrorCode.validation,
      m == own
          ? "This identity's membership record names this invoice's tenancy "
                'but does not match it (it may be out of date): join the '
                "tenancy again, or pay the invoice's address on L1. Nothing "
                'was signed.'
          : "This identity's membership record names tenancy $m but does not "
                'match it (it may be out of date): join the tenancy again, or '
                "pay the invoice's address on L1. Nothing was signed.",
    );
  }
  final rb = rm['revokedBefore'];
  final revokedBefore = _payIsSafeInt(rb) ? rb as num : 0;
  final issued = tm['issued'];
  if (!(_payIsSafeInt(issued) && (issued as num) > revokedBefore)) {
    return const PayInvoicePayer.tenancy(null, named: false);
  }
  final suspended = rm['suspended'];
  if (!(suspended == null ||
      suspended == false ||
      suspended == 0 ||
      suspended == '')) {
    return refuse(VarnirErrorCode.contractRejected, _suspendedMessage(m));
  }
  final parentId = rm['parentId'];
  return refuse(
    VarnirErrorCode.validation,
    'This identity belongs to tenancy $m'
    '${parentId is String ? ' (a sub-tenancy of $parentId)' : ''}, not the '
    "invoice's, and a member's payment carries its own tenancy's tag: pass "
    "tenant: {id: '$m'} to pay as its member. Nothing was signed.",
  );
}

/// The refusal for a caller that cannot name a tenancy or show a member's fee
/// (`payInvoice(asMember: PayInvoiceAsMember.refuse)`), or null: a payer with
/// a live membership record at [at]. Read from the payer's own document only.
PayInvoiceRefusal? payInvoiceMemberHereProblem(
  Map<String, dynamic>? payerDoc,
  int at,
) {
  final tm = _liveRecord(payerDoc, at);
  if (tm == null) return null;
  final m = membershipMasterOf(tm);
  return PayInvoiceRefusal(
    VarnirErrorCode.validation,
    'This identity belongs to ${m != null ? 'tenancy $m' : 'a tenancy'}; '
    'paying invoices from the balance as a tenancy member is not available '
    "here yet. Pay the invoice's address on L1. Nothing was signed.",
  );
}

/// The signing key a payment is judged by: its [stake], [hash] (what the
/// identity's `restrictions` are keyed by) and listed [policy].
class PayInvoiceKey {
  const PayInvoiceKey({required this.stake, this.hash, this.policy});
  final int stake;
  final String? hash;
  final Map<String, dynamic>? policy;
}

/// The key and approval refusals of paying an invoice (decision Q4), or null:
/// a payment that names a tenancy (a tenancy invoice, or a member payer's tag)
/// is never raised for a co-signer's or the treasury's approval, so it is
/// refused before signing when it would be. An untagged payment of a hub
/// invoice is not checked. [key] null: the retryable NODE_UNREACHABLE. A key
/// with a spending policy cannot send a tagged payment at all.
///
/// [tagFreeOn] (M-B, the held-fee decision for policy members):
/// with tag-free tenancy fees on, the ledger takes a member's TAGGED payment
/// from a key with a spending policy and raises one that needs approval with
/// the payer's tenancy fee held in escrow, so neither is refused here. Off (the
/// default, and whenever the switch could not be read), both are refused as
/// before. An untagged payment of a tenancy invoice is refused either way.
PayInvoiceRefusal? payInvoiceApprovalProblem(
  Map<String, dynamic>? payerDoc,
  PayInvoiceKey? key,
  ({String network, String token, String amount}) give, {
  required bool tagged,
  required bool tenancyInvoice,
  bool tagFreeOn = false,
}) {
  if (!tagged && !tenancyInvoice) return null;
  if (key == null) {
    return const PayInvoiceRefusal(
      VarnirErrorCode.nodeUnreachable,
      "this client's key was not found among the identity's ledger keys, so "
      'whether the payment needs approval is unknown. Nothing was signed. Try '
      'again.',
    );
  }
  final restrictions = payerDoc?['restrictions'];
  final hash = key.hash;
  final entry = hash != null && restrictions is Map ? restrictions[hash] : null;
  final entryPolicy = entry is Map ? entry['policy'] : null;
  final Map? policy = entryPolicy is Map ? entryPolicy : key.policy;
  final held = tagged && tagFreeOn;
  if (held) return null;
  if (tagged && policy != null) {
    return const PayInvoiceRefusal(
      VarnirErrorCode.validation,
      'a key with a spending policy cannot send a payment tagged with its '
      'tenancy (the ledger refuses it): pay with the identity\'s owner key, or '
      "pay the invoice's address on L1. Nothing was signed.",
    );
  }
  if (orderNeedsApproval(payerDoc, key.stake, policy, {
    'network': give.network,
    'token': give.token,
    'amount': give.amount,
  })) {
    return PayInvoiceRefusal(
      VarnirErrorCode.validation,
      "this payment needs a co-signer's or the treasury's approval, and a "
      'payment that names a tenancy (${tenancyInvoice ? 'a tenancy invoice' : "the payer's tenancy tag"}) '
      "cannot be raised for approval: pay with the identity's owner key, or "
      "pay the invoice's address on L1. Nothing was signed.",
    );
  }
  return null;
}

BigInt _feeOf(Object? t, BigInt a) {
  if (t is! Map) return BigInt.zero;
  final bps = t['bps'];
  final min = t['min'];
  final flat = t['flat'];
  if (!(bps is int || (bps is double && bps == bps.truncateToDouble())) ||
      min is! String ||
      flat is! String ||
      !_feeDigits.hasMatch(min) ||
      !_feeDigits.hasMatch(flat)) {
    return BigInt.zero;
  }
  var base = (a * BigInt.from(bps as num)) ~/ BigInt.from(10000);
  final floor = BigInt.parse(min);
  if (base < floor) base = floor;
  return base + BigInt.parse(flat);
}

/// About the most a payment of [gross] (raw units) pays the invoice's tenancy
/// as its service fee, on the invoice's own snapshot terms ([fees]; null for a
/// hub invoice: "0"): bps of the gross rounded down, at least the minimum, plus
/// the flat part, and at most half the gross (the TypeScript `invoiceQuote`).
String invoiceServiceFee(Map<String, dynamic>? fees, String gross) {
  if (fees == null) return '0';
  final a = BigInt.parse(gross);
  final fee = _feeOf(fees['service'], a);
  final half = a ~/ BigInt.two;
  return (fee < half ? fee : half).toString();
}
