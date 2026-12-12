part of 'client.dart';

// scanner-web's route tags, verbatim from its own constants. A FIXED
// LITERAL, never derived from the URL being called: the tag is part of the
// signed message, so a signature captured from one route cannot be replayed
// against another. Note ':id' - the tag carries the route's SHAPE.
const String _routeCreateInvoice = 'POST /api/invoices';
const String _routeListInvoices = 'GET /api/users/:id/invoices';
const String _routeGetWebhook = 'GET /api/users/:id/webhook';
const String _routeSetWebhook = 'PUT /api/users/:id/webhook';
const String _routeDeleteWebhook = 'DELETE /api/users/:id/webhook';
const String _routeWithdrawalSpeed = 'POST /api/withdrawals/speed';

/// How long `createScannerInvoice(newWallets: ...)` waits before re-sending an
/// invoice the API refused because a just-created wallet is not in its
/// wallet index yet. Mutable only so tests can shorten it; not exported.
Duration invoiceWalletRetryDelay = const Duration(milliseconds: 1500);

/// How many times that refusal is retried before it is surfaced.
const int _invoiceWalletRetries = 10;

final RegExp _walletNotIndexedYet = RegExp(
  'every wallet must belong to this identity',
  caseSensitive: false,
);

/// A request for payment this identity has raised.
class VarnirInvoice {
  const VarnirInvoice({
    required this.id,
    this.owner,
    required this.walletIds,
    this.address,
    this.name,
    this.description,
    this.reference,
    this.amount,
    this.currency,
    this.callbackUrl,
    this.createdAt,
    required this.paid,
  });

  final String id;
  final String? owner;

  /// Every wallet it can be paid on. A payment into any of them settles it.
  final List<String> walletIds;

  /// The first wallet's L1 address, resolved server-side.
  final String? address;
  final String? name;
  final String? description;
  final String? reference;

  /// A human decimal string.
  final String? amount;

  /// "native", or a token's L1 contract address.
  final String? currency;
  final String? callbackUrl;

  /// Milliseconds since the epoch.
  final int? createdAt;

  /// True once confirmed deposits cover [amount].
  final bool paid;
}

/// A freshly raised invoice - always unpaid. Poll [VarnirCommerce.getInvoice]
/// to learn it was paid.
///
/// Both [VarnirLedgerInvoices.createInvoice] (the invoice is on the ledger)
/// and [VarnirCommerce.createScannerInvoice] (scanner only) return one. The
/// fields from [address] on are the ledger invoice's and are null (and
/// [amountAdjusted] false) for a scanner-only invoice.
class CreatedInvoice {
  const CreatedInvoice({
    required this.id,
    required this.path,
    required this.url,
    this.wallets,
    this.address,
    this.chain,
    this.token,
    this.amount,
    this.rawAmount,
    this.amountAdjusted = false,
    this.walletId,
    this.expiresAt,
    this.umid,
    this.registered = true,
    this.registrationError,
    this.tenant,
  });

  final String id;

  /// The hosted page's path on the API origin.
  final String path;

  /// The full hosted payment page.
  final String url;

  /// The wallets created for this invoice, when it was raised with
  /// `newWallets` - their [VarnirWallet.address] is what the payer pays
  /// into. Null otherwise.
  final List<VarnirWallet>? wallets;

  /// Where the payer pays: the invoice wallet's L1 address, as the LEDGER's
  /// agreed state of that wallet says it (never the gateway's listing).
  final String? address;

  /// The chain alias ("niles").
  final String? chain;

  /// `#native`, or the token's registry address.
  final String? token;

  /// What the payer must pay, as a human decimal. The RETURNED amount: when
  /// [amountAdjusted] is true it is not the one asked for.
  final String? amount;

  /// [amount] in smallest units (a decimal string, up to 30 digits).
  final String? rawAmount;

  /// True when `onAmountTaken: AmountTakenMode.nextFree` moved the amount up
  /// to the next free one.
  final bool amountAdjusted;

  /// The wallet the invoice is paid to.
  final String? walletId;

  /// The invoice's expiry on the ledger, ms since the epoch.
  final int? expiresAt;

  /// The creating transaction.
  final String? umid;

