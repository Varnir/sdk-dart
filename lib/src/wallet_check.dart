// Wallet check ("Check this wallet"): the flow behind VarnirClient.checkWallet
// and its companions, the typed result, the typed errors, strict parsing of
// every answer, and the TronGrid reader. Ported from the reference's
// wallet-check.ts and wallet-check-fetch.ts (spec
// the check-wallet design; wire contract
// https://docs.varnir.site/sdk/wallet-check).
//
// The flow (runWalletCheck): validate, quote (owner-signed GET
// /api/check/quote), maxPrice guard, read the chain from this host (TronGrid,
// keyless and paced; the signed /api/check/chain proxy when TronGrid
// rate-limits), Deep: quote again at the size the read found, maxPrice guard,
// sign and submit the Varnir.Plans holdService hold with the identity's own
// key (skipped while the check is free), POST /api/check, the typed result.
//
// The ref is the idempotency key: a call that failed after the quote is
// retried by passing its ref back, and never charges twice.
//
// NOT PINNED: the vectors record only checkWallet's first request (the quote).
// Everything after it - the TronGrid read and its proxy fallback, the Deep
// re-quote, the hold, POST /api/check and its retries, cancellation - is
// transcribed from the reference and covered by test/wallet_check_test.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' as crypto;

import 'bitcoin.dart' show base58checkDecode;
import 'errors.dart';

/// Shown under every score and in every answer, verbatim (spec 12.2).
const String walletCheckDisclaimer =
    'The Safety Score is an internal indicator, not a regulated risk rating or financial advice. '
    'It is worked out automatically from public blockchain data that your device read, and it can be '
    'incomplete or wrong. Check for yourself before you send money.';

/// The chains a wallet check reads. "tron-nile" is Tron's testnet (drills).
const List<String> walletCheckChains = ['tron', 'tron-nile'];

/// "basic" reads 30 days; "deep" reads 90 days and needs a paid plan.
const List<String> walletCheckDepths = ['basic', 'deep'];

/// A Deep dive's price size: up to 1,000 transfers small, 5,000 medium,
/// else large (decision D1).
const List<String> walletCheckSizes = ['small', 'medium', 'large'];

/// The USDT contract per chain (Nile's test USDT for drills).
const Map<String, String> walletCheckUsdt = {
  'tron': 'TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t',
  'tron-nile': 'TXYZopYRdj2D9XRtbG411XZZ3kM5VkAeBf',
};

/// TronGrid per chain.
const Map<String, String> trongridBase = {
  'tron': 'https://api.trongrid.io',
  'tron-nile': 'https://nile.trongrid.io',
};

final RegExp _hex32 = RegExp(r'^[0-9a-f]{32}$');
final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');
final RegExp _refPattern = RegExp(
  r'^c1\.([bd])([sml])([01])([01])\.([0-9a-z]{1,11})\.([A-Za-z0-9_-]{22})\.([A-Za-z0-9_-]{22})$',
);
final RegExp _cursorPattern = RegExp(r'^[0-9]{1,16}\.[0-9a-f]{32}$');
final RegExp _priceKey = RegExp(r'^check\.[a-z0-9.]{1,40}$');
final RegExp _bandPattern = RegExp(r'^[a-z][a-z-]{0,31}$');

const int _maxSafeInteger = 9007199254740991;

// ---- public types ----------------------------------------------------------

/// A price for one check, and the ref to sign into its hold.
class WalletCheckQuote {
  const WalletCheckQuote({
    required this.depth,
    required this.size,
    required this.multisig,
    required this.premium,
    required this.priceKeys,
    required this.breakdown,
    required this.price,
    required this.cap,
    required this.ref,
    required this.notAfter,
    required this.holdMs,
    this.freeEligible,
    this.freeReason,
    this.freeNextAt,
    required this.disclaimer,
  });

  final String depth;
  final String size;
  final bool multisig;
  final bool premium;

  /// Always "check".
  String get service => 'check';

  /// The Varnir.Plans price keys, in the order the hold signs them.
  final List<String> priceKeys;
  final List<({String key, int credits})> breakdown;

  /// Credits.
  final int price;

  /// The most one check may cost.
  final int cap;

  /// The idempotency key; see [CheckWalletOptions.ref].
  final String ref;

  /// The latest ms the hold may be placed (the hold's signed notAfter).
  final int notAfter;
  final int holdMs;

  /// Whether this check would be free (no hold); null when unknown.
  final bool? freeEligible;

  /// Why it is not free: basic-only, plan, locked, used, busy or ip.
  final String? freeReason;

  /// When "used": the first ms of next month.
  final int? freeNextAt;
  final String disclaimer;

  Map<String, Object?> toJson() => {
    'depth': depth,
    'size': size,
    'multisig': multisig,
    'premium': premium,
    'service': service,
    'priceKeys': priceKeys,
    'breakdown': [
      for (final b in breakdown) {'key': b.key, 'credits': b.credits},
    ],
    'price': price,
    'cap': cap,
    'ref': ref,
    'notAfter': notAfter,
    'holdMs': holdMs,
    'freeEligible': freeEligible,
    'freeReason': freeReason,
    'freeNextAt': freeNextAt,
    'disclaimer': disclaimer,
  };
}

/// One wallet check's result.
///
/// [score] is the Safety Score, 0-100 (null when there is not enough
/// history), worked out by the backend. IT IS AN INTERNAL INDICATOR, NOT A
/// REGULATED RISK RATING OR FINANCIAL ADVICE. Show [disclaimer] wherever you
/// show the score.
class WalletCheckResult {
  const WalletCheckResult({
    required this.id,
    required this.report,
    this.score,
    this.band,
    required this.cached,
    required this.older,
    this.checkedAt,
    required this.depth,
    required this.requestedDepth,
    required this.price,
    required this.charged,
    required this.free,
    required this.chargePending,
    required this.verified,
    this.verificationNote,
    required this.disclaimer,
    this.ref,
    this.shared,
  });

  /// The report id (32 hex): what getWalletCheck / shareWalletCheck take.
  final String id;

  /// The report the backend wrote (spec 12.1), as sent.
  final Map<String, dynamic> report;
  final int? score;

  /// established, normal, unusual or caution, or null.
  final String? band;

  /// Served from a stored result for the same address.
  final bool cached;

  /// A stored result past the fresh window.
  final bool older;

  /// When the chain data behind the report was read (ms).
  final int? checkedAt;
  final String depth;
  final String requestedDepth;

  /// Credits charged (0 when free).
  final int price;
  final bool charged;
  final bool free;
  final bool chargePending;

  /// The spot checks against the chain all passed (current balance, newest
  /// transfer, permissions; older history is as this host read it).
  final bool verified;
  final String? verificationNote;
  final String disclaimer;

  /// The ref this check ran under. Absent on getWalletCheck.
  final String? ref;

  /// getWalletCheck only: whether a share link is on.
  final bool? shared;

  Map<String, Object?> toJson() => {
    'id': id,
    'report': report,
    'score': score,
    'band': band,
    'cached': cached,
    'older': older,
    'checkedAt': checkedAt,
    'depth': depth,
    'requestedDepth': requestedDepth,
    'price': price,
    'charged': charged,
    'free': free,
    'chargePending': chargePending,
    'verified': verified,
    'verificationNote': ?verificationNote,
    'share': null,
    'disclaimer': disclaimer,
    'ref': ?ref,
    'shared': ?shared,
  };
}

/// One row of "my checks".
class WalletCheckSummary {
  const WalletCheckSummary({
    required this.id,
    required this.chain,
    required this.address,
    required this.depth,
    required this.requestedDepth,
    this.score,
    this.band,
    required this.credits,
    required this.free,
    required this.cached,
    required this.shared,
    required this.status,
    this.checkedAt,
    required this.createdAt,
  });

  final String id;
  final String chain;
  final String address;
  final String depth;
  final String requestedDepth;
  final int? score;
  final String? band;

  /// Credits charged.
  final int credits;
  final bool free;
  final bool cached;
  final bool shared;

  /// charged, free or charge_pending.
  final String status;
  final int? checkedAt;
  final int createdAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'chain': chain,
    'address': address,
    'depth': depth,
    'requestedDepth': requestedDepth,
    'score': score,
    'band': band,
    'credits': credits,
    'free': free,
    'cached': cached,
    'shared': shared,
    'status': status,
    'checkedAt': checkedAt,
    'createdAt': createdAt,
  };
}

/// One page of "my checks".
class WalletCheckPage {
  const WalletCheckPage({required this.items, this.nextCursor});

  final List<WalletCheckSummary> items;

  /// Pass to listWalletChecks(cursor:) for the next page; null on the last.
  final String? nextCursor;

