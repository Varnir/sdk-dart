part of 'client.dart';

// Invoices ON THE LEDGER: createInvoice, cancelInvoice, registerInvoice.
//
// Ported from the Python reference (varnir/_commerce.py), the Go port (the
// most hardened) and the SDK ledger-invoices design, section 6b
// (retry safety) in particular. The behaviour, the error codes and the retry
// rules are the plan's; only the names are Dart's.
//
// Money is strings of smallest units and every comparison or increment is a
// BigInt: Dart's int is 64 bits and an invoice amount may have 30 digits.

/// What `createInvoice` does when the asked amount is already open on the
/// wallet.
enum AmountTakenMode {
  /// The default: decline. [VarnirError.nextFreeAmount] is the free one.
  /// Decision 2026-11-25 #4: declined, never adjusted.
  refuse,

  /// An explicit opt-in: use the next free amount and say so
  /// ([CreatedInvoice.amountAdjusted]); the payer pays the RETURNED amount.
  nextFree,
}

/// A cancelled invoice: its id and the cancel transaction.
class InvoiceCancel {
  const InvoiceCancel({required this.id, required this.umid});

  final String id;
  final String umid;
}

/// An invoice paid from a ledger balance ([VarnirLedgerInvoices.payInvoice]).
class InvoicePayment {
  const InvoicePayment({
    required this.invoiceId,
    required this.umid,
    this.hold,
    this.proposalId,
    this.serviceFee = '0',
    this.payerFee = '0',
    this.shardIds = const {},
  });

  final String invoiceId;

  /// The payment's transaction id. Null only when the ledger reported the
  /// co-sign threshold as a refusal (nothing moved; [held] is then true).
  final String? umid;

  /// Set when the new-recipient hold took the payment: debited and the invoice
  /// reserved, released or returned later (`hold.id` is what cancelHeldTransfer
  /// takes, `hold.until` when it ends by itself).
  final TransferHold? hold;

  /// Set when the payment was over a co-sign or treasury threshold: nothing
  /// moved, a proposal awaits its confirmers.
  final String? proposalId;

  /// About the most the invoice's tenancy takes from the amount (`s`, the
  /// invoice's snapshot terms; "0" for a hub or malformed invoice). The ledger
  /// takes the lower of the snapshot and the tenancy's current rule, so usually
  /// less. The merchant receives amount - s.
  final String serviceFee;

  /// The payer's own tenancy fee `t`, debited on top of the amount (the tag's
  /// maxFee; "0" for an untagged payer).
  final String payerFee;

  /// The tenancy shards the payment writes: `invoice` (the creator's) and
  /// `payer` (the member payer's own), when there are any.
  final Map<String, String> shardIds;

  /// True when the payment did not go through yet: a new-recipient [hold] or a
  /// co-sign proposal. False means the money moved.
  bool get held => hold != null || proposalId != null || umid == null;
}

/// How [VarnirLedgerInvoices.payInvoice] treats a payer that belongs to a
/// tenancy.
enum PayInvoiceAsMember {
  /// The default: a member pays tagged with its tenancy (decisions 2026-11-29).
  allow,

  /// For a surface that cannot name a tenancy or show a member's fee: a payer
  /// with a live membership record signs nothing and gets a plain refusal.
  refuse,
}

/// The scanner's answer to [VarnirLedgerInvoices.registerInvoice].
class RegisteredInvoice {
  const RegisteredInvoice({required this.id, required this.path});

  final String id;

  /// The hosted page's path on the API origin (`/pay/<id>`).
  final String path;
}

final RegExp _invoiceStreamId = RegExp(r'^[0-9a-f]{64}$');
final RegExp _invoiceTokenAddress = RegExp(
  r'^((0x)?[0-9a-fA-F]{20,}|T[1-9A-HJ-NP-Za-km-z]{33})$',
);
final RegExp _rawInvoiceAmount = RegExp(r'^[1-9][0-9]{0,29}$');

/// The scanner's refusals that only mean "not yet": it cannot see the new
/// invoice on its node, or the ledger could not be read just then, or a
/// just-claimed wallet is not in its wallet table yet, or the creating
/// transaction is not in its ledger read yet.
final RegExp _registerLag = RegExp(
  "may not have reached every node|could not be read just now|"
  "No such invoice on the ledger|is not one of this identity's wallets here|"
  'created that stream is not on the ledger',
  caseSensitive: false,
);

/// Varnir.Invoices' own refusals of THIS wallet (walletRefusal): another
/// wallet of the account may do.
final RegExp _invoiceWalletRefusal = RegExp(
  r'Invoices - (the wallet (is not a deposit wallet|is a signing record|was replaced|cannot take an invoice)|\$o\.wallet is not a wallet|Bitcoin invoices are not paid)',
);

/// The refusal KIND (anchored). Its number is never followed: one node wrote
/// it.
final RegExp _amountTakenKind = RegExp(r'Invoices - INVOICE_AMOUNT_TAKEN \d');

/// How long after a token's `$expire` a transaction that a node accepted may
/// still commit: the node's contract run timeout (20 minutes) plus 5 minutes
/// (the servers' environment variables GAS_MOVE_UNCONFIRMED_SUBMIT_MS,
/// the memory-tuning notes). Only after this and a clock-skew margin is
/// "no late commit can still appear under this token" definite.
const int _lateCommitWindowMs = 25 * 60 * 1000;
const int _clockSkewMarginMs = 60 * 1000;

/// The longest a retry token may lie ahead (it is the transaction's own
/// expiry).
const int _maxTokenAheadMs = 30 * 60 * 1000;

/// How many create transactions one call may sign for one wallet while it
/// follows the ledger's next-free-amount answers.
const int _invoiceCreateAttempts = 4;

/// The most a followed next-free amount may lie above the asked one: the
/// contract's open-entry bound (INVOICE_LIMIT_OPEN_BOUND = 50).
const int _nextFreeMaxSteps = 50;

/// How many times a registration the scanner refused only because it has not
/// seen the new invoice yet is retried. Mutable so tests can shorten the
/// delay; not exported.
int invoiceRegisterRetries = 8;
Duration invoiceRegisterRetryDelay = const Duration(milliseconds: 1500);

/// The backoff between reads of a wallet this call has just claimed:
/// AssignOwner returns when it commits, before every node has applied it.
/// Mutable so a test can zero it; not exported.
List<Duration> claimedWalletReadDelays = const [
  Duration(milliseconds: 250),
  Duration(milliseconds: 500),
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
];

/// The clock the invoice logic reads (ms since the epoch). Mutable so a test
/// can fix it; not exported.
int Function() invoiceNowMs = () => DateTime.now().millisecondsSinceEpoch;

/// Replaces the agreed node read behind the invoice reads (the ids asked, the
/// per-id result). A test hook, so a shared vector can give a read's exact
/// outcome; null (always, outside tests) reads the nodes.
Future<Map<String, NodeReadResult>> Function(List<String> ids)?
invoiceNodeReadOverride;

/// One stream's invoice read: the agreed [doc], or null with [absent] true
/// when the read nodes AGREE it does not exist, or null with [absent] false
/// when the read failed (an outage, never "not there").
class _InvoiceRead {
  const _InvoiceRead(this.doc, this.absent, this.why);

  final Map<String, dynamic>? doc;
  final bool absent;
  final String why;
}

/// A wallet an invoice may be paid to, its ledger state read lazily.
class _InvoiceCandidate {
  _InvoiceCandidate({
    required this.id,
    required this.address,
    required this.wallet,
    required this.chain,
    this.claimed = false,
  });

  final String id;

  /// The pay-to address: the gateway's until the ledger state has been read,
  /// the LEDGER's after.
  String address;
  VarnirWallet wallet;

  /// The chain alias the invoice is for.
  final String chain;

  /// This call has just claimed it; the ledger may not show it yet.
  final bool claimed;

  Map<String, dynamic>? state;
  bool loaded = false;

  /// Why the agreed ledger state does not bind this wallet to this identity
  /// and chain ('' when it does, or when the state is unreadable).
  String problem = '';

  /// The read failed (no agreeing nodes), as opposed to the nodes agreeing the
  /// wallet does not exist. An outage, not "unusable".
  bool unreadable = false;
  String why = '';
}

/// An invoice of this identity found on a wallet.
class _InvoiceHit {
  const _InvoiceHit(this.id, this.umid, this.amount);

  final String id;
  final String? umid;
  final String amount;
}

/// Either the created invoice, or a refusal another wallet could avoid.
class _CreateOn {
  const _CreateOn.created(CreatedInvoice this.created) : skip = null;
  const _CreateOn.skip(VarnirError this.skip) : created = null;

  final CreatedInvoice? created;
  final VarnirError? skip;
}

/// The tenancy a member-signed invoice belongs to, with the terms it carries.
class _InvoiceTenancy {
  const _InvoiceTenancy(this.id, this.version, this.shardId, this.fees);

  final String id;
  final int version;
  final String shardId;
  final Json fees;
}

/// What one createInvoice call has done so far.
class _InvoiceCall {
  /// The creator's tenancy (member-signed), or null for a hub invoice.
  _InvoiceTenancy? tenancy;

  /// Whether this call has signed a create yet: "nothing was signed" is true
  /// only while it has not.
  bool signedAny = false;
}

/// What a refusal may say about the signing: only what is true. [signed] is
/// whether this call signed a create (every one of them was then refused
/// cleanly, which commits nothing).
String _signedNote(bool signed) => signed
    ? 'Every create this call signed was refused, so nothing was committed.'
    : 'Nothing was signed.';

VarnirError _noUsableWallet({bool signed = false}) => validationError(
  'no usable wallet: claim one with createWallet() and pass walletId (a call '
  'with fixedExpireAt never claims a wallet, as the first call may have '
  'claimed one the wallet list does not show yet: its failure carried it as '
  'error.walletId). ${_signedNote(signed)}',
);

VarnirError _nextAmountTooLong({bool signed = false}) => validationError(
  'This amount is taken on the wallet and the next free amount would have '
  'more than 30 digits, which no invoice may have. ${_signedNote(signed)} Use '
  'another amount or wallet.',
);

/// The refuse-mode clash. The next free amount is set HERE, where the SDK
/// computed it from an agreed read: never parsed from node text.
VarnirError _amountTakenError(String amountRaw, String free) => VarnirError(
  VarnirErrorCode.contractRejected,
  'Invoices - INVOICE_AMOUNT_TAKEN $free: an open invoice on this wallet '
  'already asks for $amountRaw, and nothing was adjusted. Use $free (the next '
  'free amount), another wallet, or onAmountTaken: AmountTakenMode.nextFree',
  nextFreeAmount: free,
);