  /// False when the invoice exists on the ledger but the scanner refused (or
  /// could not take) its display copy: see [registrationError] and
  /// [VarnirLedgerInvoices.registerInvoice].
  final bool registered;
  final String? registrationError;

  /// A tenancy (member-signed) invoice: the tenancy, the member's shard and
  /// the fee terms signed into it. Null for a hub invoice.
  final InvoiceTenant? tenant;
}

/// The tenancy of a member-signed invoice ([CreatedInvoice.tenant]).
class InvoiceTenant {
  const InvoiceTenant({
    required this.id,
    required this.shardId,
    required this.fees,
  });

  /// The tenancy's master stream id.
  final String id;

  /// The member's shard stream, named as `$o.tenant`.
  final String shardId;

  /// `{service: {bps, min, flat}, deposit: {...} or null}`, as
  /// [invoiceTermsFor] gives them.
  final Map<String, dynamic> fees;
}

/// Brand-new wallets for one invoice - see [VarnirCommerce.createScannerInvoice].
class NewInvoiceWallets {
  const NewInvoiceWallets({required this.chains, this.keyMethod = 'standard'});

  /// One chain per new wallet, e.g. `['sep', 'niles']`. A chain named twice
  /// (by alias or ledger code) gets one wallet.
  final List<String> chains;

  /// The kind of key the new wallets use, as in
  /// [VarnirWallets.createWallet].
  final String keyMethod;
}

/// This identity's default deposit-notification callback.
class WebhookSettings {
  const WebhookSettings({this.callbackUrl, this.secret});

  /// Null until [VarnirCommerce.setWebhookUrl] has been called once.
  final String? callbackUrl;

  /// Signs delivered payloads - see [verifyWebhookSignature]. Generated
  /// once, and never rotated by a later URL change.
  final String? secret;
}

extension VarnirCommerce on VarnirClient {
  /// The signed headers scanner-web's authenticated routes expect.
  ///
  /// The signed message is `<routeTag>\n<timestamp>\n<bodyText>`. The public
  /// key goes on the wire UNCHANGED - tagged for a post-quantum key - because
  /// the server reads the key's type off that header to pick the verifier.
  ///
  /// Signed with the key [useApiKey] attached, if any, else this identity's
  /// own key. [ownKey] forces the identity's own key: the owner-only routes
  /// (wallet checks, the payout speed record) derive the identity from the
  /// signing key and refuse any other.
  Map<String, String> _apiAuthHeaders(
    String routeTag,
    String bodyText, {
    bool ownKey = false,
  }) {
    final key = ownKey ? null : _apiKey;
    final timestamp = '${DateTime.now().millisecondsSinceEpoch}';
    return {
      'X-Varnir-Api-Key': key?.publicKey ?? publicKey,
      'X-Varnir-Timestamp': timestamp,
      'X-Varnir-Signature': signPayload(
        '$routeTag\n$timestamp\n$bodyText',
        key?.privateKey ?? privateKey,
      ),
    };
  }

  /// Signs every later API request (invoices, webhooks) with [keyPair], a
  /// separate off-ledger key added with
  /// `addKey(publicKey, role: KeyRole.offledger, scopes: ...)`, instead of
  /// this identity's own key.
  ///
  /// EVERY later API call on this client is then scoped by that key's
  /// scopes, including ones unrelated to why it was attached. Ledger writes,
  /// wallet checks and the payout speed record still sign with the
  /// identity's own key. [useOwnKey] switches back. Refuses a half key pair.
  void useApiKey(KeyPair keyPair) {
    if (keyPair.privateKey.isEmpty || keyPair.publicKey.isEmpty) {
      throw validationError(
        'useApiKey needs both halves of the key pair (privateKey and '
        'publicKey).',
      );
    }
    _apiKey = keyPair;
  }

  /// Goes back to signing API requests with this identity's own key. It does
  /// NOT withdraw the attached key: it stays an authority on the identity
  /// until removeKey.
  ///
  /// A Dart client always holds its identity's key (VarnirClientOptions
  /// requires one), so unlike the reference this never refuses.
  void useOwnKey() {
    _apiKey = null;
  }