  Map<String, Object?> toJson() => {
    'items': [for (final i in items) i.toJson()],
    'nextCursor': nextCursor,
  };
}

/// A share link. The token is shown once: only its hash is stored.
class WalletCheckShare {
  const WalletCheckShare({
    required this.id,
    required this.token,
    required this.url,
    required this.sharedAt,
  });

  final String id;
  final String token;
  final String url;
  final int sharedAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'token': token,
    'url': url,
    'sharedAt': sharedAt,
  };
}

/// Cancels a running [VarnirClient.checkWallet]. Before the hold nothing is
/// charged; after it, retry with the cancellation's `ref`.
class WalletCheckCancellation {
  bool _cancelled = false;
  final Completer<void> _done = Completer<void>();

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _done.complete();
  }

  Future<void> get _whenCancelled => _done.future;
}

/// A cancelled check (the reference's AbortError). [ref] is set once a
/// quote was issued.
class WalletCheckCancelled implements Exception {
  const WalletCheckCancelled([this.ref]);

  final String? ref;

  @override
  String toString() => 'The check was cancelled.';
}

/// One stage of a running check.
class CheckWalletProgress {
  const CheckWalletProgress(
    this.stage, {
    this.ref,
    this.credits,
    this.phase,
    this.requests,
    this.page,
  });

  /// quote, read, hold or check.
  final String stage;
  final String? ref;
  final int? credits;

  /// read only: account, transfers, before-window, txs or counterparties.
  final String? phase;
  final int? requests;
  final int? page;
}

/// One HTTP GET the chain reader makes: the status, and the parsed JSON body
/// on a 2xx (else null). A thrown error is a network failure.
typedef WalletCheckFetch =
    Future<({int status, Object? body})> Function(String url);

/// Pacing and page caps for the chain read; the defaults suit TronGrid's
/// keyless limit (about 1 request a second per IP, measured 2026-10-23).
class WalletCheckFetchOptions {
  const WalletCheckFetchOptions({
    this.maxRps = 3,
    this.startRps = 1,
    this.minRps = 1,
    this.rpsMarginMs = 50,
    this.budgetMs = const {'basic': 20000, 'deep': 60000},
    this.windowDays = const {'basic': 30, 'deep': 90},
    this.pages = const {
      'basic': (transfers: 10, txs: 3),
      'deep': (transfers: 100, txs: 20),
    },
    this.pageSize = 200,
    this.maxRetries = 3,
    this.backoffMs = 2500,
    this.counterparties = const {'basic': 5, 'deep': 20},
    this.sliceCounterparties = 5,
  });

  /// Hard cap: never more than this many request starts in any second.
  final int maxRps;

  /// The pace the read starts at (never above maxRps).
  final num startRps;

  /// The pace falls to this after rate-limit answers.
  final num minRps;

  /// Extra spacing on top of the 1 s window, for network jitter.
  final int rpsMarginMs;
  final Map<String, int> budgetMs;
  final Map<String, int> windowDays;
  final Map<String, ({int transfers, int txs})> pages;
  final int pageSize;
  final int maxRetries;

  /// TronGrid suspends for 2 s; a retry at exactly 2 s was still refused.
  final int backoffMs;

  /// Counterparty accounts read, by depth (the 30-day top 5 always).
  final Map<String, int> counterparties;
  final int sliceCounterparties;
}

/// What to check, and how.
class CheckWalletOptions {
  const CheckWalletOptions({
    required this.address,
    this.chain,
    this.depth,
    this.premium,
    this.refresh,
    this.maxPrice,
    this.ref,
    this.onProgress,
    this.cancellation,
    this.fetch,
    this.fetchOptions,
    this.now,
    this.sleep,
  });

  /// The TRON address to check (base58check, `T...`).
  final String address;

  /// Default "tron". "tron-nile" reads Tron's testnet.
  final String? chain;

  /// Default "basic" (30 days). "deep" reads 90 days.
  final String? depth;

  /// Deep dive only: the premium model.
  final bool? premium;

  /// Skip any stored result and write a new report.
  final bool? refresh;

  /// The most credits this check may cost (PriceTooHighError above it,
  /// before anything is held).
  final int? maxPrice;

  /// The ref of an earlier attempt: retrying with it never charges twice.
  final String? ref;
  final void Function(CheckWalletProgress progress)? onProgress;
  final WalletCheckCancellation? cancellation;

  /// The GET used for TronGrid reads (default: the client's HTTP client).
  final WalletCheckFetch? fetch;
  final WalletCheckFetchOptions? fetchOptions;

  /// The clock and the sleep the reader paces with; for tests.
  final int Function()? now;
  final Future<void> Function(Duration duration)? sleep;
}

// ---- errors ----------------------------------------------------------------

/// What to do after a [WalletCheckError]:
/// - `same-ref`  retry checkWallet(ref: err.ref); never charges twice.
/// - `new-quote` start again without a ref (nothing was charged).
/// - `later`     wait ([WalletCheckError.retryAfterMs] when known), then retry.
/// - `never`     not retryable as is.
abstract final class WalletCheckRetry {
  static const String sameRef = 'same-ref';
  static const String newQuote = 'new-quote';
  static const String later = 'later';
  static const String never = 'never';
}

/// The base of every wallet-check error. A [VarnirError], so [code]
/// branches as usual.
class WalletCheckError extends VarnirError {
  WalletCheckError(
    super.code,
    super.message, {
    this.status,
    this.serverCode,
    this.ref,
    String? retry,
    this.retryAfterMs,
  }) : retry = retry ?? WalletCheckRetry.never;

  /// The HTTP status, when the backend answered.
  final int? status;

  /// The backend's own `error` code, or a client-side one
  /// (`malformed_response`, `ledger`, `network`, `chain_read`).
  final String? serverCode;

  /// The idempotency key of the attempt, once a quote was issued.
  final String? ref;
  final String retry;
  final int? retryAfterMs;

  /// Retryable here means "retry with the same ref (or after the wait)": the
  /// ref makes the resend safe.
  @override
  bool get retryable =>
      retry == WalletCheckRetry.sameRef || retry == WalletCheckRetry.later;
}

/// Checks are off: paused, not on this network or plan, or no Plans ids.
class WalletCheckNotEnabledError extends WalletCheckError {
  WalletCheckNotEnabledError(
    String message, {
    super.status,
    super.serverCode,
    super.ref,
    super.retry,
  }) : super(VarnirErrorCode.checkNotEnabled, message);
}

/// The credit balance cannot cover the hold. Nothing was charged.
class InsufficientCreditsError extends WalletCheckError {
  InsufficientCreditsError(
    String message, {
    super.status,
    super.serverCode,
    super.ref,
  }) : super(
         VarnirErrorCode.insufficientCredits,
         message,
         retry: WalletCheckRetry.never,
       );
}

/// The quote is past its window, or the price moved. Start again.
class QuoteExpiredError extends WalletCheckError {
  QuoteExpiredError(String message, {super.status, super.serverCode, super.ref})
    : super(
        VarnirErrorCode.quoteExpired,
        message,
        retry: WalletCheckRetry.newQuote,
      );
}

/// The hold was refused or does not match, or the payment failed.
class HoldRejectedError extends WalletCheckError {
  HoldRejectedError(
    String message, {
    super.status,
    super.serverCode,
    super.ref,
    super.retry,
  }) : super(VarnirErrorCode.holdRejected, message);
}

/// The quote is above maxPrice. Refused before anything was held.
class PriceTooHighError extends WalletCheckError {
  PriceTooHighError(this.price, this.maxPrice, {super.ref})
    : super(
        VarnirErrorCode.priceTooHigh,
        'This check costs $price credits, above your maxPrice of $maxPrice. '
        'Nothing was charged.',
        retry: WalletCheckRetry.never,
      );

  final int price;
  final int maxPrice;
}

/// The backend refused the chain data this host read.
class UploadRejectedError extends WalletCheckError {
  UploadRejectedError(
    String message, {
    super.status,
    super.serverCode,
    super.ref,
    this.reasons = const [],
  }) : super(
         VarnirErrorCode.uploadRejected,
         message,
         retry: WalletCheckRetry.newQuote,
       );

  /// The backend's validation errors or spot-check reasons, when given.
  final List<String> reasons;
}

/// Too many requests.
class RateLimitedError extends WalletCheckError {
  RateLimitedError(
    String message, {
    super.status,
    super.serverCode,
    super.ref,
    super.retry,
    super.retryAfterMs,
  }) : super(VarnirErrorCode.rateLimited, message);
}

/// The report is stored but the charge is still being taken (HTTP 202).
/// The report is in [result]. Retry with the same ref.
class ChargePendingError extends WalletCheckError {
  ChargePendingError(this.result, {super.status, super.ref})
    : id = result.id,
      super(
        VarnirErrorCode.chargePending,
        'The check ${result.id} is done, but the charge is still being taken. '
        'Retry with the same ref.',
        retry: WalletCheckRetry.sameRef,
      );