/// Why Varnir.Invoices would refuse this wallet state (the cheap checks, as
/// its walletRefusal: a field counts when it is PRESENT, null included), else
/// null. [tenantId]: the creator's tenancy on a member-signed invoice, whose
/// own deposit fee rule does not stop the wallet.
String? _invoiceWalletProblem(Map<String, dynamic>? state, [String? tenantId]) {
  if (state == null) return null;
  if (state.containsKey('role') && state['role'] != 'deposit') {
    return 'it is not a deposit wallet';
  }
  if (state.containsKey('type')) return 'it is not a wallet';
  final network = state['network'] is String
      ? (state['network'] as String).toLowerCase()
      : '';
  if (state.containsKey('utxoBook') ||
      const [
        'btc',
        'btc-testnet4',
        'btc-signet',
        'btc-regtest',
      ].contains(network)) {
    return 'Bitcoin invoices are not paid on the ledger yet';
  }
  const fields = <(String, String)>[
    ('signed', 'it is a signing record'),
    ('btc', 'it is a signing record'),
    ('sender', 'it is a signing record'),
    ('umidActual', 'it is a signing record'),
    ('preSignedStream', 'it is a signing record'),
    ('replacedBy', 'it was replaced: use its replacement'),
    ('retired', 'it is retired'),
    ('mpcFrozen', 'it is frozen'),
    ('mpcPurged', 'it is purged'),
  ];
  for (final (field, why) in fields) {
    if (state.containsKey(field)) return why;
  }
  if (state.containsKey('mpcProtocol')) {
    final diff = state['diffConfirmed'];
    final signedProof = diff is Map && _truthyJson(diff['sig']);
    if (!state.containsKey('mpcCanary') && !signedProof) {
      return 'the Advanced wallet has no canary signature or signed proof yet';
    }
  }
  final rule = state['depositFeeRule'];
  if (state.containsKey('depositFeeRule') && rule != null) {
    if (tenantId != null && rule is Map && rule['tenantId'] == tenantId) {
      return null;
    }
    return "it carries a tenancy's deposit fee, so only that tenancy's "
        'gateway can invoice on it';
  }
  return null;
}

/// The invoice's own expiry (ms): [expiresAt], or [base] + [expiresIn], or
/// [base] + the default; after [now] and at most 90 days ahead.
int _invoiceExpiry(
  int now,
  int base,
  int? expiresAt,
  Duration? expiresIn, {
  bool lookupOnly = false,
}) {
  if (expiresAt != null && expiresIn != null) {
    throw validationError('Give either expiresAt or expiresIn, not both.');
  }
  final expires =
      expiresAt ?? base + (expiresIn?.inMilliseconds ?? invoiceDefaultTtlMs);
  // A token already in the past is a LOOKUP of an invoice that was made while
  // the token still lay ahead: the expiry derived from it may be behind us
  // (a short expiresIn), and that is the very invoice to find.
  if (!lookupOnly && expires <= now) {
    throw validationError(
      "The invoice's expiry must be a time (ms) after now.",
    );
  }
  if (expires > now + 90 * 24 * 60 * 60 * 1000) {
    throw validationError(
      'An invoice may stay open at most 90 days on any ledger (30 by default).',
    );
  }
  return expires;
}

bool _withinAdjustment(String amount, String asked) {
  final n = BigInt.tryParse(amount);
  final a = BigInt.tryParse(asked);
  return n != null &&
      a != null &&
      _rawInvoiceAmount.hasMatch(amount) &&
      n - a <= BigInt.from(_nextFreeMaxSteps);
}

extension VarnirLedgerInvoices on VarnirClient {
  /// The Varnir.Invoices id, or VALIDATION naming the scanner-only call.
  String _invoicesContractId() {
    final id = invoicesContract;
    if (id == null || id.isEmpty) {
      throw validationError(
        'Invoices are not on the ledger on this network '
        '(VarnirClientOptions.invoicesContract is not set). Pass '
        'invoicesContract (the Varnir.Invoices id) when the scanner has it '
        'switched on, or use createScannerInvoice where it has not.',
      );
    }
    return id;
  }

  void _requireInvoiceReads(String action) {
    if (ledgerNodes.isEmpty) {
      throw validationError(
        '$action reads the wallet and invoice streams straight from the '
        'ledger nodes: pass VarnirClientOptions.ledgerNodes (the public node '
        'URLs, in node order).',
      );
    }
  }

  /// The number of agreeing nodes an invoice read needs: the client's own
  /// [nodeReadQuorum] on the testnet (this client's [invoicesContract] is the
  /// testnet's) or with [allowSingleNodeInvoiceReads], else at least 2. An
  /// explicit signal, never a guess from host names.
  int get _invoiceQuorum {
    if (invoicesContract == testnetInvoicesContract ||
        allowSingleNodeInvoiceReads) {
      return nodeReadQuorum;
    }
    return nodeReadQuorum < 2 ? 2 : nodeReadQuorum;
  }

  /// Refuses up front when too few ledger nodes are configured for the
  /// agreement the invoice reads need.
  void _requireInvoiceQuorum(String action) {
    final need = _invoiceQuorum;
    if (ledgerNodes.length < need) {
      throw validationError(
        '$action: outside the testnet, give at least $need '
        'VarnirClientOptions.ledgerNodes (invoice reads need $need agreeing '
        'nodes; allowSingleNodeInvoiceReads is only for a private dev/test '
        'ledger). Got ${ledgerNodes.length}.',
      );
    }
  }

  /// The ledger read behind the pay-to address, the amount recompute and the
  /// retry lookups. Its strength is the quorum of nodes agreeing (see
  /// [_invoiceQuorum]) and the gateway fallback is NEVER used here: a gateway
  /// must not be able to name the address a customer pays.
  Future<Map<String, _InvoiceRead>> _invoiceRead(List<String> ids) async {
    final quorum = _invoiceQuorum;
    final Map<String, NodeReadResult> reads;
    try {
      final override = invoiceNodeReadOverride;
      reads = override != null
          ? await override(ids)
          : await readStreamsFromNodes(
              transport.httpClient,
              ledgerNodes,
              ids,
              quorum: quorum,
              timeout: nodeReadTimeout,
            );
    } on ArgumentError catch (e) {
      // An id a node or a wallet's index put there that is no stream id.
      return {
        for (final id in ids) id: _InvoiceRead(null, false, '${e.message}'),
      };
    }
    return {
      for (final id in ids)
        id: () {
          final r = reads[id];
          if (r == null) return const _InvoiceRead(null, false, 'not read');
          if (!r.ok) return _InvoiceRead(null, false, r.reason);
          if (r.doc == null) {
            return _InvoiceRead(
              null,
              true,
              'not found on $quorum agreeing ${quorum == 1 ? 'node' : 'nodes'}',
            );
          }
          return _InvoiceRead(r.doc, false, '');
        }(),
    };
  }

  /// Reads the candidate's ledger state once and checks it binds the wallet
  /// to this identity and chain. The pay-to address always comes from the
  /// agreed ledger state, never from a gateway's listing.
  ///
  /// [signed]: this call signed a create before claiming this wallet.
  Future<void> _viewInvoiceWallet(
    _InvoiceCandidate cand, {
    bool signed = false,
  }) async {
    if (cand.loaded) return;
    var read = (await _invoiceRead([cand.id]))[cand.id]!;
    bool lagging() {
      final doc = read.doc;
      return doc == null || doc['owner'] == null || doc['owner'] == '';
    }

    if (cand.claimed) {
      // Read until the ledger shows the assignment (no owner yet is lag, not a
      // lie). A different owner, or an address other than the claim's, is not
      // retried.
      for (final delay in claimedWalletReadDelays) {
        if (!lagging()) break;
        await Future<void>.delayed(delay);
        read = (await _invoiceRead([cand.id]))[cand.id]!;
      }
      if (lagging()) {
        throw VarnirError(
          VarnirErrorCode.outcomeUnknown,
          'The wallet this call claimed (${cand.id}) is not yet visible as '
          'yours on the ledger nodes. ${_signedNote(signed)} Retry with '
          'walletId set to it: never claim again.',
          walletId: cand.id,
        );
      }
    }
    cand.loaded = true;
    cand.problem = '';
    cand.unreadable = false;
    final state = read.doc;
    cand.state = state;
    if (state == null) {
      cand.unreadable = !read.absent;
      cand.why = read.why;
      cand.problem = cand.unreadable
          ? 'its ledger state could not be read, so its pay-to address is '
                'unverified'
          : 'the ledger nodes agree it does not exist';
      return;
    }
    // The binding is checked before anything is signed.
    final address = state['address'];
    final network = state['network'];
    final cfg = network is String ? chainConfig(network) : null;
    if (state['owner'] != identity) {
      cand.problem = 'the ledger says it belongs to another identity';
    } else if (address is! String || address.isEmpty) {
      cand.problem = 'the ledger state names no address';
    } else if (cand.address.isNotEmpty && cand.address != address) {
      cand.problem = "the wallet listing's address differs from the ledger's";
    } else if (cfg == null ||
        (cand.chain.isNotEmpty && cfg.alias != cand.chain)) {
      cand.problem = 'the ledger says it is on another network';
    } else {
      cand.address = address;
      cand.wallet = VarnirWallet(
        id: cand.id,
        address: address,
        chain: cfg.alias,
        symbol: cfg.nativeSymbol,
        keyMethod: _string(state['keyMethod']) ?? cand.wallet.keyMethod,
      );
    }
  }

  _InvoiceCandidate _candidateOf(VarnirWallet w, {bool claimed = false}) =>
      _InvoiceCandidate(
        id: w.id,
        address: w.address,
        wallet: w,
        chain: chainConfig(w.chain)?.alias ?? '',
        claimed: claimed,
      );