  /// Raises an invoice with the SCANNER ONLY - a SIGNED API write. The invoice
  /// is not on the ledger. This is the explicit fallback for a network that
  /// has no Varnir.Invoices contract; where there is one, use
  /// [VarnirLedgerInvoices.createInvoice]. (Before the ledger invoices
  /// existed this call was named `createInvoice`.)
  ///
  /// `owner` is in the body and REQUIRED: the route checks the signature
  /// against it. The body is built ONCE and that exact string is signed and
  /// sent - a re-serialised object comes back as a 401 that reads like a bad
  /// key.
  ///
  /// Give either [wallets] (ids of this identity's own wallets) or
  /// [newWallets], not both. [newWallets] gives the invoice its own
  /// brand-new wallets, one per distinct chain, claimed and assigned to this
  /// identity first in one AssignOwner transaction, and returned on
  /// [CreatedInvoice.wallets]. Since a payment only matches its own wallet's
  /// invoices, two open invoices for the same amount never get mixed up. The
  /// wallets stay yours and count towards your plan's wallet allowance even
  /// if the invoice is then refused. With currency 'native' only one chain is
  /// allowed.
  Future<CreatedInvoice> createScannerInvoice({
    List<String>? wallets,
    NewInvoiceWallets? newWallets,
    required String name,
    required String amount,
    String currency = 'native',
    String? description,
    String? reference,
    String? callbackUrl,
  }) async {
    if (wallets != null && newWallets != null) {
      throw validationError('Give either wallets or newWallets, not both.');
    }
    final created = newWallets == null
        ? null
        : await _createInvoiceWallets(newWallets, currency);
    final walletIds = created == null
        ? (wallets ?? const <String>[])
        : [for (final w in created) w.id];
    if (walletIds.isEmpty) {
      throw validationError('createScannerInvoice needs at least one wallet');
    }
    final bodyText = al.canonicalJson({
      'owner': identity,
      'walletIds': walletIds,
      'name': name,
      'amount': amount,
      'currency': currency,
      // Absent, not empty: an optional field left out is left out here too.
      if (description != null && description.isNotEmpty)
        'description': description,
      if (reference != null && reference.isNotEmpty) 'reference': reference,
      if (callbackUrl != null && callbackUrl.isNotEmpty)
        'callbackUrl': callbackUrl,
      // Marks the wallets as this invoice's own (the scanner records them as
      // invoice wallets, and refuses one any other invoice already uses).
      if (created != null) 'newWallets': true,
    });
    // Each attempt is signed afresh: the signature covers a timestamp.
    Future<Object?> post() => transport.apiRequest(
      'createScannerInvoice',
      'POST',
      '/api/invoices',
      bodyText: bodyText,
      headers: _apiAuthHeaders(_routeCreateInvoice, bodyText)
        ..['content-type'] = 'application/json',
    );
    Object? response;
    for (var attempt = 0; ; attempt++) {
      try {
        response = await post();
        break;
      } on VarnirError catch (e) {
        // Only for wallets created just now: the API checks ownership in its
        // wallet index, which is fed asynchronously, so a brand-new wallet
        // can be refused for a few seconds. Existing wallets never retry.
        if (created == null ||
            attempt >= _invoiceWalletRetries ||
            !_walletNotIndexedYet.hasMatch(e.message)) {
          rethrow;
        }
        await Future<void>.delayed(invoiceWalletRetryDelay);
      }
    }
    final id = response is Map ? _string(response['id']) : null;
    final url = response is Map ? _string(response['url']) : null;
    if (id == null || id.isEmpty || url == null || url.isEmpty) {
      throw validationError(
        'the API accepted the invoice but returned no id or URL for it',
      );
    }
    return CreatedInvoice(
      id: id,
      path: url,
      url: '${transport.apiOrigin('createScannerInvoice')}$url',
      wallets: created,
    );
  }

  /// The fresh wallets for `createScannerInvoice(newWallets: ...)`: one per
  /// distinct chain, all assigned in ONE AssignOwner transaction signed by
  /// this identity (see `_claimAndAssign`). The shape is checked before
  /// anything is claimed, so an obviously invalid request uses up no wallets.
  Future<List<VarnirWallet>> _createInvoiceWallets(
    NewInvoiceWallets spec,
    String currency,
  ) async {
    final seen = <String>{};
    final chains = <String>[];
    for (final chain in spec.chains) {
      final cfg = chainConfig(chain);
      if (cfg == null) throw validationError('Unknown chain "$chain"');
      if (seen.add(cfg.ledgerCode)) chains.add(chain);
    }
    if (chains.isEmpty) {
      throw validationError('newWallets needs at least one chain.');
    }
    if (currency == 'native' && chains.length > 1) {
      throw validationError(
        "A native-coin invoice belongs to one network - give one chain, or use currency 'USDT'.",
      );
    }
    return _claimAndAssign([
      for (final chain in chains) (chain: chain, keyMethod: spec.keyMethod),
    ]);
  }