  final String id;
  final WalletCheckResult result;
}

/// The service, the ledger or the network failed, or answered something
/// malformed. Retry with the same ref.
class WalletCheckUnavailableError extends WalletCheckError {
  WalletCheckUnavailableError(
    String message, {
    super.status,
    super.serverCode,
    super.ref,
    String? retry,
  }) : super(
         VarnirErrorCode.checkUnavailable,
         message,
         retry: retry ?? WalletCheckRetry.sameRef,
       );
}

WalletCheckUnavailableError _malformed(String what, [String? ref]) =>
    WalletCheckUnavailableError(
      'The server answered $what in an unexpected shape.',
      serverCode: 'malformed_response',
      ref: ref,
    );

/// The typed error for a backend refusal.
Exception walletCheckFailure(
  int status,
  Object? body, {
  String? ref,
  int? retryAfterMs,
}) {
  final b = body is Map ? body : const {};
  final code = b['error'] is String ? b['error'] as String : 'unknown';
  final message = b['message'] is String
      ? b['message'] as String
      : b['error'] is String
      ? b['error'] as String
      : 'The check service answered HTTP $status.';
  if (status == 429) {
    return RateLimitedError(
      message,
      status: status,
      serverCode: code,
      ref: ref,
      retry: ref != null ? WalletCheckRetry.sameRef : WalletCheckRetry.later,
      retryAfterMs: retryAfterMs,
    );
  }
  switch (code) {
    case 'paused':
      return WalletCheckNotEnabledError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
        retry: WalletCheckRetry.later,
      );
    case 'not_enabled' || 'not_allowed' || 'plan_not_allowed':
      return WalletCheckNotEnabledError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
      );
    case 'busy':
      return WalletCheckUnavailableError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
        retry: WalletCheckRetry.later,
      );
    case 'quote_expired' ||
        'hold_expired' ||
        'hold_settled' ||
        'ref_used' ||
        'bad_ref':
      return QuoteExpiredError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
      );
    case 'hold_missing':
      return HoldRejectedError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
        retry: WalletCheckRetry.sameRef,
      );
    case 'hold_mismatch' || 'payment_failed':
      return HoldRejectedError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
        retry: WalletCheckRetry.newQuote,
      );
    case 'invalid_upload' || 'data_mismatch' || 'too_large':
      final list = b['reasons'] is List
          ? b['reasons'] as List
          : b['errors'] is List
          ? b['errors'] as List
          : const [];
      return UploadRejectedError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
        reasons: list.whereType<String>().take(10).toList(),
      );
    case 'in_progress':
      return WalletCheckUnavailableError(
        message,
        status: status,
        serverCode: code,
        ref: ref,
        retry: WalletCheckRetry.sameRef,
      );
  }
  if (status == 400 || code == 'bad_price') {
    return VarnirError(VarnirErrorCode.validation, message);
  }
  if (status == 401) return VarnirError(VarnirErrorCode.notOwner, message);
  if (status == 404) return VarnirError(VarnirErrorCode.notFound, message);
  if (status == 409 && code == 'not_shareable') {
    return VarnirError(VarnirErrorCode.validation, message);
  }
  return WalletCheckUnavailableError(
    message,
    status: status,
    serverCode: code,
    ref: ref,
  );
}

/// The typed error for a Varnir.Plans holdService refusal (or a ledger
/// outage).
Object holdFailure(Object e, String ref) {
  if (e is! VarnirError) return e;
  if (e.code == VarnirErrorCode.nodeUnreachable) {
    // The hold may or may not have landed; the same ref is a no-op if it did.
    return WalletCheckUnavailableError(
      e.message,
      serverCode: 'ledger',
      ref: ref,
    );
  }
  final m = e.message.toLowerCase();
  if (m.contains('not enough credits')) {
    return InsufficientCreditsError(e.message, serverCode: 'ledger', ref: ref);
  }
  if (m.contains('is switched off') || m.contains('is not open to the')) {
    return WalletCheckNotEnabledError(
      e.message,
      serverCode: 'ledger',
      ref: ref,
    );
  }
  if (m.contains('hold request expired') ||
      m.contains('too far ahead') ||
      m.contains('do not match the current price')) {
    return QuoteExpiredError(e.message, serverCode: 'ledger', ref: ref);
  }
  if (m.contains('holds may be open at once')) {
    return RateLimitedError(
      e.message,
      serverCode: 'ledger',
      ref: ref,
      retry: WalletCheckRetry.later,
    );
  }
  return HoldRejectedError(
    e.message,
    serverCode: 'ledger',
    ref: ref,
    retry: WalletCheckRetry.newQuote,
  );
}

// ---- strict parsing --------------------------------------------------------

/// A JavaScript safe integer, as an int, or null. JSON `1.0` counts, as it
/// does in JavaScript.
int? _safeInt(Object? v) {
  if (v is int) return v.abs() <= _maxSafeInteger ? v : null;
  if (v is double && v.isFinite && v == v.truncateToDouble()) {
    return v.abs() <= _maxSafeInteger ? v.toInt() : null;
  }
  return null;
}

bool _isCount(Object? v) => (_safeInt(v) ?? -1) >= 0;
bool _isMs(Object? v) => (_safeInt(v) ?? 0) > 0;
bool _isStr(Object? v, [int max = 2000]) => v is String && v.length <= max;
bool _isScore(Object? v) {
  final n = _safeInt(v);
  return n != null && n >= 0 && n <= 100;
}

bool _isBand(Object? v) => v is String && _bandPattern.hasMatch(v);
bool _isDepth(Object? v) => walletCheckDepths.contains(v);
bool _isChain(Object? v) => walletCheckChains.contains(v);
bool _nullOr(Object? v, bool Function(Object?) test) => v == null || test(v);

/// The quote request's four parameters.
typedef WalletCheckAsk = ({
  String depth,
  String size,
  bool multisig,
  bool premium,
});

/// Parses a quote answer, refusing anything that does not price what was
/// asked.
WalletCheckQuote parseQuote(Object? body, WalletCheckAsk asked) {
  if (body is! Map) throw _malformed('the quote');
  final b = body;
  final keys = b['priceKeys'];
  final breakdown = b['breakdown'];
  final price = _safeInt(b['price']);
  final cap = _safeInt(b['cap']);
  var ok =
      b['depth'] == asked.depth &&
      b['size'] == asked.size &&
      b['multisig'] == asked.multisig &&
      b['premium'] == asked.premium &&
      b['service'] == 'check' &&
      keys is List &&
      keys.isNotEmpty &&
      keys.length <= 8 &&
      keys.every((k) => k is String && _priceKey.hasMatch(k)) &&
      breakdown is List &&
      breakdown.length == keys.length;
  if (ok) {
    var sum = 0;
    for (var i = 0; i < breakdown.length; i++) {
      final x = breakdown[i];
      if (x is! Map || x['key'] != keys[i] || !_isCount(x['credits'])) {
        ok = false;
        break;
      }
      sum += _safeInt(x['credits'])!;
    }
    ok =
        ok &&
        price != null &&
        price >= 1 &&
        sum == price &&
        cap != null &&
        cap >= 0 &&
        price <= cap &&
        b['ref'] is String &&
        _refPattern.hasMatch(b['ref'] as String) &&
        _isMs(b['notAfter']) &&
        _isMs(b['holdMs']) &&
        _nullOr(b['freeEligible'], (v) => v is bool) &&
        _nullOr(b['freeReason'], (v) => _isStr(v, 32)) &&
        _nullOr(b['freeNextAt'], _isMs) &&
        _isStr(b['disclaimer']) &&
        (b['disclaimer'] as String).isNotEmpty;
  }
  if (!ok) throw _malformed('the quote');
  final ref = parseCheckRef(b['ref'] as String);
  // The ref must price what the quote says it prices.
  if (ref == null ||
      ref.depth != asked.depth ||
      ref.size != asked.size ||
      ref.multisig != asked.multisig ||
      ref.premium != asked.premium) {
    throw _malformed('the quote');
  }
  final priceKeys = [for (final k in keys as List) k as String];
  if (asked.depth == 'basic' &&
      (priceKeys.length != 1 || priceKeys.first != 'check.basic')) {
    throw _malformed('the quote');
  }
  if (asked.depth == 'deep' &&
      priceKeys.first != 'check.deep.${asked.size[0]}') {
    throw _malformed('the quote');
  }
  return WalletCheckQuote(
    depth: asked.depth,
    size: asked.size,
    multisig: asked.multisig,
    premium: asked.premium,
    priceKeys: priceKeys,
    breakdown: [
      for (final x in breakdown as List)
        (key: (x as Map)['key'] as String, credits: _safeInt(x['credits'])!),
    ],
    price: price!,
    cap: cap!,
    ref: b['ref'] as String,
    notAfter: _safeInt(b['notAfter'])!,
    holdMs: _safeInt(b['holdMs'])!,
    freeEligible: b['freeEligible'] as bool?,
    freeReason: b['freeReason'] as String?,
    freeNextAt: _safeInt(b['freeNextAt']),
    disclaimer: b['disclaimer'] as String,
  );
}