  /// Reads a wallet named by id from the ledger: it must be this identity's.
  ///
  /// Only an ABSENCE the read nodes agree on is NOT_FOUND. A read that failed
  /// is never "not found": with the retry token it is OUTCOME_UNKNOWN (a
  /// caller must not take it for "nothing was committed"), without it a
  /// retryable NODE_UNREACHABLE.
  Future<_InvoiceCandidate> _invoiceWalletFromLedger(
    String walletId,
    bool hasToken,
  ) async {
    if (!_invoiceStreamId.hasMatch(walletId)) {
      throw validationError("walletId is the wallet's 64-hex stream id.");
    }
    final read = (await _invoiceRead([walletId]))[walletId]!;
    final doc = read.doc;
    if (doc == null) {
      if (read.absent) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'wallet $walletId is not on the ledger (${read.why}).',
        );
      }
      throw VarnirError(
        hasToken
            ? VarnirErrorCode.outcomeUnknown
            : VarnirErrorCode.nodeUnreachable,
        'wallet $walletId could not be read from the ledger nodes '
        '(${read.why}): this says nothing about whether an earlier create '
        'committed. Nothing was signed. Try again.',
      );
    }
    if (doc['owner'] != identity) {
      throw VarnirError(
        VarnirErrorCode.notOwner,
        'an invoice is paid to a wallet its creator owns.',
      );
    }
    final network = doc['network'];
    final address = doc['address'];
    if (network is! String || address is! String || address.isEmpty) {
      throw validationError('$walletId is not a wallet.');
    }
    final cfg = chainConfig(network);
    final keyMethod = _string(doc['keyMethod']);
    return _InvoiceCandidate(
        id: walletId,
        address: address,
        chain: cfg?.alias ?? '',
        wallet: VarnirWallet(
          id: walletId,
          address: address,
          chain: cfg?.alias ?? network,
          symbol: cfg?.nativeSymbol ?? '',
          keyMethod: (keyMethod == null || keyMethod.isEmpty)
              ? 'standard'
              : keyMethod,
        ),
      )
      ..state = doc
      ..loaded = true;
  }

  /// The token registry as the ledger nodes AGREE on it (the same quorum and
  /// no gateway fallback as every invoice read): the address and decimals are
  /// signed into the invoice, so one gateway must not be able to choose them.
  /// A registry that cannot be read, or is not there, is a retryable
  /// NODE_UNREACHABLE and nothing is signed.
  Future<List<VarnirToken>> _invoiceRegistry() async {
    final stream = tokenRegistryStream;
    if (stream == null || stream.isEmpty) {
      throw validationError(
        'createInvoice with a token needs the token registry stream id, which '
        'this client was not given. Pass VarnirClientOptions.tokenRegistryStream',
      );
    }
    final read = (await _invoiceRead([stream]))[stream]!;
    final doc = read.doc;
    if (doc == null) {
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'The token registry could not be read from the ledger nodes '
        '(${read.why}), so a token amount cannot be scaled safely. Nothing '
        'was signed. Try again.',
      );
    }
    return _parseTokenRegistry(doc);
  }

  /// (token key, decimals, symbol) for [currency]: native, an address or a
  /// symbol (the chain's native symbol for native, else the registry's),
  /// from the AGREED registry read (decimals 0 to 36, immutable on the
  /// ledger). A disabled token, one with no decimals, and an ambiguous symbol
  /// are refused.
  Future<({String token, int decimals, String symbol})> _invoiceAsset(
    Chain cfg,
    String currency,
  ) async {
    final text = currency.trim();
    if (text.isEmpty ||
        text.toLowerCase() == 'native' ||
        text.toLowerCase() == '#native') {
      return (
        token: '#native',
        decimals: cfg.nativeDecimals,
        symbol: cfg.nativeSymbol,
      );
    }
    final isAddress = _invoiceTokenAddress.hasMatch(text);
    var wanted = normaliseTokenAddress(text);
    if (isAddress && text.startsWith('T')) {
      // The registry keys a Tron token by its hex address without the 41
      // prefix, not base58. Decoded only on a Tron chain: elsewhere a T...
      // string would alias an EVM token's bytes.
      if (networkFamily(cfg.ledgerCode) != 'tron') {
        throw validationError('a Tron address is not a token on ${cfg.alias}.');
      }
      List<int> payload;
      try {
        payload = base58checkDecode(text);
      } on VarnirError {
        payload = const [];
      }
      // The length check is defensive: 34 base58 characters always decode to
      // 21 bytes.
      if (payload.length != 21 || payload[0] != 0x41) {
        throw validationError('$currency is not a valid Tron address.');
      }
      wanted = payload
          .skip(1)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    }
    final onChain = [
      for (final t in await _invoiceRegistry())
        if (t.network.toLowerCase() == cfg.ledgerCode.toLowerCase()) t,
    ];
    final VarnirToken token;
    if (isAddress) {
      final found = [
        for (final t in onChain)
          if (normaliseTokenAddress(t.address) == wanted) t,
      ];
      if (found.isEmpty) {
        throw validationError(
          '$currency is not in the token registry for ${cfg.alias}, so its '
          'decimals are unknown and an amount cannot be scaled safely. See '
          'listTokens().',
        );
      }
      token = found.first;
    } else {
      final matches = [
        for (final t in onChain)
          if (t.symbol.toLowerCase() == text.toLowerCase()) t,
      ];
      if (matches.length != 1) {
        final what = matches.isEmpty ? 'not a token' : 'ambiguous';
        throw validationError(
          '"$currency" is $what on ${cfg.alias}: give its address '
          '(listTokens() shows them).',
        );
      }
      token = matches.single;
    }
    if (!token.enabled) {
      throw validationError(
        '$currency is disabled in the token registry for ${cfg.alias}.',
      );
    }
    if (!token.decimalsKnown || token.decimals < 0 || token.decimals > 36) {
      throw validationError(
        '$currency has no valid decimals (0 to 36) in the token registry for '
        '${cfg.alias}, so an amount cannot be scaled safely.',
      );
    }
    return (
      token: token.address,
      decimals: token.decimals,
      symbol: token.symbol,
    );
  }

  /// Creates an invoice ON THE LEDGER (Varnir.Invoices `create`).
  ///
  /// This identity builds and signs the create locally with its own owner key
  /// and sends it to the ledger; the ledger decides, and from then on the
  /// ledger alone decides which payment pays it. Then it registers the display
  /// copy with the scanner ([registerInvoice]). The scanner holds no key and
  /// creates nothing. Needs [VarnirClientOptions.invoicesContract],
  /// [VarnirClientOptions.ledgerNodes] and [VarnirClientOptions.apiBaseUrl].
  ///
  /// What the ledger holds is only the wallet, network, token, amount and the
  /// expiry. [name], [description], [reference] and [callbackUrl] are the
  /// scanner's display copy and stay there; [name] is required for that copy.
  ///
  /// [amount] is a human decimal ("25.50"), scaled to raw units at the
  /// token's decimals. [currency] is "native" (the default), a token address
  /// from the registry, or its symbol ("USDT", which must be unambiguous on
  /// the chain). A registry token with no decimals is refused.
  ///
  /// WALLET. One invoice is paid to ONE wallet, on one chain, in one asset. By
  /// default this reuses a wallet the account already owns on [chain] (the
  /// same address carries invoice after invoice): the first one that is usable
  /// and not full, and only if there is none, or all are full, is one claimed
  /// (as [VarnirWallets.createWallet]). [walletId] names a wallet yourself
  /// ([chain] is then read from it). [newWallet] always claims a fresh
  /// address; it counts towards the plan's wallet allowance. The pay-to
  /// address is always the one the LEDGER's agreed state of that wallet says.
  ///
  /// SAME AMOUNT TWICE. The ledger refuses a second open invoice for the same
  /// amount and asset on a wallet. By default ([AmountTakenMode.refuse]) this
  /// throws and [VarnirError.nextFreeAmount] is the free one, computed here
  /// from an agreed read of the wallet (never taken from a node's text).
  /// [AmountTakenMode.nextFree] is an explicit opt-in: it uses that amount and
  /// [CreatedInvoice.amountAdjusted] says so, so the payer must pay the
  /// returned [CreatedInvoice.amount], not the one asked for.
  ///
  /// EXPIRY. [expiresAt] (ms since the epoch) or [expiresIn], at most 30 days
  /// on the ledger's own clock; the default leaves a margin under that.
  ///
  /// DEPOSIT MINIMUM. An invoice is paid by ONE deposit of the exact amount,
  /// and a deposit below its asset's minimum is never registered, so an
  /// amount below it is VALIDATION before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first) (the published defaults of @varnir/network-codes: a testnet
  /// native row, else about US$1 of the native coin; one whole unit of a
  /// dollar stablecoin by symbol; any other token, Bitcoin and Solana are not
  /// gated).
  ///
  /// TENANCY MEMBERS. A member of a tenancy whose current invoice fee rule
  /// has `memberSigned: true` (and which signs by membership) signs a TENANCY
  /// invoice itself: the fee terms that apply now ([invoiceTermsFor]), its
  /// shard named as `$o.tenant`, `$r.tenant`, `$expire` within the hour; the
  /// result carries [CreatedInvoice.tenant]. A wallet carrying its own
  /// tenancy's deposit fee may take it; another tenancy's may not.
  ///
  /// ERRORS. VALIDATION for a member of a tenancy that does not allow
  /// member-signed invoices (or signs every transaction itself): every invoice
  /// is member-signed, there is no gateway path; TENANT_NOT_MEMBER
  /// for a revoked membership (no membership lease: expires is not read),
  /// NOT_OWNER when the
  /// key is not the identity's own owner key (stake 100), and the ledger's own
  /// refusal, as CONTRACT_REJECTED, for anything else (INVOICE_WALLET_FULL, a
  /// wallet that cannot take invoices...). With no invoices contract:
  /// VALIDATION.
  ///
  /// RETRYING AFTER A LOST REPLY. [fixedExpireAt] (ms, a few minutes ahead,
  /// at most 30) is the RETRY TOKEN, and it IS the expiry: with it
  /// [expiresAt] is refused and the invoice's expiry is derived from it, so
  /// only calls with the same token are the same logical request. If a call
  /// fails with NODE_UNREACHABLE or OUTCOME_UNKNOWN the create MAY have
  /// committed: call again with the SAME arguments and mode (the same [chain]
  /// or [walletId]; [newWallet] is refused with a token) and the SAME token.
  /// Before signing anything the SDK then scans ALL open entries of every
  /// candidate wallet for this network and asset, one wallet at a time, for
  /// this account's own open invoice with that expiry, whatever amount it was
  /// signed at, and returns (and registers) it instead of creating another. A
  /// call with a token NEVER claims a wallet (the first call may have claimed
  /// one the wallet list does not show yet): with no usable wallet it is
  /// VALIDATION; pass [walletId] (a failure after a claim carries it as
  /// [VarnirError.walletId]). An unreadable wallet or invoice is
  /// OUTCOME_UNKNOWN, never "not ours". A retry that the scan misses signs
  /// the identical create again; when the ledger answers "Transaction
  /// Exists" (the first call's create is on it), the SDK reads the invoice
  /// named by the entry's own umid (both build rules, see
  /// [entryUmidCandidates]): ours and open is returned; ours and paid,
  /// cancelled or expired is ALREADY_SETTLED with [VarnirError.invoiceId] (an
  /// identical rebuilt create never makes a second invoice (same token, wallet and amount; classical keys at any build, every key at Activeledger build 51103 or more); below 51103 with a post-quantum key, or when the retry picks another wallet or amount, a second invoice is possible: a new order needs a new token);
  /// anything else is OUTCOME_UNKNOWN. Without a token there is no lookup:
  /// two calls are two invoices (or a clash), and a refusal after a node that
  /// timed out, or a "Transaction Exists", is OUTCOME_UNKNOWN. A call that
  /// may need a retry should pass [fixedExpireAt] from the start.
  ///
  /// THE TOKEN MUST BE UNIQUE PER LOGICAL REQUEST (a bare timestamp is not:
  /// add random milliseconds). Two different requests that share a token would
  /// be taken for each other: a hit at another amount than asked (lower, or
  /// any different in refuse mode) is VALIDATION, but one at an equal or
  /// higher amount in next-free mode cannot be told from an adjustment, and
  /// the display copy of the invoice found is registered again (last write
  /// wins). A retry with a different [walletId], [expiresIn], mode or amount
  /// is a NEW request.
  ///
  /// A node that timed out can still commit the first transaction until the
  /// token has passed, so the fully safe recipe is: wait until [fixedExpireAt]
  /// has passed by 25 minutes (a node's contract run timeout plus 5 minutes;
  /// plus a minute for clock skew), then call with the same token. A token in
  /// the past runs the lookup ONLY (nothing is ever signed) and returns the
  /// invoice found; a miss is OUTCOME_UNKNOWN naming the time to wait until,
  /// and only after that time NOT_FOUND, which says only that no OPEN invoice
  /// exists under the token (it may have been created and since paid,
  /// cancelled or expired): check [listInvoices] and your payments before
  /// creating another with a new token.
  ///
  /// Only the identity's own owner key (stake 100) may create an invoice on
  /// the ledger: a scoped offledger key with `invoices:create` cannot.
  Future<CreatedInvoice> createInvoice({
    required String name,
    required String amount,
    String? chain,
    String? walletId,
    String currency = 'native',
    bool newWallet = false,
    String keyMethod = 'standard',
    int? expiresAt,
    Duration? expiresIn,
    AmountTakenMode onAmountTaken = AmountTakenMode.refuse,
    String? description,
    String? reference,
    String? callbackUrl,
    int? fixedExpireAt,
  }) async {
    _requireInvoiceReads('createInvoice');
    final contract = _invoicesContractId();
    _requireInvoiceQuorum('createInvoice');
    // The display copy needs the scanner's origin: refuse before anything is
    // signed rather than after the invoice exists.
    transport.apiOrigin('createInvoice');
    if (name.trim().isEmpty) {
      throw validationError('createInvoice: a name is required.');
    }
    if (walletId != null && newWallet) {
      throw validationError('Give either walletId or newWallet, not both.');
    }
    final token = fixedExpireAt != null;
    if (newWallet && token) {
      throw validationError(
        'A retry (fixedExpireAt) must name the wallet the first call used: '
        'pass walletId, not newWallet (a new call would claim another wallet).',
      );
    }
    if (walletId == null && chain == null) {
      throw validationError(
        'createInvoice: give a chain, or the walletId to pay into.',
      );
    }
    final now = invoiceNowMs();
    if (token) {
      if (expiresAt != null) {
        throw validationError(
          "fixedExpireAt (the retry token) already fixes the invoice's "
          'expiry: give expiresIn, or nothing, with it, not expiresAt.',
        );
      }
      if (fixedExpireAt > now + _maxTokenAheadMs) {
        throw validationError(
          "fixedExpireAt is the transaction's expiry and the default invoice "
          'expiry derives from it: a few minutes ahead, at most 30 minutes '
          '(the ledger allows an invoice 30 days by default).',
        );
      }
    }
    // A token already in the past is LOOKUP ONLY: no node can still commit
    // its transaction, so a miss after the window is final for OPEN invoices
    // only (one since paid, cancelled or expired is not in the open index).
    final lookupOnly = token && fixedExpireAt <= now;
    final base = token ? fixedExpireAt - ledgerTxTtl.inMilliseconds : now;
    final expires = _invoiceExpiry(
      now,
      base,
      expiresAt,
      expiresIn,
      lookupOnly: lookupOnly,
    );

    // A wallet this call claims: named on any error it ends in.
    final claimedIds = <String>[];
    try {
      return await _createInvoiceOnLedger(
        contract: contract,
        name: name,
        amount: amount,
        chain: chain,
        walletId: walletId,
        currency: currency,
        newWallet: newWallet,
        keyMethod: keyMethod,
        expires: expires,
        onAmountTaken: onAmountTaken,
        description: description,
        reference: reference,
        callbackUrl: callbackUrl,
        fixedExpireAt: fixedExpireAt,
        lookupOnly: lookupOnly,
        claimedIds: claimedIds,
      );
    } on VarnirError catch (e) {
      // This call claimed a wallet: say which, so the caller can look at it
      // (and pass it as walletId).
      if (claimedIds.isNotEmpty && e.walletId == null) {
        e.walletId = claimedIds.last;
      }
      rethrow;
    }
  }

  Future<CreatedInvoice> _createInvoiceOnLedger({
    required String contract,
    required String name,
    required String amount,
    required String? chain,
    required String? walletId,
    required String currency,
    required bool newWallet,
    required String keyMethod,
    required int expires,
    required AmountTakenMode onAmountTaken,
    required String? description,
    required String? reference,
    required String? callbackUrl,
    required int? fixedExpireAt,
    required bool lookupOnly,
    required List<String> claimedIds,
  }) async {
    final token = fixedExpireAt != null;
    _InvoiceCandidate? explicit;
    var chainName = chain;
    if (walletId != null) {
      explicit = await _invoiceWalletFromLedger(walletId, token);
      final cfgOfWallet = chainConfig('${explicit.state!['network']}');
      if (cfgOfWallet == null) {
        throw validationError(
          'wallet $walletId is on ${explicit.state!['network']}, a network '
          'this build does not know.',
        );
      }
      if (chainName != null) {
        final asked = chainConfig(chainName);
        if (asked == null || asked.alias != cfgOfWallet.alias) {
          throw validationError(
            'wallet $walletId is on ${cfgOfWallet.alias}, not $chainName.',
          );
        }
      }
      chainName = cfgOfWallet.alias;
    }
    final cfg = chainConfig(chainName!);
    if (cfg == null) throw validationError('Unknown chain "$chainName"');
    final asset = await _invoiceAsset(cfg, currency);
    final tokenKey = asset.token;
    final decimals = asset.decimals;
    final String askedRaw;
    try {
      askedRaw = toRawAmount(amount, decimals);
    } on FormatException catch (e) {
      throw validationError('createInvoice: ${e.message}');
    }
    if (!_rawInvoiceAmount.hasMatch(askedRaw)) {
      throw validationError(
        'createInvoice: the amount must be at least one smallest unit and fit '
        '30 digits.',
      );
    }
    // Before a wallet is listed or claimed and before anything is signed (a named
    // wallet id and the token registry are read first): an invoice
    // below the deposit minimum could never be paid.
    final minimumProblem = ledgerInvoiceMinimumProblem(
      cfg.ledgerCode,
      '${registryEntry(cfg.ledgerCode)?['label'] ?? cfg.alias}',
      tokenKey,
      asset.symbol,
      decimals,
      askedRaw,
    );
    if (minimumProblem != null) throw validationError(minimumProblem);

    final call = _InvoiceCall();
    // A tenancy member's invoice carries the tenancy's fees. Read just before
    // signing: without a token now (before a wallet is claimed); with a token
    // only after the retry scan missed, so a first call's invoice is found
    // whatever the tenancy's rule says now (nothing is signed on the
    // lookup-only path).
    Future<void> resolveTenancy() async {
      call.tenancy = await _memberTenancy(
        cfg,
        tokenKey,
        fixedExpireAt ?? DateTime.now().add(ledgerTxTtl).millisecondsSinceEpoch,
      );
    }

    if (!token) await resolveTenancy();

    Future<_InvoiceCandidate> claim() async {
      final w = await createWallet(cfg.alias, keyMethod: keyMethod);
      claimedIds.add(w.id);
      return _candidateOf(w, claimed: true);
    }

    Future<CreatedInvoice> finish(_InvoiceHit hit, _InvoiceCandidate cand) =>
        _finishInvoice(
          id: hit.id,
          umid: hit.umid,
          cand: cand,
          cfg: cfg,
          tokenKey: tokenKey,
          decimals: decimals,
          amountRaw: hit.amount,
          adjusted: hit.amount != askedRaw,
          expires: expires,
          name: name,
          description: description,
          reference: reference,
          callbackUrl: callbackUrl,
          tenancy: call.tenancy,
        );

    // Wallets to try, in order: the named one, or the account's own on this
    // chain, or (none usable) one claimed. Reading the wallet is what lets the
    // amount be clash-free before anything is signed; the ledger re-checks it
    // all.
    var claimed = false;
    List<_InvoiceCandidate> queue;
    if (explicit != null) {
      queue = [explicit];
    } else if (newWallet) {
      queue = [await claim()];
      claimed = true;
    } else {
      // Listed only: each wallet's ledger state is read when it is tried.
      queue = [
        for (final w in await listWallets())
          if (w.chain == cfg.alias && (w.keyMethod ?? 'standard') == keyMethod)
            _candidateOf(w),
      ];
      if (queue.isEmpty && token) throw _noUsableWallet();
    }

    if (token) {
      // A retry (fixedExpireAt is the retry token): before anything is signed,
      // look for this call's own earlier create on EVERY candidate wallet,
      // lazily, stopping at the first hit.
      String? reused;
      for (final cand in queue) {
        await _viewInvoiceWallet(cand);
        if (cand.state == null) {
          throw VarnirError(
            VarnirErrorCode.outcomeUnknown,
            'A retry could not read wallet ${cand.id} to see whether the '
            "first call's invoice exists. Nothing was signed; try again.",
          );
        }
        if (cand.problem.isNotEmpty) continue;
        final found = await _priorInvoice(
          cand.state!,
          cand.id,
          cfg,
          tokenKey,
          expires,
          askedRaw,
          onAmountTaken,
          true,
        );
        if (found.conflict != null) reused ??= found.conflict;
        if (found.hit != null) return finish(found.hit!, cand);
      }
      if (reused != null) {
        // Nothing acceptable on ANY wallet, and an invoice of this identity
        // with this token's expiry at an amount that cannot be this request's:
        // the token is another request's. Pre-sign only, so nothing was
        // signed.
        throw validationError(
          'This fixedExpireAt is already used by another invoice request '
          '($reused, not $askedRaw). A retry token must be unique per logical '
          'request: use a new one (add random milliseconds, never a bare '
          'timestamp). Nothing was signed.',
        );
      }
    }
    if (lookupOnly) {
      final safeAt = fixedExpireAt! + _lateCommitWindowMs + _clockSkewMarginMs;
      if (invoiceNowMs() >= safeAt) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'No OPEN invoice exists under this retry token. The invoice may '
          'never have been created, or it may have been created and since '
          'paid, cancelled or expired, which the open-invoice index cannot '
          'show. Check listInvoices (and your payments) before creating '
          'another with a new fixedExpireAt. Nothing was signed.',
        );
      }
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'No open invoice was found under this retry token yet, but the token '
        'passed less than 25 minutes ago and a node that timed out may still '
        'commit it. Nothing was signed. Look again with the same '
        'fixedExpireAt after $safeAt (ms since the epoch); an earlier miss '
        'says nothing.',
      );
    }
    if (token) await resolveTenancy();

    VarnirError? last;
    var anyUnreadable = false;
    var unreadableWhy = '';
    while (true) {
      for (final cand in queue) {
        await _viewInvoiceWallet(cand, signed: call.signedAny);
        if (cand.unreadable) {
          anyUnreadable = true;
          if (unreadableWhy.isEmpty) {
            unreadableWhy = 'wallet ${cand.id}: ${cand.why}';
          }
        }
        if (cand.state == null || cand.problem.isNotEmpty) {
          last = VarnirError(
            VarnirErrorCode.contractRejected,
            'wallet ${cand.id} is not used: ${cand.problem}. If you just '
            'claimed it, retry with walletId: ${cand.id}',
          );
          continue;
        }
        final problem = _invoiceWalletProblem(cand.state, call.tenancy?.id);
        if (problem != null) {
          last = VarnirError(
            VarnirErrorCode.contractRejected,
            'wallet ${cand.id} cannot take an invoice: $problem',
          );
          continue;
        }
        final result = await _createInvoiceOn(
          call: call,
          contract: contract,
          cand: cand,
          cfg: cfg,
          tokenKey: tokenKey,
          decimals: decimals,
          askedRaw: askedRaw,
          expires: expires,
          mode: onAmountTaken,
          fixedExpireAt: fixedExpireAt,
          name: name,
          description: description,
          reference: reference,
          callbackUrl: callbackUrl,
        );
        if (result.skip != null) {
          last = result.skip;
          continue;
        }
        return result.created!;
      }
      if (explicit != null || claimed) {
        throw last ??
            VarnirError(
              VarnirErrorCode.contractRejected,
              'no wallet could take the invoice.',
            );
      }
      if (anyUnreadable) {
        // A transient read outage is not "unusable": claiming now would burn
        // the plan's wallet allowance. Claim only when every candidate was
        // read and found unusable.
        throw VarnirError(
          VarnirErrorCode.nodeUnreachable,
          'A wallet of this account could not be read from the ledger nodes '
          '($unreadableWhy), so no wallet was claimed. '
          '${_signedNote(call.signedAny)} '
          'Try again.',
        );
      }
      if (token) {
        // A retry never claims: the first call may have claimed a wallet the
        // (asynchronous) wallet list does not show yet.
        throw _noUsableWallet(signed: call.signedAny);
      }
      // Every wallet of the account on this chain is full or unusable: one
      // fresh address, then it is a wallet like the others.
      queue = [await claim()];
      claimed = true;
    }
  }

  /// Signs and sends the create for one wallet, following the ledger's
  /// next-free-amount answers (recomputed here, never the node's number). A
  /// skip is a refusal another wallet of the account could avoid.
  Future<_CreateOn> _createInvoiceOn({
    required _InvoiceCall call,
    required String contract,
    required _InvoiceCandidate cand,
    required Chain cfg,
    required String tokenKey,
    required int decimals,
    required String askedRaw,
    required int expires,
    required AmountTakenMode mode,
    required int? fixedExpireAt,
    required String name,
    required String? description,
    required String? reference,
    required String? callbackUrl,
  }) async {
    final token = fixedExpireAt != null;
    var state = cand.state;
    var amountRaw = askedRaw;
    var adjusted = false;

    Future<_CreateOn> finish(_InvoiceHit hit, bool adj) async =>
        _CreateOn.created(
          await _finishInvoice(
            id: hit.id,
            umid: hit.umid,
            cand: cand,
            cfg: cfg,
            tokenKey: tokenKey,
            decimals: decimals,
            amountRaw: hit.amount,
            adjusted: adj,
            expires: expires,
            name: name,
            description: description,
            reference: reference,
            callbackUrl: callbackUrl,
            tenancy: call.tenancy,
          ),
        );

    VarnirError unknown(String message, Object? cause) {
      final advice = token
          ? 'Call createInvoice again with the same arguments and the same '
                'fixedExpireAt to find it. '
          : 'This call had no fixedExpireAt, so it cannot be retried by '
                "lookup: check listInvoices() and this wallet's open "
                'invoices for one at this amount before creating another. (A '
                'call that may need a retry should pass fixedExpireAt from '
                'the start.) ';
      return VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'An invoice create may have committed. Nothing was signed again. Do '
        'not create it again. $advice$message',
        cause: cause,
      );
    }

    // Our own earlier create on this wallet from a FRESH read (null if
    // absent); OUTCOME_UNKNOWN when it cannot be read.
    Future<_InvoiceHit?> lookupFresh(Object cause) async {
      final read = (await _invoiceRead([cand.id]))[cand.id]!;
      final fresh = read.doc;
      if (fresh == null) {
        throw unknown('The wallet could not be read to check.', cause);
      }
      // After a submit: a mismatching entry is simply not ours, and nothing is
      // claimed about what was signed (the caller reports OUTCOME_UNKNOWN on a
      // miss).
      return (await _priorInvoice(
        fresh,
        cand.id,
        cfg,
        tokenKey,
        expires,
        askedRaw,
        mode,
        false,
      )).hit;
    }

    for (var attempt = 0; attempt < _invoiceCreateAttempts; attempt++) {
      if (state != null) {
        final free = nextFreeInvoiceAmount(
          state,
          cfg.ledgerCode,
          tokenKey,
          amountRaw,
          invoiceNowMs(),
        );
        if (free != null) {
          if (free.length > 30) {
            throw _nextAmountTooLong(signed: call.signedAny);
          }
          if (mode != AmountTakenMode.nextFree) {
            throw _amountTakenError(amountRaw, free);
          }
          if (!_withinAdjustment(free, askedRaw)) {
            throw VarnirError(
              VarnirErrorCode.contractRejected,
              'Invoices - INVOICE_AMOUNT_TAKEN: the amounts from $amountRaw up '
              'are all taken on this wallet (more than 50 units above the '
              'asked amount). Nothing was adjusted.',
            );
          }
          amountRaw = free;
          adjusted = true;
        }
      }
      final tenancy = call.tenancy;
      final tx = invoiceCreateTx(
        contract: contract,
        creator: identity,
        wallet: cand.id,
        network: cfg.ledgerCode,
        token: tokenKey,
        amount: amountRaw,
        expires: expires,
        namespace: namespace,
        // A member-signed create needs `$expire` within the hour: the token
        // (at most 30 minutes ahead), else the 3-minute default.
        expire:
            fixedExpireAt ??
            (tenancy == null
                ? _expire()
                : DateTime.now().add(ledgerTxTtl).millisecondsSinceEpoch),
        tenant: tenancy == null
            ? null
            : (
                id: tenancy.id,
                version: tenancy.version,
                shardId: tenancy.shardId,
                fees: tenancy.fees,
                memberSigned: true,
              ),
      );
      // The master is read with it, so a shard copy that has lapsed never
      // holds the invoice back (as the gateway).
      if (tenancy != null) tx[r'$r'] = {'tenant': tenancy.id};
      final entry = _signed(tx);
      call.signedAny = true;
      final SubmitResult res;
      try {
        res = await _submitInvoiceTx(entry, tenancyId: tenancy?.id);
      } on VarnirError catch (e) {
        final message = e.message;
        if (e.code == VarnirErrorCode.nodeUnreachable && !token) {
          // EVERY node failed, so the create may have committed on one that
          // lost the reply, and with no token there is no lookup to find it:
          // not a retryable "nothing happened". Do not retry blindly.
          throw unknown('No ledger node answered: $message', e);
        }
        if (e.afterTransportFailure) {
          // ANY refusal after a node failed to answer: that node may have
          // committed this create, and the refusal may be caused by it.
          if (token) {
            final hit = await lookupFresh(e);
            if (hit != null) return finish(hit, hit.amount != askedRaw);
            // These exact bytes are on the ledger: their umid names the
            // invoice (open, or settled since).
            if (message.contains('Transaction Exists')) {
              final found = await _invoiceOfEntry(entry, cand.id, e, unknown);
              return finish(found, found.amount != askedRaw);
            }
          }
          throw unknown('The ledger said: $message', e);
        }
        if (message.contains('Transaction Exists')) {
          // A clean "already on the ledger": these exact bytes were committed
          // before, by the first call of this token. Never a plain refusal:
          // with the token, find that invoice; without it, nothing can be
          // matched.
          if (!token) throw unknown('The ledger said: $message', e);
          final hit = await lookupFresh(e);
          if (hit != null) return finish(hit, hit.amount != askedRaw);
          final found = await _invoiceOfEntry(entry, cand.id, e, unknown);
          return finish(found, found.amount != askedRaw);
        }
        // The REFUSAL KIND is read from the message (anchored); the number in
        // it is never trusted: a single node named it. The free amount is
        // recomputed locally from an agreed (quorum) read of the wallet.
        final taken = _amountTakenKind.hasMatch(message);
        if (taken && token) {
          // A clean clash on a retry may be our own lost commit: check, with
          // a fresh read, before following it.
          final hit = await lookupFresh(e);
          if (hit != null) return finish(hit, hit.amount != askedRaw);
        }
        if (taken) {
          final free = await _localNextFree(
            cand.id,
            cfg,
            tokenKey,
            amountRaw,
            askedRaw,
            e,
          );
          if (mode != AmountTakenMode.nextFree) {
            throw _amountTakenError(amountRaw, free);
          }
          amountRaw = free;
          adjusted = true;
          state = null;
          continue;
        }
        if (message.contains('INVOICE_WALLET_FULL') ||
            message.contains("carries its tenancy's deposit fee") ||
            _invoiceWalletRefusal.hasMatch(message)) {
          return _CreateOn.skip(e);
        }
        if (message.contains('this tenancy approves each invoice') ||
            message.contains("needs a live tenancy key's signature")) {
          throw VarnirError(
            VarnirErrorCode.contractRejected,
            'This identity belongs to a tenancy that does not allow '
            'member-signed invoices, so the ledger refused the invoice: ask the '
            'tenancy to allow member-signed invoices. The ledger said: $message',
            cause: e,
          );
        }
        if (message.contains('belongs to a tenancy')) {
          // The ledger read a membership this client did not: nothing about the
          // tenancy's rule.
          throw VarnirError(
            VarnirErrorCode.contractRejected,
            'The ledger counts this identity as a tenancy member, so it refused '
            'the invoice: try again. The ledger said: $message',
            cause: e,
          );
        }
        if (message.contains('own owner key')) {
          throw VarnirError(VarnirErrorCode.notOwner, message, cause: e);
        }
        rethrow;
      }
      return finish(
        _InvoiceHit(invoiceIdOf(res.umid), res.umid, amountRaw),
        adjusted,
      );
    }
    throw VarnirError(
      VarnirErrorCode.contractRejected,
      'the amount was still taken after $_invoiceCreateAttempts tries: '
      'another invoice keeps filling the free amounts on this wallet.',
    );
  }

  /// Sends the signed [entry]. A tenancy write ([tenancyId]) enters at its
  /// tenancy's ledger node (the node every client picks for that label), as a
  /// tagged transfer does. A commit without a umid is OUTCOME_UNKNOWN, not a
  /// rejection.
  Future<SubmitResult> _submitInvoiceTx(
    al.Transaction entry, {
    String? tenancyId,
  }) async {
    final res = tenancyId == null
        ? await transport.submit(entry)
        : await sendToStreamNode(
            transport,
            ledgerNodes,
            entry,
            tenantEntryLabel(tenancyId),
          );
    if (res.umid.isEmpty) {
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'The ledger accepted the invoice transaction but returned no '
        "transaction id to track it by. It may exist: look at the wallet's "
        'open invoices before trying again.',
      );
    }
    return res;
  }

  /// The next free amount, computed HERE from a fresh agreed read of the
  /// wallet with the SDK's own [nextFreeInvoiceAmount] (never the number a
  /// node wrote in its refusal). Accepted only if strictly above [current]
  /// and at most 50 above [asked] (the contract's open-entry bound), and at
  /// most 30 digits (VALIDATION otherwise); else the clash is thrown WITHOUT
  /// a next amount.
  Future<String> _localNextFree(
    String walletId,
    Chain cfg,
    String tokenKey,
    String current,
    String asked,
    Object cause,
  ) async {
    final fresh = (await _invoiceRead([walletId]))[walletId]!.doc;
    final free = fresh == null
        ? null
        : nextFreeInvoiceAmount(
            fresh,
            cfg.ledgerCode,
            tokenKey,
            current,
            invoiceNowMs(),
          );
    if (free != null && free.length > 30) {
      // Reached after a create the ledger refused as taken.
      throw _nextAmountTooLong(signed: true);
    }
    final cur = BigInt.parse(current);
    final top = BigInt.parse(asked) + BigInt.from(_nextFreeMaxSteps);
    if (free == null ||
        !(cur < BigInt.parse(free) && BigInt.parse(free) <= top)) {
      throw VarnirError(
        VarnirErrorCode.contractRejected,
        'This amount is taken on the wallet, but the next free amount could '
        "not be worked out from an agreed read of it (the ledger node's own "
        'figure is not followed). Nothing was adjusted; use another amount or '
        'wallet.',
        cause: cause,
      );
    }
    return free;
  }

  /// The invoice a "Transaction Exists" create made: the entry's umid (either
  /// build rule), its invoice stream read with the agreed read. Ours (kind,
  /// creator, wallet) and open with a valid amount: the hit. Ours and paid,
  /// cancelled or expired: ALREADY_SETTLED with [VarnirError.invoiceId] (a
  /// new invoice needs a new fixedExpireAt). Anything else (absent,
  /// unreadable, not ours): OUTCOME_UNKNOWN.
  Future<_InvoiceHit> _invoiceOfEntry(
    al.Transaction entry,
    String walletId,
    VarnirError error,
    VarnirError Function(String message, Object? cause) unknown,
  ) async {
    final umids = entryUmidCandidates(entry);
    final ids = [for (final u in umids) invoiceIdOf(u)];
    final reads = await _invoiceRead(ids);
    for (var i = 0; i < ids.length; i++) {
      final doc = reads[ids[i]]!.doc;
      if (doc == null ||
          doc['kind'] != 'varnir.invoice' ||
          doc['creator'] != identity ||
          doc['wallet'] != walletId) {
        continue;
      }
      final amount = doc['amount'];
      final state = doc['state'];
      if (state == 'open' &&
          amount is String &&
          RegExp(r'^[0-9]{1,40}$').hasMatch(amount)) {
        return _InvoiceHit(ids[i], umids[i], amount);
      }
      if (state == 'paid' || state == 'cancelled' || state == 'expired') {
        throw VarnirError(
          VarnirErrorCode.alreadySettled,
          'This fixedExpireAt already made invoice ${ids[i]}, which is $state '
          'now. The ledger refused the identical create again (Transaction '
          'Exists), so nothing new was committed. A new invoice for a new '
          'order needs a new fixedExpireAt.',
          cause: error,
          invoiceId: ids[i],
        );
      }
    }
    throw unknown(
      'The ledger said the create exists (${error.message}), but its invoice '
      "could not be read as this call's.",
      error,
    );
  }

  /// The tenancy this identity's invoice belongs to, when it is a member (an
  /// unexpired `tm` record, as Varnir.Invoices memberRecordOf reads it), with
  /// the terms a member-signed invoice carries; null for a hub invoice. Only
  /// a tenancy in membership signing whose CURRENT invoice fee rule has
  /// `memberSigned: true` takes one: any other is VALIDATION. Read
  /// with the agreed invoice read; nothing is signed when it fails.
  Future<_InvoiceTenancy?> _memberTenancy(
    Chain cfg,
    String tokenKey,
    int expireAt,
  ) async {
    final own = (await _invoiceRead([identity]))[identity]!;
    final ownDoc = own.doc;
    if (ownDoc == null) {
      // The ledger refuses a create by an identity it does not hold anyway.
      if (own.absent) return null;
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        "This identity's own stream could not be read from the ledger nodes "
        '(${own.why.isEmpty ? 'no answer' : own.why}), so whether it belongs '
        'to a tenancy is unknown. Nothing was signed. Try again.',
      );
    }
    final tm = ownDoc['tm'];
    final now = invoiceNowMs();
    // No membership lease (2026-11-30): any tm record is a membership;
    // expires is not read.
    if (tm is! Map) return null;
    final tenantId = membershipMasterOf(tm);
    if (tenantId == null) {
      throw validationError(
        'This identity belongs to a tenancy (an older membership record that '
        "does not name it), so the tenancy whose fees its invoice carries can't "
        'be found: no invoice can be created for it. Nothing was signed.',
      );
    }
    final read = (await _invoiceRead([tenantId]))[tenantId]!;
    final master = read.doc;
    if (master == null) {
      if (read.absent) {
        throw VarnirError(
          VarnirErrorCode.tenantReadFailed,
          'The tenancy $tenantId this identity belongs to is not on the '
          'ledger nodes (${read.why}). Nothing was signed.',
        );
      }
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'The tenancy $tenantId could not be read from the ledger nodes '
        '(${read.why.isEmpty ? 'no answer' : read.why}). Nothing was signed. '
        'Try again.',
      );
    }
    if (master['kind'] != 'varnir.tenant' || master['tenantId'] != tenantId) {
      throw VarnirError(
        VarnirErrorCode.tenantReadFailed,
        '$tenantId is not a tenancy stream. Nothing was signed.',
      );
    }
    if (master['parentId'] is String) {
      throw validationError(
        'This identity belongs to a sub-tenancy, which has no invoice fees yet '
        '(v1): no invoice can be created for it. Nothing was signed.',
      );
    }
    if (_truthyJson(master['suspended'])) {
      throw VarnirError(
        VarnirErrorCode.contractRejected,
        'This identity belongs to a suspended tenancy: its invoices are '
        'refused. Nothing was signed.',
      );
    }
    final String mode;
    try {
      mode = signingMode(master);
    } on StateError catch (e) {
      throw validationError(e.message);
    }
    if (mode != 'membership') {
      throw validationError(
        'This identity belongs to tenancy $tenantId, which signs every '
        "transaction itself (signing mode '$mode', not membership), so this "
        'tenancy does not allow member-signed invoices. Nothing was signed.',
      );
    }
    final fc = master['feeConfig'];
    final rule = fc is Map ? fc['invoiceFee'] : null;
    if (rule is! Map || rule['memberSigned'] != true) {
      throw validationError(
        'This identity belongs to tenancy $tenantId, and this tenancy does not '
        'allow member-signed invoices: ask the tenancy to allow them. Nothing '
        'was signed.',
      );
    }
    // The ledger checks the lease at its own clock, at most at $expire.
    final member = membershipProblem(
      master,
      identity,
      ownDoc,
      now > expireAt ? now : expireAt,
    );
    if (member != null) throw member;
    final version = invoiceIntOf((fc as Map)['version']);
    final Json fees;
    final String shardId;
    try {
      if (version == null) {
        throw StateError("the tenancy's fee config has no version");
      }
      fees = invoiceTermsFor(master, version, cfg.ledgerCode, tokenKey);
      shardId = shardStreamId(
        tenantId,
        shardIndexFor(identity, fc.cast<String, dynamic>()),
      );
    } on StateError catch (e) {
      throw validationError('${e.message}. Nothing was signed.');
    }
    return _InvoiceTenancy(tenantId, version, shardId, fees);
  }

  /// The hit and the conflict. The hit is an invoice THIS identity made on
  /// this wallet for this network and token with exactly this `expires` and
  /// an acceptable amount, or null; every candidate entry is checked, and an
  /// entry whose amount cannot be this request's is skipped as not ours. The
  /// conflict describes the first such entry (or null), for the caller to
  /// report as token reuse only when nothing acceptable was found anywhere.
  ///
  /// ONE rule, no amount in it: every open entry of the wallet for this
  /// network and token whose index `expires` equals the token-derived expiry
  /// is read, and matches on kind varnir.invoice, state open, creator, wallet,
  /// network, token and expiry. (The amount may have been adjusted by the
  /// first call, and its neighbours freed or taken since.) An entry that
  /// cannot be read is an unknown outcome, never "not ours". Only a RETRY
  /// ([fixedExpireAt]) may call this: matching across unrelated calls would
  /// hand one caller another's invoice.
  Future<({_InvoiceHit? hit, String? conflict})> _priorInvoice(
    Map<String, dynamic> state,
    String walletId,
    Chain cfg,
    String tokenKey,
    int expires,
    String askedRaw,
    AmountTakenMode mode,
    bool preSign,
  ) async {
    final prefix = invoiceIndexKey(cfg.ledgerCode, tokenKey, '');
    String? conflict;
    for (final entry in openInvoicesOf(state, invoiceNowMs())) {
      if (!entry.key.startsWith(prefix) || entry.expires != expires) continue;
      final read = (await _invoiceRead([entry.invoiceId]))[entry.invoiceId]!;
      final doc = read.doc;
      if (doc == null) {
        throw VarnirError(
          VarnirErrorCode.outcomeUnknown,
          'Invoice ${entry.invoiceId} on the wallet could not be read '
          '(${read.why.isEmpty ? 'not found' : read.why}), so whether it is '
          "this call's own earlier invoice is unknown."
          '${preSign ? ' Nothing was signed.' : ' Do not create it again.'}',
        );
      }
      final amount = doc['amount'];
      if (doc['kind'] == 'varnir.invoice' &&
          doc['state'] == 'open' &&
          doc['creator'] == identity &&
          doc['wallet'] == walletId &&
          doc['network'] == cfg.ledgerCode &&
          doc['token'] == invoiceToken(tokenKey) &&
          invoiceIntOf(doc['expires']) == expires &&
          amount is String &&
          _rawInvoiceAmount.hasMatch(amount)) {
        // An adjustment only ever goes UP (nextFree) and never happens in
        // refuse mode: a lower or different amount is another request that
        // reused the token.
        final cmp = BigInt.parse(amount).compareTo(BigInt.parse(askedRaw));
        if (cmp != 0 && !(mode == AmountTakenMode.nextFree && cmp > 0)) {
          conflict ??= 'invoice ${entry.invoiceId}, amount $amount';
          continue;
        }
        final umid = doc['umid'];
        return (
          hit: _InvoiceHit(
            entry.invoiceId,
            umid is String ? umid : null,
            amount,
          ),
          conflict: conflict,
        );
      }
    }
    return (hit: null, conflict: conflict);
  }

  /// The result for a committed invoice, with the display copy registered.
  Future<CreatedInvoice> _finishInvoice({
    required String id,
    required String? umid,
    required _InvoiceCandidate cand,
    required Chain cfg,
    required String tokenKey,
    required int decimals,
    required String amountRaw,
    required bool adjusted,
    required int expires,
    required String name,
    required String? description,
    required String? reference,
    required String? callbackUrl,
    required _InvoiceTenancy? tenancy,
  }) async {
    final origin = transport.apiOrigin('createInvoice');
    var path = '/pay/$id';
    var registered = true;
    String? registrationError;
    try {
      final shown = await registerInvoice(
        id,
        name: name,
        description: description,
        reference: reference,
        callbackUrl: callbackUrl,
      );
      if (shown.path.isNotEmpty) path = shown.path;
    } catch (e) {
      // The invoice exists and is payable. Failing here would hide its id and
      // invite a second create, so it is returned unregistered.
      registered = false;
      registrationError = e is VarnirError ? e.message : '$e';
    }
    return CreatedInvoice(
      id: id,
      path: path,
      url: '$origin$path',
      wallets: [cand.wallet],
      address: cand.address,
      chain: cfg.alias,
      token: tokenKey,
      amount: fromRawAmount(amountRaw, decimals),
      rawAmount: amountRaw,
      amountAdjusted: adjusted,
      walletId: cand.id,
      expiresAt: expires,
      umid: umid,
      registered: registered,
      registrationError: registrationError,
      tenant: tenancy == null
          ? null
          : InvoiceTenant(
              id: tenancy.id,
              shardId: tenancy.shardId,
              fees: tenancy.fees,
            ),
    );
  }

  /// Saves the scanner's display copy of a ledger invoice this identity
  /// created.
  ///
  /// `POST /api/invoices` with `ledgerInvoiceId`: the scanner reads the
  /// invoice from the ledger, proves it was made by Varnir.Invoices `create`,
  /// and keeps the name, description, reference and webhook URL (which the
  /// ledger does not hold) beside it. The amount, asset, wallet and expiry are
  /// the ledger's, never this request's. Retried while the scanner has not yet
  /// seen a just-created invoice. Safe to call again after a refusal (a
  /// reference already in use, a bad callback URL).
  Future<RegisteredInvoice> registerInvoice(
    String invoiceId, {
    required String name,
    String? description,
    String? reference,
    String? callbackUrl,
  }) async {
    final bodyText = al.canonicalJson({
      'owner': identity,
      'ledgerInvoiceId': invoiceId,
      'name': name,
      if (description != null && description.isNotEmpty)
        'description': description,
      if (reference != null && reference.isNotEmpty) 'reference': reference,
      if (callbackUrl != null && callbackUrl.isNotEmpty)
        'callbackUrl': callbackUrl,
    });
    for (var attempt = 0; ; attempt++) {
      try {
        // Signed per attempt: the signature covers a timestamp.
        final response = await transport.apiRequest(
          'registerInvoice',
          'POST',
          '/api/invoices',
          bodyText: bodyText,
          headers: _apiAuthHeaders(_routeCreateInvoice, bodyText)
            ..['content-type'] = 'application/json',
        );
        final map = response is Map ? response : const {};
        return RegisteredInvoice(
          id: _string(map['id']) ?? invoiceId,
          path: _string(map['url']) ?? '',
        );
      } on VarnirError catch (e) {
        if (attempt >= invoiceRegisterRetries ||
            !_registerLag.hasMatch(e.message)) {
          rethrow;
        }
        await Future<void>.delayed(invoiceRegisterRetryDelay);
      }
    }
  }

  /// Cancels an open ledger invoice this identity created (Varnir.Invoices
  /// `cancel`).
  ///
  /// Reads the invoice from the ledger for its wallet, builds and signs the
  /// cancel locally and sends it. The amount is free again at once. A refusal
  /// that follows a node that timed out re-reads the invoice: cancelled by us
  /// means done, paid or expired is ALREADY_SETTLED, anything else is
  /// OUTCOME_UNKNOWN. The scanner's display copy follows from the ledger's
  /// invoice-cancelled event; nothing is sent to the scanner. NOT_FOUND (no
  /// such invoice: only an absence the read nodes agree on), NOT_OWNER
  /// (another identity made it) or ALREADY_SETTLED (it is paid, cancelled or
  /// expired already). A read that failed is a retryable NODE_UNREACHABLE,
  /// never "not found". [fixedExpireAt] fixes the transaction's `$expire`.
  Future<InvoiceCancel> cancelInvoice(
    String invoiceId, {
    int? fixedExpireAt,
  }) async {
    _requireInvoiceReads('cancelInvoice');
    final contract = _invoicesContractId();
    _requireInvoiceQuorum('cancelInvoice');
    if (!_invoiceStreamId.hasMatch(invoiceId)) {
      throw validationError(
        'cancelInvoice: the invoice id is 64 hex characters.',
      );
    }
    final read = (await _invoiceRead([invoiceId]))[invoiceId]!;
    final doc = read.doc;
    if (doc == null) {
      if (read.absent) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'invoice $invoiceId is not on the ledger (${read.why}).',
        );
      }
      // A failed read is never "not found": the invoice may be open and
      // payable.
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'invoice $invoiceId could not be read from the ledger nodes '
        '(${read.why}). Nothing was signed. Try again.',
      );
    }
    if (doc['kind'] != 'varnir.invoice') {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$invoiceId is not an invoice.',
      );
    }
    if (doc['creator'] != identity) {
      throw VarnirError(
        VarnirErrorCode.notOwner,
        'only the identity that created an invoice may cancel it.',
      );
    }
    if (doc['state'] != 'open') {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'this invoice is ${doc['state']}, not open.',
      );
    }
    final wallet = doc['wallet'];
    if (wallet is! String || !_invoiceStreamId.hasMatch(wallet)) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'the invoice names no wallet.',
      );
    }
    final tx = invoiceCancelTx(
      contract: contract,
      creator: identity,
      invoice: invoiceId,
      wallet: wallet,
      namespace: namespace,
      expire: fixedExpireAt ?? _expire(),
    );
    try {
      final res = await _submitInvoiceTx(_signed(tx));
      return InvoiceCancel(id: invoiceId, umid: res.umid);
    } on VarnirError catch (e) {
      if (!e.afterTransportFailure) rethrow;
      final fresh = (await _invoiceRead([invoiceId]))[invoiceId]!.doc;
      if (fresh != null &&
          fresh['state'] == 'cancelled' &&
          fresh['creator'] == identity) {
        final closed = fresh['closedUmid'];
        return InvoiceCancel(
          id: invoiceId,
          umid: closed is String ? closed : '',
        );
      }
      if (fresh != null &&
          (fresh['state'] == 'paid' ||
              fresh['state'] == 'expired' ||
              fresh['state'] == 'cancelled')) {
        throw VarnirError(
          VarnirErrorCode.alreadySettled,
          'this invoice is ${fresh['state']}, not open.',
          cause: e,
        );
      }
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'A cancel may have committed: a node did not answer and the next '
        'refused it. Read the invoice before trying again. The ledger said: '
        '${e.message}',
        cause: e,
      );
    }
  }

  /// Pays an open ledger invoice, hub or tenancy, from this identity's balance
  /// (Varnir.CryptoTransfer `payinvoice`): one transaction, no L1 transfer.
  /// Everything signed is read from agreed ledger nodes first and refused
  /// before signing when it cannot be paid: NOT_FOUND, ALREADY_SETTLED (not
  /// open, expired, or already paid), VALIDATION (own invoice, a held payment
  /// already reserves it), INSUFFICIENT_BALANCE (below the amount, plus the
  /// payer's own tenancy fee when tagged).
  ///
  /// A tenancy invoice names its creator's shard (`$o.invoiceTenant`, worked
  /// out as the ledger proves it) and is refused with the retryable
  /// NODE_UNREACHABLE when that shard cannot be worked out now or the tenancy
  /// cannot price the payment (an unusable fee config copy, or no
  /// invoice.service credit price).
  ///
  /// A tenancy MEMBER always pays tagged (decisions 2026-11-29 Q1, Q2):
  /// automatically for a member of the invoice's own tenancy, otherwise only
  /// with [tenantId] naming its tenancy (VALIDATION without it). A tenancy that
  /// signs every transfer itself (signing live) is TENANT_NEEDS_GATEWAY (Q5);
  /// a revoked membership of a named tenancy is TENANT_NOT_MEMBER (no
  /// membership lease: expires is not read). A payment that names a
  /// tenancy and would need a co-signer's or the treasury's approval, or a
  /// tagged one from a key with a spending policy, is VALIDATION (Q4), except
  /// (M-B) a member's TAGGED payment once tag-free tenancy fees are on
  /// ([VarnirTransfers.readTagFreeFeesOn], read fresh just before signing; any
  /// failure reads OFF): the ledger then enforces the policy, and one that
  /// needs approval is raised as a proposal with the payer's tenancy fee held
  /// in escrow (`proposal.tenantFee`; [VarnirClient.confirmTransfer] confirms
  /// it). An untagged payment of a tenancy invoice that needs approval is
  /// refused either way.
  /// [asMember] `refuse` is for a surface that cannot name a tenancy.
  ///
  /// The ledger switch `payInvoice.enabled` is off until it is switched on:
  /// the ledger refuses until then (not yet proven live). A lost reply
  /// re-reads the invoice: paid by this identity is ALREADY_SETTLED, anything
  /// else OUTCOME_UNKNOWN. `send` never routes here.
  Future<InvoicePayment> payInvoice(
    String invoiceId, {
    int? fixedExpireAt,
    String? tenantId,
    PayInvoiceAsMember asMember = PayInvoiceAsMember.allow,
  }) async {
    final contract = _requireContract(
      'payInvoice',
      transferContract,
      'transferContract',
    );
    _requireInvoiceReads('payInvoice');
    _requireInvoiceQuorum('payInvoice');
    if (!_invoiceStreamId.hasMatch(invoiceId)) {
      throw validationError('payInvoice: the invoice id is 64 hex characters.');
    }
    if (tenantId != null && !_invoiceStreamId.hasMatch(tenantId)) {
      throw validationError(
        "payInvoice: tenantId is the tenancy master's 64-hex stream id.",
      );
    }
    final reads = await _invoiceRead([invoiceId, identity]);
    final read = reads[invoiceId]!;
    final doc = read.doc;
    if (doc == null) {
      if (read.absent) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'invoice $invoiceId is not on the ledger (${read.why}).',
        );
      }
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'invoice $invoiceId could not be read from the ledger nodes '
        '(${read.why}). Nothing was signed. Try again.',
      );
    }
    final now = invoiceNowMs();
    final check = payInvoiceDocProblem(
      invoiceId,
      identity,
      doc,
      now,
      tenancy: true,
    );
    if (check.refusal != null) {
      throw VarnirError(check.refusal!.code, check.refusal!.message);
    }
    final fields = check.fields!;
    // The wallet's index must list this invoice, unreserved: otherwise the
    // ledger refuses (a held payment is in flight).
    final walletDoc = (await _invoiceRead([fields.wallet]))[fields.wallet]!.doc;
    final payerDoc = reads[identity]!.doc;
    final funds = payInvoiceFundsProblem(
      invoiceId,
      fields,
      walletDoc,
      payerDoc,
    );
    if (funds != null) throw VarnirError(funds.code, funds.message);
    final expire = fixedExpireAt ?? _expire();

    // The payer's tenancy (Q1, Q2): a member always pays tagged. `at`: the
    // latest the payment can reach the ledger.
    final at = now > expire ? now : expire;
    if (asMember == PayInvoiceAsMember.refuse) {
      final here = payInvoiceMemberHereProblem(payerDoc, at);
      if (here != null) throw VarnirError(here.code, here.message);
    }
    var who = payInvoicePayerTenancy(
      doc,
      identity,
      payerDoc,
      at,
      named: tenantId,
    );
    if (who.lookup != null) {
      final r = (await _invoiceRead([who.lookup!]))[who.lookup!]!;
      if (r.doc == null && !r.absent) {
        throw VarnirError(
          VarnirErrorCode.nodeUnreachable,
          "The tenancy ${who.lookup} this identity's membership record names "
          'could not be read from the ledger nodes '
          '(${r.why.isEmpty ? 'no answer' : r.why}). Nothing was signed. Try '
          'again.',
        );
      }
      who = payInvoicePayerTenancy(
        doc,
        identity,
        payerDoc,
        at,
        named: tenantId,
        recordMasterGiven: true,
        recordMaster: r.doc,
      );
    }
    if (who.error != null) {
      throw VarnirError(who.error!.code, who.error!.message);
    }
    ({
      String tenantId,
      Map<String, dynamic> master,
      Map<String, dynamic>? parent,
    })?
    member;
    if (who.tenantId != null) {
      final tid = who.tenantId!;
      final master = await _payTenancyMaster(tid);
      final tm = payerDoc?['tm'];
      final rb = master['revokedBefore'];
      final revokedBefore = rb is int ? rb : 0;
      // A member of the invoice's own tenancy whose record that tenancy has
      // revoked is no member: it pays untagged. A named tenancy is checked in
      // full when the payment is built.
      final issued = tm is Map ? tm['issued'] : null;
      if (who.named || (issued is int && issued > revokedBefore)) {
        if (_truthyJson(master['suspended'])) {
          throw VarnirError(
            VarnirErrorCode.contractRejected,
            payInvoiceSuspendedMessage(tid),
          );
        }
        final String mode;
        try {
          mode = signingMode(master);
        } on StateError catch (e) {
          throw validationError('${e.message}. Nothing was signed.');
        }
        if (mode != 'membership') {
          throw VarnirError(
            VarnirErrorCode.tenantNeedsGateway,
            'This identity belongs to tenancy $tid, which signs every '
            'transfer itself (signing live): a tagged invoice payment needs '
            "that tenancy's own signature, and its gateway cannot pay "
            'invoices, so this invoice cannot be paid from the balance. Pay '
            'its address on L1. Nothing was signed.',
          );
        }
        final parentId = master['parentId'];
        member = (
          tenantId: tid,
          master: master,
          parent: parentId is String ? await _payTenancyMaster(parentId) : null,
        );
      }
    }

    // The invoice's tenancy: the creator's shard, and whether the ledger can
    // price the payment now.
    String? invoiceTenant;
    String? invoiceFamily;
    if (fields.kind == PayInvoiceKind.tenancy) {
      final shard = await _payInvoiceShard(fields.tenantId!, fields.creator);
      final why = invoiceUnpriceable(shard.state, fields.tenantId!, at);
      if (why != null) {
        throw VarnirError(
          VarnirErrorCode.nodeUnreachable,
          "The invoice's tenancy cannot price this payment now ($why): the "
          'ledger would refuse it, and a ledger payment cannot wait. Retry '
          "after the tenancy's next sync, or pay the invoice's address on L1. "
          'Nothing was signed.',
        );
      }
      invoiceTenant = shard.id;
      // A tenancy's family root enters it: a sub-tenancy's copy names its parent.
      final copy = shard.state['copy'];
      final parentId = copy is Map ? copy['parentId'] : null;
      invoiceFamily = parentId is String && _invoiceStreamId.hasMatch(parentId)
          ? parentId
          : fields.tenantId;
    }

    // Q4: a payment that names a tenancy is never raised for approval.
    if (member != null || fields.kind == PayInvoiceKind.tenancy) {
      PayInvoiceKey? key;
      try {
        final own = await _ownLedgerKey();
        if (own != null) {
          key = PayInvoiceKey(
            stake: own.stake,
            hash: _ownKeyHash(),
            policy: own.policy,
          );
        }
      } on VarnirError catch (e) {
        throw VarnirError(
          VarnirErrorCode.nodeUnreachable,
          "This key's authority on the identity could not be read, so whether "
          'the payment needs approval is unknown. Nothing was signed. Try '
          'again.',
          cause: e,
        );
      }
      final give = (
        network: fields.network,
        token: fields.token,
        amount: fields.amount,
      );
      var approval = payInvoiceApprovalProblem(
        payerDoc,
        key,
        give,
        tagged: member != null,
        tenancyInvoice: fields.kind == PayInvoiceKind.tenancy,
      );
      // M-B: a member's tagged payment the switch-off rule refuses is checked
      // again once the switch reads on (fresh, just before signing; any
      // failure reads off and keeps the refusal). The owner key's direct
      // payment is never refused here, so it never reads the switch.
      if (approval != null &&
          member != null &&
          key != null &&
          await readTagFreeFeesOn(fresh: true)) {
        approval = payInvoiceApprovalProblem(
          payerDoc,
          key,
          give,
          tagged: true,
          tenancyInvoice: fields.kind == PayInvoiceKind.tenancy,
          tagFreeOn: true,
        );
      }
      if (approval != null) {
        throw VarnirError(approval.code, approval.message);
      }
    }

    final Json tx;
    var payerFee = '0';
    String? payerShard;
    String? entryLabel = invoiceFamily;
    if (member != null) {
      final built = memberPayInvoiceTx(
        contract: contract,
        payer: identity,
        invoice: invoiceId,
        wallet: fields.wallet,
        creator: fields.creator,
        network: fields.network,
        token: fields.token,
        amount: fields.amount,
        namespace: namespace,
        expire: expire,
        tenantId: member.tenantId,
        master: member.master,
        parent: member.parent,
        payerState: payerDoc,
        now: now,
        invoiceTenant: invoiceTenant,
      );
      tx = built.tx;
      payerFee = built.quote.fee;
      payerShard = built.shardId;
      // Routed by the payer's tenancy family: the tag writes its shard (the
      // invoice's shard may be another family's).
      entryLabel = built.entryLabel;
      final feesProblem = payInvoiceFundsProblem(
        invoiceId,
        fields,
        walletDoc,
        payerDoc,
        payerFee: payerFee,
      );
      if (feesProblem != null) {
        throw VarnirError(feesProblem.code, feesProblem.message);
      }
    } else {
      tx = invoicePayTx(
        contract: contract,
        payer: identity,
        invoice: invoiceId,
        wallet: fields.wallet,
        creator: fields.creator,
        network: fields.network,
        token: fields.token,
        amount: fields.amount,
        namespace: namespace,
        expire: expire,
        invoiceTenant: invoiceTenant,
      );
    }
    final serviceFee = fields.kind == PayInvoiceKind.tenancy
        ? invoiceServiceFee(fields.fees, fields.amount)
        : '0';
    final SendResult sent;
    try {
      sent = await _submitTransfer(
        tx,
        'l2',
        entry: entryLabel == null
            ? null
            : (nodes: ledgerNodes, label: entryLabel),
      );
    } on VarnirError catch (e) {
      if (!e.afterTransportFailure) rethrow;
      final fresh = (await _invoiceRead([invoiceId]))[invoiceId]!.doc;
      if (fresh != null &&
          fresh['state'] == 'paid' &&
          fresh['paidBy'] == identity) {
        throw VarnirError(
          VarnirErrorCode.alreadySettled,
          'this invoice was paid by this identity.',
          cause: e,
        );
      }
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'A payment may have committed: a node did not answer and the next '
        'refused it. Read the invoice before paying again. The ledger said: '
        '${e.message}',
        cause: e,
      );
    }
    if (sent.umid == null && !sent.held) {
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'The ledger accepted the payment but returned no transaction id to '
        'track it by.',
      );
    }
    if (sent.umid != null && sent.umid!.isEmpty) {
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'The ledger accepted the payment but returned no transaction id to '
        'track it by.',
      );
    }
    return InvoicePayment(
      invoiceId: invoiceId,
      umid: sent.umid,
      hold: sent.hold,
      proposalId: sent.proposalId,
      serviceFee: serviceFee,
      payerFee: payerFee,
      shardIds: {'invoice': ?invoiceTenant, 'payer': ?payerShard},
    );
  }

  /// A tenancy master read with the agreed invoice read; nothing is signed
  /// when it fails.
  Future<Map<String, dynamic>> _payTenancyMaster(String tenantId) async {
    final read = (await _invoiceRead([tenantId]))[tenantId]!;
    final master = read.doc;
    if (master == null) {
      if (read.absent) {
        throw VarnirError(
          VarnirErrorCode.tenantReadFailed,
          'The tenancy $tenantId is not on the ledger nodes (${read.why}). '
          'Nothing was signed.',
        );
      }
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'The tenancy $tenantId could not be read from the ledger nodes '
        '(${read.why.isEmpty ? 'no answer' : read.why}). Nothing was signed. '
        'Try again.',
      );
    }
    if (master['kind'] != 'varnir.tenant' || master['tenantId'] != tenantId) {
      throw VarnirError(
        VarnirErrorCode.tenantReadFailed,
        '$tenantId is not a tenancy stream. Nothing was signed.',
      );
    }
    return master;
  }

  /// The `$o.invoiceTenant` a confirm of a `payinvoice` proposal must name
  /// (Varnir.CryptoTransfer re-runs every invoice check at the confirm): the
  /// invoice creator's shard of its tenancy, worked out now from the agreed
  /// read, as [payInvoice] works it out; null for a hub invoice, and for a
  /// malformed tenancy one. The proposal does not record it: a reshard since
  /// the raise moves it. Nothing is signed; a read that fails is the
  /// retryable NODE_UNREACHABLE.
  Future<String?> _confirmInvoiceTenant(String invoiceId) async {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(invoiceId)) {
      throw validationError(
        'confirmTransfer: the proposal records no valid invoice id.',
      );
    }
    _requireInvoiceQuorum('confirmTransfer');
    final read = (await _invoiceRead([invoiceId]))[invoiceId]!;
    final doc = read.doc;
    if (doc == null) {
      if (read.absent) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'invoice $invoiceId is not on the ledger (${read.why}). Nothing was '
          'signed.',
        );
      }
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'invoice $invoiceId could not be read from the ledger nodes '
        '(${read.why.isEmpty ? 'no answer' : read.why}). Nothing was signed. '
        'Try again.',
      );
    }
    if (invoiceTenancyOf(doc) != PayInvoiceKind.tenancy) return null;
    final creator = doc['creator'];
    if (creator is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(creator)) {
      throw validationError(
        'the invoice names no creator. Nothing was signed.',
      );
    }
    return (await _payInvoiceShard(doc['tenantId'] as String, creator)).id;
  }

  /// The invoice creator's shard of [tenantId] ([invoiceCreatorShard] over
  /// agreed reads). A stream no agreeing nodes could read, or shard copies that
  /// do not settle on one shard (a reshard in flight), is the retryable
  /// NODE_UNREACHABLE.
  Future<InvoiceShard> _payInvoiceShard(String tenantId, String creator) async {
    String? unreadable;
    Future<Map<String, dynamic>?> readStream(String id) async {
      final r = (await _invoiceRead([id]))[id]!;
      if (r.doc == null && !r.absent) {
        unreadable = r.why.isEmpty ? 'no answer' : r.why;
      }
      return r.doc;
    }

    try {
      return await invoiceCreatorShard(tenantId, creator, readStream);
    } catch (e) {
      final why = unreadable != null
          ? 'a stream could not be read from the ledger nodes: $unreadable'
          : (e is InvoiceShardError ? e.message : '$e');
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        "The invoice's tenancy shard for its creator could not be worked out "
        '($why), so the payment cannot name it. Nothing was signed. Retry '
        "later, or pay the invoice's address on L1.",
        cause: e,
      );
    }
  }
}