  /// Every invoice this identity has raised, each with its paid status.
  ///
  /// SIGNED: identity ids are public, so an unsigned read would hand any
  /// caller a merchant's invoices. A refusal comes back classified (e.g.
  /// SCOPE_DENIED) from the server's own message.
  Future<List<VarnirInvoice>> listInvoices() async {
    final rows = await transport.apiRequest(
      'listInvoices',
      'GET',
      '/api/users/${encodePathSegment(identity)}/invoices',
      headers: _apiAuthHeaders(_routeListInvoices, ''),
    );
    final out = <VarnirInvoice>[];
    if (rows is! List) return out;
    for (final row in rows) {
      if (row is! Map) continue;
      // wallet_ids is the multi-wallet form; wallet_id is what older rows
      // carried.
      final ids = <String>[];
      final multi = _string(row['wallet_ids']);
      if (multi != null && multi.isNotEmpty) {
        ids.addAll(multi.split(',').where((id) => id.isNotEmpty));
      } else if ((_string(row['wallet_id']) ?? '').isNotEmpty) {
        ids.add(row['wallet_id'] as String);
      }
      out.add(
        VarnirInvoice(
          id: _string(row['id']) ?? '',
          owner: _string(row['owner']),
          walletIds: ids,
          address: _string(row['address']),
          name: _string(row['name']),
          description: _string(row['description']),
          reference: _string(row['reference']),
          amount: _string(row['amount']),
          currency: _string(row['currency']),
          callbackUrl: _string(row['callback_url']),
          createdAt: row['created_at'] is num
              ? (row['created_at'] as num).toInt()
              : null,
          paid: row['paid'] == true || row['paid'] == 1,
        ),
      );
    }
    return out;
  }

  /// One invoice by id, or null. THERE IS NO SINGLE-INVOICE ROUTE: this is
  /// [listInvoices] filtered here - worth knowing before polling it.
  Future<VarnirInvoice?> getInvoice(String id) async {
    for (final invoice in await listInvoices()) {
      if (invoice.id == id) return invoice;
    }
    return null;
  }

  /// This identity's default deposit callback. SIGNED: the answer carries
  /// the signing secret.
  Future<WebhookSettings> getWebhookSettings() => _webhookRequest(
    'getWebhookSettings',
    'GET',
    null,
    _apiAuthHeaders(_routeGetWebhook, ''),
  );

  /// Sets or replaces the global default callback, delivered for any deposit
  /// without a more specific per-invoice callback.
  Future<WebhookSettings> setWebhookUrl(String callbackUrl) {
    final bodyText = al.canonicalJson({'callbackUrl': callbackUrl});
    return _webhookRequest(
      'setWebhookUrl',
      'PUT',
      bodyText,
      _apiAuthHeaders(_routeSetWebhook, bodyText)
        ..['content-type'] = 'application/json',
    );
  }

  /// Removes the global default callback. Per-invoice callbacks are
  /// unaffected.
  Future<void> deleteWebhookUrl() async {
    await transport.apiRequest(
      'deleteWebhookUrl',
      'DELETE',
      '/api/users/${encodePathSegment(identity)}/webhook',
      headers: _apiAuthHeaders(_routeDeleteWebhook, ''),
    );
  }

  Future<WebhookSettings> _webhookRequest(
    String action,
    String method,
    String? bodyText,
    Map<String, String> headers,
  ) async {
    final body = await transport.apiRequest(
      action,
      method,
      '/api/users/${encodePathSegment(identity)}/webhook',
      bodyText: bodyText,
      headers: headers,
    );
    final map = body is Map ? body : const {};
    return WebhookSettings(
      callbackUrl: _string(map['callback_url']),
      secret: _string(map['secret']),
    );
  }
}