bool _isReport(Object? r) {
  if (r is! Map) return false;
  final s = r['score'];
  final w = r['writer'];
  final v = r['verification'];
  return r['v'] == 1 &&
      _isChain(r['chain']) &&
      isTronAddress(r['address']) &&
      _isDepth(r['depth']) &&
      _isMs(r['generatedAt']) &&
      _isCount(r['engineVersion']) &&
      s is Map &&
      _nullOr(s['value'], _isScore) &&
      (s['band'] == null || (s['band'] is Map && _isBand(s['band']['id']))) &&
      s['signals'] is List &&
      s['top3'] is List &&
      w is Map &&
      w['walletType'] is Map &&
      _isStr(w['headline'], 400) &&
      w['facts'] is List &&
      w['patterns'] is List &&
      w['changes'] is List &&
      w['caveats'] is List &&
      v is Map &&
      _isCount(v['spotChecks']) &&
      _isCount(v['passed']) &&
      v['verified'] is bool &&
      _isStr(r['disclaimer']) &&
      (r['disclaimer'] as String).isNotEmpty;
}

/// Parses a check answer (POST /api/check, GET /api/check/report/:id).
/// [address] pins which address the report must be about.
WalletCheckResult parseResult(
  Object? body, {
  String? address,
  String? ref,
  bool owner = false,
}) {
  WalletCheckUnavailableError bad() => _malformed('the check', ref);
  if (body is! Map) throw bad();
  final b = body;
  final ok =
      b['id'] is String &&
      _hex32.hasMatch(b['id'] as String) &&
      _isReport(b['report']) &&
      _nullOr(b['score'], _isScore) &&
      _nullOr(b['band'], _isBand) &&
      b['cached'] is bool &&
      b['older'] is bool &&
      _nullOr(b['checkedAt'], _isMs) &&
      _isDepth(b['depth']) &&
      _isDepth(b['requestedDepth']) &&
      _isCount(b['price']) &&
      b['charged'] is bool &&
      b['free'] is bool &&
      b['chargePending'] is bool &&
      b['verified'] is bool &&
      (!b.containsKey('verificationNote') ||
          _isStr(b['verificationNote'], 400)) &&
      b.containsKey('share') &&
      b['share'] == null &&
      _isStr(b['disclaimer']) &&
      (b['disclaimer'] as String).isNotEmpty &&
      (!owner || b['shared'] is bool);
  if (!ok) throw bad();
  final report = (b['report'] as Map).cast<String, dynamic>();
  final reportScore = report['score'] as Map;
  final reportBand = reportScore['band'] is Map
      ? (reportScore['band'] as Map)['id']
      : null;
  // The answer must agree with itself.
  if (_safeInt(reportScore['value']) != _safeInt(b['score']) ||
      reportBand != b['band'] ||
      report['depth'] != b['depth']) {
    throw bad();
  }
  if (address != null && address.isNotEmpty && report['address'] != address) {
    throw bad();
  }
  final price = _safeInt(b['price'])!;
  if ((b['free'] == true && price != 0) ||
      (b['charged'] == true && b['free'] == true)) {
    throw bad();
  }
  return WalletCheckResult(
    id: b['id'] as String,
    report: report,
    score: _safeInt(b['score']),
    band: b['band'] as String?,
    cached: b['cached'] as bool,
    older: b['older'] as bool,
    checkedAt: _safeInt(b['checkedAt']),
    depth: b['depth'] as String,
    requestedDepth: b['requestedDepth'] as String,
    price: price,
    charged: b['charged'] as bool,
    free: b['free'] as bool,
    chargePending: b['chargePending'] as bool,
    verified: b['verified'] as bool,
    verificationNote: b['verificationNote'] is String
        ? b['verificationNote'] as String
        : null,
    disclaimer: b['disclaimer'] as String,
    ref: ref != null && ref.isNotEmpty ? ref : null,
    shared: owner ? b['shared'] as bool : null,
  );
}

/// Parses one page of "my checks", at most [limit] items.
WalletCheckPage parsePage(Object? body, int limit) {
  if (body is! Map || body['items'] is! List) throw _malformed('the list');
  final rows = body['items'] as List;
  if (rows.length > limit) throw _malformed('the list');
  final next = body['nextCursor'];
  if (!_nullOr(next, (v) => v is String && _cursorPattern.hasMatch(v))) {
    throw _malformed('the list');
  }
  final items = <WalletCheckSummary>[];
  for (final it in rows) {
    final ok =
        it is Map &&
        it['id'] is String &&
        _hex32.hasMatch(it['id'] as String) &&
        _isChain(it['chain']) &&
        isTronAddress(it['address']) &&
        _isDepth(it['depth']) &&
        _isDepth(it['requestedDepth']) &&
        _nullOr(it['score'], _isScore) &&
        _nullOr(it['band'], _isBand) &&
        _isCount(it['credits']) &&
        it['free'] is bool &&
        it['cached'] is bool &&
        it['shared'] is bool &&
        (it['status'] == 'charged' ||
            it['status'] == 'free' ||
            it['status'] == 'charge_pending') &&
        _nullOr(it['checkedAt'], _isMs) &&
        _isMs(it['createdAt']);
    if (!ok) throw _malformed('the list');
    items.add(
      WalletCheckSummary(
        id: it['id'] as String,
        chain: it['chain'] as String,
        address: it['address'] as String,
        depth: it['depth'] as String,
        requestedDepth: it['requestedDepth'] as String,
        score: _safeInt(it['score']),
        band: it['band'] as String?,
        credits: _safeInt(it['credits'])!,
        free: it['free'] as bool,
        cached: it['cached'] as bool,
        shared: it['shared'] as bool,
        status: it['status'] as String,
        checkedAt: _safeInt(it['checkedAt']),
        createdAt: _safeInt(it['createdAt'])!,
      ),
    );
  }
  return WalletCheckPage(items: items, nextCursor: next as String?);
}

/// Parses a share answer for check [id].
WalletCheckShare parseShare(Object? body, String id) {
  final ok =
      body is Map &&
      body['id'] == id &&
      body['token'] is String &&
      RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(body['token'] as String) &&
      _isStr(body['url'], 512) &&
      RegExp(r'^https?://').hasMatch(body['url'] as String) &&
      _isMs(body['sharedAt']);
  if (!ok) throw _malformed('the share link');
  return WalletCheckShare(
    id: id,
    token: body['token'] as String,
    url: body['url'] as String,
    sharedAt: _safeInt(body['sharedAt'])!,
  );
}

/// What a backend-issued ref prices, read from its public part
/// (`c1.<code>.<notAfter base36>.<nonce>.<mac>`), or null.
({String depth, String size, bool multisig, bool premium, int notAfter})?
parseCheckRef(String ref) {
  final m = _refPattern.firstMatch(ref);
  if (m == null) return null;
  final notAfter = BigInt.tryParse(m.group(5)!, radix: 36);
  if (notAfter == null || notAfter > BigInt.from(_maxSafeInteger)) {
    return null;
  }
  return (
    depth: m.group(1) == 'b' ? 'basic' : 'deep',
    size: const {'s': 'small', 'm': 'medium', 'l': 'large'}[m.group(2)]!,
    multisig: m.group(3) == '1',
    premium: m.group(4) == '1',
    notAfter: notAfter.toInt(),
  );
}

/// A Deep dive's price size for the transfers the read found.
String walletCheckSize(Map<String, Object?> upload) {
  final n = (upload['transfers'] as List).length;
  return n <= 1000
      ? 'small'
      : n <= 5000
      ? 'medium'
      : 'large';
}

// ---- addresses -------------------------------------------------------------

/// True for a well-formed TRON base58check address (`T...`, 34 characters,
/// version byte 0x41, valid checksum).
bool isTronAddress(Object? address) {
  if (address is! String || address.length != 34 || address[0] != 'T') {
    return false;
  }
  try {
    final payload = base58checkDecode(address);
    return payload.length == 21 && payload[0] == 0x41;
  } on VarnirError {
    return false;
  }
}

const String _b58 =
    '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

/// "41..." hex (42 characters) to base58check. Throws on malformed hex.
String tronHexToBase58(String hex) {
  if (!RegExp(r'^41[0-9a-fA-F]{40}$').hasMatch(hex)) {
    throw const FormatException('not a TRON hex address');
  }
  final lower = hex.toLowerCase();
  final payload = [
    for (var i = 0; i < lower.length; i += 2)
      int.parse(lower.substring(i, i + 2), radix: 16),
  ];
  final check = crypto.sha256
      .convert(crypto.sha256.convert(payload).bytes)
      .bytes
      .sublist(0, 4);
  final bytes = [...payload, ...check];
  var n = BigInt.zero;
  for (final b in bytes) {
    n = (n << 8) | BigInt.from(b);
  }
  final out = StringBuffer();
  final fiftyEight = BigInt.from(58);
  final digits = <String>[];
  while (n > BigInt.zero) {
    digits.add(_b58[(n % fiftyEight).toInt()]);
    n = n ~/ fiftyEight;
  }
  for (final b in bytes) {
    if (b != 0) break;
    out.write('1');
  }
  out.writeAll(digits.reversed);
  return out.toString();
}

/// True when the account has more than one key on its owner or any active
/// permission (the Deep dive signer add-on applies).
bool isMultiKeyAccount(Map account) {
  final owner = account['owner'];
  if (owner is Map && (owner['keys'] as List).length > 1) return true;
  final active = account['active'] as List;
  return active.any((p) => ((p as Map)['keys'] as List).length > 1);
}

// ---- the chain reader ------------------------------------------------------

const int _day = 86400000;
const int _scoreWindowMs = 30 * _day;

class _OutOfTime implements Exception {}

String? _toTron(Object? v) {
  if (v is! String) return null;
  if (isTronAddress(v)) return v;
  if (RegExp(r'^41[0-9a-fA-F]{40}$').hasMatch(v)) return tronHexToBase58(v);
  return null;
}

String? _digits(Object? v) {
  final n = _safeInt(v);
  if (v is num && n != null && n >= 0) return '$n';
  if (v is String && RegExp(r'^(0|[1-9][0-9]{0,39})$').hasMatch(v)) return v;
  return null;
}

/// Reads [address]'s history for a [depth] check from TronGrid and returns
/// the upload POST /api/check takes, field for field the reference's.
/// Throws only when the account itself cannot be read; a time budget (20 s
/// Basic, 60 s Deep) returns what was read, flagged `partial`.
Future<Map<String, Object?>> fetchTronUpload(
  String address,
  String depth, {
  required WalletCheckFetch fetch,
  required int Function() now,
  required Future<void> Function(Duration) sleep,
  String chain = 'tron',
  WalletCheckFetchOptions options = const WalletCheckFetchOptions(),
  void Function(String phase, int requests, int page)? onProgress,
  WalletCheckCancellation? cancellation,
}) async {
  if (!isTronAddress(address)) {
    throw const FormatException('Not a TRON address.');
  }
  final opt = options;
  final base = trongridBase[chain]!;
  final usdt = walletCheckUsdt[chain]!;
  final started = now();
  final deadline = started + opt.budgetMs[depth]!;
  final to = started;
  final from = to - opt.windowDays[depth]! * _day;
  final starts = <int>[];
  var requests = 0;
  num rate = math.min(opt.startRps, opt.maxRps);
  var partial = false;
  var truncated = false;

  void checkCancel() {
    if (cancellation?.isCancelled ?? false) throw const WalletCheckCancelled();
  }

  Future<void> pace() async {
    for (;;) {
      checkCancel();
      final t = now();
      if (t >= deadline) throw _OutOfTime();
      final recent = [
        for (final s in starts)
          if (s > t - 1000 - opt.rpsMarginMs) s,
      ];
      final last = starts.isEmpty ? null : starts.last;
      final gap = 1000 / rate + opt.rpsMarginMs;
      final waitWindow = recent.length < opt.maxRps
          ? 0
          : recent[recent.length - opt.maxRps] + 1000 + opt.rpsMarginMs - t;
      final num waitGap = last == null ? 0 : last + gap - t;
      final wait = math.max(waitWindow, waitGap);
      if (wait <= 0) {
        starts.add(t);
        return;
      }
      if (t + wait >= deadline) throw _OutOfTime();
      await sleep(Duration(milliseconds: math.max(1, wait.ceil())));
    }
  }

  Future<Map?> get(String url, String phase, int page) async {
    for (var attempt = 0; ; attempt++) {
      await pace();
      var status = 0;
      Object? body;
      try {
        final res = await fetch(url);
        status = res.status;
        if (status >= 200 && status < 300) body = res.body;
      } on WalletCheckCancelled {
        rethrow;
      } catch (_) {
        status = 0; // a network error: retried
      }
      requests += 1;
      onProgress?.call(phase, requests, page);
      checkCancel();
      if (status >= 200 && status < 300) return body is Map ? body : null;
      if (status == 429 || status == 403) {
        rate = math.max(opt.minRps, rate / 2);
      }
      final retryable =
          status == 0 || status == 429 || status == 403 || status >= 500;
      if (!retryable || attempt >= opt.maxRetries) return null;
      final wait = opt.backoffMs * math.pow(2, attempt).toInt();
      if (now() + wait >= deadline) throw _OutOfTime();
      await sleep(Duration(milliseconds: wait));
    }
  }

  bool sameHost(Object? next) {
    if (next is! String) return false;
    try {
      final a = Uri.parse(next);
      final b = Uri.parse(base);
      return a.hasScheme && a.origin == b.origin;
    } catch (_) {
      return false;
    }
  }

  // 1. The account. Without it nothing can be said, so failure is an error.
  Map? accountBody;
  try {
    accountBody = await get('$base/v1/accounts/$address', 'account', 1);
  } on _OutOfTime {
    throw StateError("Couldn't read the account in time.");
  }
  if (accountBody == null || accountBody['data'] is! List) {
    throw StateError("Couldn't read the account from TronGrid.");
  }
  final data = accountBody['data'] as List;
  final account = _normaliseAccount(
    data.isEmpty ? null : data.first,
    address,
    usdt,
  );

  final transfers = <Map<String, Object?>>[];
  final outgoing = <Map<String, Object?>>[];
  final counterparties = <String, Object?>{};

  try {
    // 2. USDT transfers in the window, newest first.
    String? url =
        '$base/v1/accounts/$address/transactions/trc20?limit=${opt.pageSize}&contract_address=$usdt&min_timestamp=$from';
    final seen = <String>{};
    for (var page = 1; url != null; page++) {
      if (page > opt.pages[depth]!.transfers) {
        truncated = true;
        break;
      }
      final body = await get(url, 'transfers', page);
      if (body == null || body['data'] is! List) {
        partial = true;
        break;
      }
      for (final row in body['data'] as List) {
        final t = _normaliseTransfer(row, address, from, to);
        if (t == null) continue;
        final key =
            '${t['txid']}|${t['token']}|${t['from']}|${t['to']}|${t['amount']}';
        if (!seen.add(key)) continue;
        transfers.add(t);
      }
      final next = _nextLink(body);
      if (next == _noNext) {
        url = null;
      } else if (sameHost(next)) {
        url = next as String;
      } else {
        partial = true;
        url = null;
      }
    }

    // 3. Lifetime fact: the newest USDT transfer before the window.
    final before = await get(
      '$base/v1/accounts/$address/transactions/trc20?limit=1&contract_address=$usdt&max_timestamp=${from - 1}',
      'before-window',
      1,
    );
    if (before != null && before['data'] is List) {
      final rows = before['data'] as List;
      final ts = rows.isNotEmpty && rows.first is Map
          ? _safeInt((rows.first as Map)['block_timestamp'])
          : null;
      account['last_before_window'] = ts != null && ts < from ? ts : null;
    } else {
      partial = true;
    }

    // 4. Native transactions sent by the address.
    url =
        '$base/v1/accounts/$address/transactions?only_from=true&limit=${opt.pageSize}&min_timestamp=$from';
    final seenTx = <String>{};
    for (var page = 1; url != null; page++) {
      if (page > opt.pages[depth]!.txs) {
        truncated = true;
        break;
      }
      final body = await get(url, 'txs', page);
      if (body == null || body['data'] is! List) {
        partial = true;
        break;
      }
      for (final row in body['data'] as List) {
        final t = _normaliseTx(row, address, from, to);
        if (t == null || !seenTx.add(t['txid'] as String)) continue;
        outgoing.add(t);
      }
      final next = _nextLink(body);
      if (next == _noNext) {
        url = null;
      } else if (sameHost(next)) {
        url = next as String;
      } else {
        partial = true;
        url = null;
      }
    }

    // 5. One level of counterparty accounts.
    _sortNewestFirst(transfers);
    for (final cp in _pickCounterparties(transfers, address, to, depth, opt)) {
      final body = await get('$base/v1/accounts/$cp', 'counterparties', 1);
      if (body == null || body['data'] is! List) {
        partial = true;
        continue;
      }
      final rows = body['data'] as List;
      final a = rows.isEmpty ? null : rows.first;
      final ct = a is Map ? _safeInt(a['create_time']) : null;
      counterparties[cp] = {
        'activated': a is Map,
        'create_time': ct != null && ct > 0 && ct <= to ? ct : null,
      };
    }
  } on _OutOfTime {
    partial = true;
  }

  _sortNewestFirst(transfers);
  _sortNewestFirst(outgoing);
  return {
    'v': 1,
    'chain': chain,
    'address': address,
    'depth': depth,
    'fetched_at': now(),
    'window': {'from': from, 'to': to},
    'account': account,
    'transfers': transfers,
    'outgoing_txs': outgoing,
    'counterparties': counterparties,
    'truncated': truncated,
    'partial': partial,
  };
}

const Object _noNext = Object();

/// `meta.links.next`, or [_noNext] when absent (undefined in the reference).
Object? _nextLink(Map body) {
  final meta = body['meta'];
  if (meta is! Map) return _noNext;
  final links = meta['links'];
  if (links is! Map || !links.containsKey('next')) return _noNext;
  return links['next'];
}

/// Newest first; stable, as Array.prototype.sort is.
void _sortNewestFirst(List<Map<String, Object?>> rows) {
  final indexed = [for (var i = 0; i < rows.length; i++) (i, rows[i])];
  indexed.sort((a, b) {
    final c = (b.$2['ts'] as int).compareTo(a.$2['ts'] as int);
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  for (var i = 0; i < rows.length; i++) {
    rows[i] = indexed[i].$2;
  }
}

int _cmpStr(String a, String b) => a.compareTo(b) < 0
    ? -1
    : a.compareTo(b) > 0
    ? 1
    : 0;

List<String> _topCounterparties(
  List<Map<String, Object?>> rows,
  String address,
  int n,
) {
  final counts = <String, int>{};
  for (final t in rows) {
    final cp = (t['from'] == address ? t['to'] : t['from']) as String;
    if (cp == address) continue;
    counts[cp] = (counts[cp] ?? 0) + 1;
  }
  final entries = counts.entries.toList()
    ..sort((a, b) {
      final c = b.value - a.value;
      return c != 0 ? c : _cmpStr(a.key, b.key);
    });
  return [for (final e in entries.take(n)) e.key];
}

List<String> _pickCounterparties(
  List<Map<String, Object?>> transfers,
  String address,
  int to,
  String depth,
  WalletCheckFetchOptions opt,
) {
  final sliceFrom = to - _scoreWindowMs;
  final out = _topCounterparties(
    [
      for (final t in transfers)
        if ((t['ts'] as int) >= sliceFrom) t,
    ],
    address,
    opt.sliceCounterparties,
  );
  if (depth == 'deep') {
    for (final cp in _topCounterparties(
      transfers,
      address,
      opt.counterparties['deep']!,
    )) {
      if (!out.contains(cp)) out.add(cp);
    }
  }
  final limit = math.max(opt.sliceCounterparties, opt.counterparties[depth]!);
  return out.length > limit ? out.sublist(0, limit) : out;
}

Map<String, Object?>? _normalisePermission(Object? v, int id) {
  if (v is! Map || v['keys'] is! List) return null;
  final keys = <Map<String, Object?>>[];
  for (final k in v['keys'] as List) {
    if (k is! Map) continue;
    final address = _toTron(k['address']);
    final weight = _safeInt(k['weight']);
    if (address == null || weight == null || weight < 1) continue;
    keys.add({'address': address, 'weight': weight});
  }
  final threshold = _safeInt(v['threshold']);
  final pid = _safeInt(v['id']);
  return keys.isEmpty
      ? null
      : {
          'id': pid ?? id,
          'threshold': threshold != null && threshold >= 1 ? threshold : 1,
          'keys': keys.length > 5 ? keys.sublist(0, 5) : keys,
        };
}

Map<String, Object?> _normaliseAccount(Object? a, String address, String usdt) {
  if (a is! Map) {
    return {
      'activated': false,
      'create_time': null,
      'balance_sun': '0',
      'usdt_balance': '0',
      'owner': null,
      'active': <Object?>[],
      'last_before_window': null,
    };
  }
  Map<String, Object?> self(int id) => {
    'id': id,
    'threshold': 1,
    'keys': [
      {'address': address, 'weight': 1},
    ],
  };
  final owner = _normalisePermission(a['owner_permission'], 0) ?? self(0);
  final active = <Map<String, Object?>>[];
  if (a['active_permission'] is List) {
    final list = a['active_permission'] as List;
    for (var i = 0; i < list.length; i++) {
      final p = _normalisePermission(list[i], 2 + i);
      if (p != null) active.add(p);
    }
  }
  var usdtBalance = '0';
  if (a['trc20'] is List) {
    for (final entry in a['trc20'] as List) {
      if (entry is Map && entry.containsKey(usdt)) {
        usdtBalance = _digits(entry[usdt]) ?? '0';
      }
    }
  }
  final ct = _safeInt(a['create_time']);
  return {
    'activated': true,
    'create_time': ct != null && ct > 0 ? ct : null,
    'balance_sun': _digits(a['balance']) ?? '0',
    'usdt_balance': usdtBalance,
    'owner': owner,
    'active': active.isEmpty
        ? [self(2)]
        : (active.length > 8 ? active.sublist(0, 8) : active),
    'last_before_window': null,
  };
}

final RegExp _txid = RegExp(r'^[0-9a-f]{64}$');

Map<String, Object?>? _normaliseTransfer(
  Object? row,
  String address,
  int from,
  int to,
) {
  if (row is! Map || row['type'] != 'Transfer') return null;
  final txid = row['transaction_id'] is String
      ? (row['transaction_id'] as String).toLowerCase()
      : '';
  final ts = _safeInt(row['block_timestamp']);
  final token = row['token_info'] is Map
      ? _toTron((row['token_info'] as Map)['address'])
      : null;
  final f = _toTron(row['from']);
  final t = _toTron(row['to']);
  final amount = _digits(row['value']);
  if (!_txid.hasMatch(txid) || ts == null || ts < from || ts > to) return null;
  if (token == null ||
      f == null ||
      t == null ||
      amount == null ||
      (f != address && t != address)) {
    return null;
  }
  return {
    'txid': txid,
    'ts': ts,
    'token': token,
    'from': f,
    'to': t,
    'amount': amount,
  };
}

Map<String, Object?>? _normaliseTx(
  Object? row,
  String address,
  int from,
  int to,
) {
  if (row is! Map || row['raw_data'] is! Map) return null;
  final contracts = (row['raw_data'] as Map)['contract'];
  if (contracts is! List) return null;
  final c = contracts.isEmpty ? null : contracts.first;
  if (c is! Map ||
      c['type'] is! String ||
      !RegExp(r'^[A-Za-z]{1,64}$').hasMatch(c['type'] as String)) {
    return null;
  }
  final type = c['type'] as String;
  final param = c['parameter'];
  final value = param is Map && param['value'] is Map
      ? param['value'] as Map
      : const {};
  final txid = row['txID'] is String
      ? (row['txID'] as String).toLowerCase()
      : '';
  final ts = _safeInt(row['block_timestamp']);
  if (!_txid.hasMatch(txid) || ts == null || ts < from || ts > to) return null;
  if (_toTron(value['owner_address']) != address) return null;
  final dest = type == 'TransferContract'
      ? _toTron(value['to_address'])
      : type == 'TriggerSmartContract'
      ? _toTron(value['contract_address'])
      : null;
  final signatures = <String>[];
  if (row['signature'] is List) {
    for (final s in row['signature'] as List) {
      if (s is String && RegExp(r'^[0-9a-fA-F]{130}$').hasMatch(s)) {
        signatures.add(s.toLowerCase());
      }
    }
  }
  final ret =
      row['ret'] is List &&
          (row['ret'] as List).isNotEmpty &&
          (row['ret'] as List).first is Map
      ? ((row['ret'] as List).first as Map)['contractRet']
      : null;
  return {
    'txid': txid,
    'ts': ts,
    'type': type,
    'from': address,
    'to': dest,
    'amount_sun': type == 'TransferContract' ? _digits(value['amount']) : null,
    'ok': ret == 'SUCCESS',
    'signatures': signatures.length > 5 ? signatures.sublist(0, 5) : signatures,
  };
}

// ---- the flow --------------------------------------------------------------

/// One answer from the check API.
typedef WalletCheckApiAnswer = ({int status, Object? body, int? retryAfterMs});

/// What the flow needs from the client: kept narrow so the client keeps its
/// keys. Checks are owner-only, so every request is signed with the
/// identity's own onboarding key.
class WalletCheckContext {
  WalletCheckContext({
    required this.identity,
    required this.request,
    required this.submitHold,
    required this.retryDelay,
  });

  final String identity;

  /// One signed call to the check API, signed over `"<METHOD> <path>"` with
  /// [bodyText]. Throws on a network failure only.
  final Future<WalletCheckApiAnswer> Function(
    String method,
    String path, {
    String? bodyText,
  })
  request;

  /// Signs and submits Varnir.Plans holdService; resolves with the umid,
  /// throws the ledger's refusal.
  final Future<String> Function(Map<String, Object?> owner) submitHold;

  /// Waits between "hold placed" and "backend sees it" retries.
  final Duration retryDelay;
}

Future<WalletCheckApiAnswer> _checkApi(
  WalletCheckContext ctx,
  String method,
  String path, {
  String? bodyText,
  String? ref,
  WalletCheckCancellation? cancellation,
}) async {
  try {
    final call = ctx.request(method, path, bodyText: bodyText);
    if (cancellation == null) return await call;
    return await Future.any([
      call,
      cancellation._whenCancelled.then<WalletCheckApiAnswer>(
        (_) => throw WalletCheckCancelled(ref),
      ),
    ]);
  } on WalletCheckCancelled {
    throw WalletCheckCancelled(ref);
  } on VarnirError {
    rethrow;
  } catch (e) {
    throw WalletCheckUnavailableError(
      "Couldn't reach the check service: $e",
      serverCode: 'network',
      ref: ref,
    );
  }
}

/// URLSearchParams' serialisation (application/x-www-form-urlencoded).
String formEncode(List<(String, String)> pairs) {
  String enc(String s) {
    final out = StringBuffer();
    for (final byte in utf8.encode(s)) {
      final c = String.fromCharCode(byte);
      if (byte == 0x20) {
        out.write('+');
      } else if (byte < 0x80 && RegExp(r'[A-Za-z0-9*\-._]').hasMatch(c)) {
        out.write(c);
      } else {
        out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return out.toString();
  }

  return pairs.map((p) => '${enc(p.$1)}=${enc(p.$2)}').join('&');
}

List<(String, String)> _parseQuery(String query) {
  if (query.isEmpty) return [];
  return [
    for (final part in query.split('&'))
      if (part.isNotEmpty)
        () {
          final i = part.indexOf('=');
          final k = i < 0 ? part : part.substring(0, i);
          final v = i < 0 ? '' : part.substring(i + 1);
          return (Uri.decodeQueryComponent(k), Uri.decodeQueryComponent(v));
        }(),
  ];
}

/// URLSearchParams.set: replace the first, drop the rest, or append.
void _setParam(List<(String, String)> q, String key, String value) {
  final i = q.indexWhere((p) => p.$1 == key);
  if (i < 0) {
    q.add((key, value));
    return;
  }
  q[i] = (key, value);
  for (var j = q.length - 1; j > i; j--) {
    if (q[j].$1 == key) q.removeAt(j);
  }
}

/// Quotes a check without reading the chain or holding anything.
Future<WalletCheckQuote> quoteWalletCheck(
  WalletCheckContext ctx, {
  String depth = 'basic',
  String size = 'small',
  bool multisig = false,
  bool premium = false,
  WalletCheckCancellation? cancellation,
}) async {
  if (!_isDepth(depth)) {
    throw validationError("depth must be 'basic' or 'deep'.");
  }
  if (!walletCheckSizes.contains(size)) {
    throw validationError("size must be 'small', 'medium' or 'large'.");
  }
  if (depth == 'basic' && (multisig || premium || size != 'small')) {
    throw validationError(
      'Size, signer recovery and the premium model are Deep dive options.',
    );
  }
  final q = <(String, String)>[('depth', depth)];
  if (depth == 'deep') {
    q
      ..add(('size', size))
      ..add(('multisig', multisig ? '1' : '0'))
      ..add(('premium', premium ? '1' : '0'));
  }
  q.add(('identity', ctx.identity));
  final answer = await _checkApi(
    ctx,
    'GET',
    '/api/check/quote?${formEncode(q)}',
    cancellation: cancellation,
  );
  if (answer.status != 200) {
    throw walletCheckFailure(
      answer.status,
      answer.body,
      retryAfterMs: answer.retryAfterMs,
    );
  }
  return parseQuote(answer.body, (
    depth: depth,
    size: size,
    multisig: multisig,
    premium: premium,
  ));
}

/// Wraps the TronGrid fetch: on a 429/403 or a network error from TronGrid,
/// this and every later read go through the backend's signed proxy
/// (`GET /api/check/chain/...`), whose next-page links are turned back into
/// TronGrid ones so the reader's same-host rule still holds.
WalletCheckFetch withProxyFallback(
  WalletCheckContext ctx,
  WalletCheckFetch direct,
  String chain,
) {
  final base = trongridBase[chain]!;
  var viaProxy = false;
  Future<({int status, Object? body})> proxy(String url) async {
    final u = Uri.parse(url);
    final q = _parseQuery(u.query);
    _setParam(q, 'identity', ctx.identity);
    if (chain != 'tron') _setParam(q, 'chain', chain);
    final path = '/api/check/chain${u.path}?${formEncode(q)}';
    final res = await ctx.request('GET', path);
    if (res.status < 200 || res.status >= 300) {
      return (status: res.status, body: null);
    }
    final body = res.body;
    if (body is Map &&
        body['meta'] is Map &&
        (body['meta'] as Map)['links'] is Map &&
        ((body['meta'] as Map)['links'] as Map)['next'] is String) {
      final links = (body['meta'] as Map)['links'] as Map;
      try {
        final n = Uri.parse(links['next'] as String);
        if (!n.hasScheme) throw const FormatException('relative');
        const prefix = '/api/check/chain/';
        if (n.path.startsWith(prefix)) {
          final nq = _parseQuery(n.query)
            ..removeWhere((p) => p.$1 == 'chain' || p.$1 == 'identity');
          final search = nq.isEmpty ? '' : '?${formEncode(nq)}';
          links['next'] = '$base/${n.path.substring(prefix.length)}$search';
        } else {
          links.remove('next');
        }
      } catch (_) {
        links.remove('next');
      }
    }
    return (status: res.status, body: body);
  }

  return (url) async {
    if (!viaProxy) {
      try {
        final res = await direct(url);
        if (res.status != 429 && res.status != 403) return res;
      } on WalletCheckCancelled {
        rethrow;
      } catch (_) {
        // A network error from TronGrid: the proxy from here on.
      }
      viaProxy = true;
    }
    return proxy(url);
  };
}

void _validate(CheckWalletOptions opts) {
  Never fail(String m) => throw validationError('checkWallet: $m');
  if (!isTronAddress(opts.address)) {
    fail('address must be a TRON address (base58check, starts with T).');
  }
  if (opts.chain != null && !_isChain(opts.chain)) {
    fail("chain must be 'tron' or 'tron-nile'.");
  }
  if (opts.depth != null && !_isDepth(opts.depth)) {
    fail("depth must be 'basic' or 'deep'.");
  }
  if (opts.maxPrice != null &&
      !(opts.maxPrice! >= 1 && opts.maxPrice! <= _maxSafeInteger)) {
    fail('maxPrice must be a whole number of credits, 1 or more.');
  }
  if (opts.ref != null) {
    final r = parseCheckRef(opts.ref!);
    if (r == null) {
      fail('ref must be the ref of an earlier check (err.ref or result.ref).');
    }
    if (opts.depth != null && r.depth != opts.depth) {
      fail('ref was quoted for a ${r.depth} check, not ${opts.depth}.');
    }
    if (opts.premium != null && r.premium != opts.premium) {
      fail('ref was quoted with a different premium option.');
    }
  }
  if (opts.premium == true && (opts.depth ?? 'basic') != 'deep') {
    fail('premium is a Deep dive option.');
  }
}

/// The whole wallet check; see this file's top comment.
Future<WalletCheckResult> runWalletCheck(
  WalletCheckContext ctx,
  CheckWalletOptions opts, {
  required WalletCheckFetch defaultFetch,
}) async {
  _validate(opts);
  final cancellation = opts.cancellation;
  final maxPrice = opts.maxPrice;
  final chain = opts.chain ?? 'tron';
  final fromRef = opts.ref != null ? parseCheckRef(opts.ref!) : null;
  final depth = fromRef?.depth ?? opts.depth ?? 'basic';
  final premium = fromRef?.premium ?? opts.premium ?? false;
  void progress(CheckWalletProgress p) => opts.onProgress?.call(p);
  void checkCancel([String? ref]) {
    if (cancellation?.isCancelled ?? false) throw WalletCheckCancelled(ref);
  }

  checkCancel();
  void guard(int price, [String? ref]) {
    if (maxPrice != null && price > maxPrice) {
      throw PriceTooHighError(price, maxPrice, ref: ref);
    }
  }

  // 1. Quote. A retry prices its own ref's request; a new Deep dive guesses
  //    small and single-key first, so an obviously too expensive check is
  //    refused before the chain is read.
  progress(const CheckWalletProgress('quote'));
  var quote = await quoteWalletCheck(
    ctx,
    depth: fromRef?.depth ?? depth,
    size: fromRef?.size ?? 'small',
    multisig: fromRef?.multisig ?? false,
    premium: fromRef?.premium ?? premium,
    cancellation: cancellation,
  );
  if (fromRef == null && quote.freeEligible != true) guard(quote.price);
  checkCancel();

  // 2. Read the chain from this host.
  final Map<String, Object?> upload;
  try {
    upload = await fetchTronUpload(
      opts.address,
      depth,
      fetch: withProxyFallback(ctx, opts.fetch ?? defaultFetch, chain),
      now: opts.now ?? () => DateTime.now().millisecondsSinceEpoch,
      sleep: (d) => _cancellableSleep(opts.sleep, d, cancellation),
      chain: chain,
      options: opts.fetchOptions ?? const WalletCheckFetchOptions(),
      cancellation: cancellation,
      onProgress: (phase, requests, page) => progress(
        CheckWalletProgress(
          'read',
          phase: phase,
          requests: requests,
          page: page,
        ),
      ),
    );
  } on WalletCheckCancelled {
    throw WalletCheckCancelled(opts.ref);
  } catch (e) {
    throw WalletCheckUnavailableError(
      e is StateError
          ? e.message
          : e is FormatException
          ? e.message
          : "Couldn't read the chain.",
      serverCode: 'chain_read',
      ref: opts.ref,
    );
  }
  checkCancel(opts.ref);

  // 3. A new Deep dive is priced by what the read found.
  if (fromRef == null && depth == 'deep') {
    final size = walletCheckSize(upload);
    final multisig = isMultiKeyAccount(upload['account'] as Map);
    if (size != quote.size || multisig != quote.multisig) {
      quote = await quoteWalletCheck(
        ctx,
        depth: depth,
        size: size,
        multisig: multisig,
        premium: premium,
        cancellation: cancellation,
      );
    }
  }
  final ref = opts.ref ?? quote.ref;
  final notAfter = fromRef?.notAfter ?? quote.notAfter;

  var held = false;
  Future<void> hold() async {
    guard(quote.price, ref);
    checkCancel(ref);
    progress(CheckWalletProgress('hold', ref: ref, credits: quote.price));
    try {
      await ctx.submitHold({
        'service': 'check',
        'priceKeys': quote.priceKeys,
        'credits': quote.price,
        'ref': ref,
        'notAfter': notAfter,
      });
    } catch (e) {
      // A retry whose ref was already captured or released: the run's stored
      // answer (or its refusal) is the backend's to give.
      final settled =
          fromRef != null &&
          e is VarnirError &&
          RegExp(
            'was already settled',
            caseSensitive: false,
          ).hasMatch(e.message);
      if (!settled) throw holdFailure(e, ref);
    }
    held = true;
  }

  // 4. The hold (skipped while free; a retry posts first and holds only if
  //    it must).
  if (fromRef == null && quote.freeEligible != true) await hold();

  // 5. Run. A missing hold is placed once; a just-placed hold may take a
  //    moment to be visible to the backend's ledger read.
  final bodyText = jsonEncode({
    'owner': ctx.identity,
    'depth': depth,
    'ref': ref,
    'upload': upload,
    'refresh': ?opts.refresh,
  });
  for (var attempt = 0; ; attempt++) {
    checkCancel(ref);
    progress(CheckWalletProgress('check', ref: ref));
    final answer = await _checkApi(
      ctx,
      'POST',
      '/api/check',
      bodyText: bodyText,
      ref: ref,
      cancellation: cancellation,
    );
    if (answer.status == 200 || answer.status == 202) {
      final result = parseResult(answer.body, address: opts.address, ref: ref);
      if (answer.status == 202 || result.chargePending) {
        throw ChargePendingError(result, status: answer.status, ref: ref);
      }
      return result;
    }
    final body = answer.body;
    final missing =
        answer.status == 409 && body is Map && body['error'] == 'hold_missing';
    if (missing && !held) {
      await hold();
      continue;
    }
    if (missing && attempt < 3) {
      await _cancellableSleep(
        opts.sleep,
        ctx.retryDelay * (attempt + 1),
        cancellation,
        ref,
      );
      continue;
    }
    throw walletCheckFailure(
      answer.status,
      body,
      ref: ref,
      retryAfterMs: answer.retryAfterMs,
    );
  }
}

Future<void> _cancellableSleep(
  Future<void> Function(Duration)? sleep,
  Duration d,
  WalletCheckCancellation? cancellation, [
  String? ref,
]) async {
  final wait = (sleep ?? Future<void>.delayed)(d);
  if (cancellation == null) return wait;
  if (cancellation.isCancelled) throw WalletCheckCancelled(ref);
  await Future.any([
    wait,
    cancellation._whenCancelled.then<void>(
      (_) => throw WalletCheckCancelled(ref),
    ),
  ]);
}

/// "My checks", newest first.
Future<WalletCheckPage> listWalletChecks(
  WalletCheckContext ctx, {
  int limit = 20,
  String? cursor,
}) async {
  if (limit < 1 || limit > 50) {
    throw validationError('listWalletChecks: limit must be 1 to 50.');
  }
  if (cursor != null && !_cursorPattern.hasMatch(cursor)) {
    throw validationError(
      'listWalletChecks: cursor must be a nextCursor from an earlier page.',
    );
  }
  final q = <(String, String)>[('identity', ctx.identity), ('limit', '$limit')];
  if (cursor != null && cursor.isNotEmpty) q.add(('cursor', cursor));
  final answer = await _checkApi(
    ctx,
    'GET',
    '/api/check/reports?${formEncode(q)}',
  );
  if (answer.status != 200) {
    throw walletCheckFailure(
      answer.status,
      answer.body,
      retryAfterMs: answer.retryAfterMs,
    );
  }
  return parsePage(answer.body, limit);
}

void _requireId(String id, String method) {
  if (!_hex32.hasMatch(id)) {
    throw validationError('$method: id must be a check id (32 hex).');
  }
}

/// One of this identity's checks with its report, or null when there is
/// none.
Future<WalletCheckResult?> getWalletCheck(
  WalletCheckContext ctx,
  String id,
) async {
  _requireId(id, 'getWalletCheck');
  final q = formEncode([('identity', ctx.identity)]);
  final answer = await _checkApi(ctx, 'GET', '/api/check/report/$id?$q');
  if (answer.status == 404) return null;
  if (answer.status != 200) {
    throw walletCheckFailure(
      answer.status,
      answer.body,
      retryAfterMs: answer.retryAfterMs,
    );
  }
  final result = parseResult(answer.body, owner: true);
  if (result.id != id) throw _malformed('the check');
  return result;
}

/// Turns a check's share link on.
Future<WalletCheckShare> shareWalletCheck(
  WalletCheckContext ctx,
  String id,
) async {
  _requireId(id, 'shareWalletCheck');
  final answer = await _checkApi(
    ctx,
    'POST',
    '/api/check/report/$id/share',
    bodyText: jsonEncode({'owner': ctx.identity}),
  );
  if (answer.status != 200) {
    throw walletCheckFailure(
      answer.status,
      answer.body,
      retryAfterMs: answer.retryAfterMs,
    );
  }
  return parseShare(answer.body, id);
}

/// Turns a check's share link off.
Future<void> revokeWalletCheckShare(WalletCheckContext ctx, String id) async {
  _requireId(id, 'revokeWalletCheckShare');
  final q = formEncode([('identity', ctx.identity)]);
  final answer = await _checkApi(
    ctx,
    'DELETE',
    '/api/check/report/$id/share?$q',
  );
  if (answer.status != 200) {
    throw walletCheckFailure(
      answer.status,
      answer.body,
      retryAfterMs: answer.retryAfterMs,
    );
  }
  final b = answer.body;
  if (b is! Map || b['id'] != id || b['shared'] != false) {
    throw _malformed('the share change');
  }
}

/// Whether `plans` and `plansConfig` are both set (64 hex): checks can sign
/// their hold on this network.
bool plansConfigured(String? plans, String? plansConfig) =>
    plans != null &&
    _hex64.hasMatch(plans) &&
    plansConfig != null &&
    _hex64.hasMatch(plansConfig);
