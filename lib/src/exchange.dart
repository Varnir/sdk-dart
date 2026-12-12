part of 'client.dart';

// The exchange: resting orders signed off-ledger, and the atomic two-leg swap
// that settles them. Both sides of a trade are balances on the same ledger,
// so nothing is pooled, nothing is staked, and no third party ever holds both
// sides. A matcher can carry an order but never alter it: Varnir.Swap
// verifies the maker's signature in-contract.

/// The taker's default tolerance on a market order: 0.5%.
const int defaultMarketSlippageBps = 50;
const int _bpsDenominator = 10000;

final RegExp _decimalInteger = RegExp(r'^[0-9]+$');
final RegExp _hexString = RegExp(r'^(0x)?[0-9a-fA-F]+$');

/// One asset at one amount, in on-ledger form.
class AssetAmount {
  const AssetAmount({
    required this.network,
    required this.token,
    required this.amount,
  });

  factory AssetAmount.fromJson(Map json) => AssetAmount(
    network: '${json['network']}',
    token: '${json['token']}',
    amount: '${json['amount']}',
  );

  /// The ledger's own code, e.g. "TRX-NILE".
  final String network;

  /// The L2 PARTITION KEY - a normalised contract address, or "#native".
  final String token;

  /// Raw smallest units, as a decimal string.
  final String amount;

  Json toJson() => {'network': network, 'token': token, 'amount': amount};
}

/// A maker's off-ledger commitment: give this, want that, until [expire].
///
/// FIELD ORDER IS THE SIGNED MESSAGE: maker, give, want, expire, salt,
/// domain - [toJson] writes exactly that. The contract re-stringifies the
/// order to verify the signature and recompute the hash.
class Order {
  const Order({
    required this.maker,
    required this.give,
    required this.want,
    required this.expire,
    required this.salt,
    required this.domainNamespace,
    required this.domainContract,
  });

  factory Order.fromJson(Map json) {
    final domain = json['domain'] is Map ? json['domain'] as Map : const {};
    return Order(
      maker: '${json['maker']}',
      give: AssetAmount.fromJson(json['give'] as Map),
      want: AssetAmount.fromJson(json['want'] as Map),
      expire: (json['expire'] as num).toInt(),
      salt: '${json['salt']}',
      domainNamespace: '${domain['namespace']}',
      domainContract: '${domain['contract']}',
    );
  }

  final String maker;
  final AssetAmount give;
  final AssetAmount want;

  /// When the order stops being fillable, ms since the epoch.
  final int expire;

  /// What makes two otherwise identical orders hash differently. Supplying
  /// the same one on a retry reproduces the same bytes and hash - the
  /// idempotency handle.
  final String salt;

  /// THE REPLAY GUARD: an order signed for one deployment cannot be carried
  /// to another that happens to share the maker's key.
  final String domainNamespace;

  /// The BARE swap contract id - what the contract compares against its own
  /// id, without the @1 a transaction's `$contract` carries.
  final String domainContract;

  Order copyWith({String? maker}) => Order(
    maker: maker ?? this.maker,
    give: give,
    want: want,
    expire: expire,
    salt: salt,
    domainNamespace: domainNamespace,
    domainContract: domainContract,
  );

  Json toJson() => {
    'maker': maker,
    'give': give.toJson(),
    'want': want.toJson(),
    'expire': expire,
    'salt': salt,
    'domain': {'namespace': domainNamespace, 'contract': domainContract},
  };
}

/// An order plus the maker's signature over it and its hash.
class SignedOrder {
  const SignedOrder({
    required this.order,
    required this.sig,
    required this.orderHash,
  });

  final Order order;
  final String sig;

  /// The stable id for cancelling the order or noticing it was filled - hex
  /// SHA-256 of the order's exact signed bytes, as the contract computes it.
  final String orderHash;

  Json toJson() => {
    'order': order.toJson(),
    'sig': sig,
    'orderHash': orderHash,
  };
}

/// One resting order as a gateway serves it.
class OrderBookEntry {
  const OrderBookEntry({
    required this.order,
    this.sig,
    required this.orderHash,
    this.receivedAt,
  });

  final Order order;
  final String? sig;
  final String orderHash;

  /// Breaks price ties: earliest first.
  final int? receivedAt;
}

/// One side of an order, as a caller supplies it.
class OrderLeg {
  const OrderLeg({required this.chain, required this.amount, this.token});

  /// The alias or the ledger code.
  final String chain;

  /// A human decimal string.
  final String amount;

  /// The L1 contract address, or null for the native asset.
  final String? token;
}

/// One leg of a swap, as a caller supplies it.
class SwapLeg {
  const SwapLeg({
    required this.identity,
    required this.chain,
    required this.amount,
    this.token,
  });

  /// The party giving this asset.
  final String identity;
  final String chain;
  final String amount;
  final String? token;
}

/// One fill a market order made.
class MarketFill {
  const MarketFill({required this.umid, required this.orderHash});

  final String umid;
  final String orderHash;
}

/// What a market order actually traded.
class MarketOrderResult {
  const MarketOrderResult({
    required this.fills,
    required this.spentGive,
    required this.receivedWant,
    required this.unfilledGive,
  });

  /// 0 or 1 entries: v1 fills at most one resting order per call.
  final List<MarketFill> fills;

  /// Raw smallest units of the give asset actually spent.
  final String spentGive;

  /// Raw smallest units received, at the filled order's own exact rate.
  final String receivedWant;

  /// What was left unspent because the chosen order was smaller.
  final String unfilledGive;
}

extension VarnirExchange on VarnirClient {
  /// The book's rows as the gateway served them.
  ///
  /// `/book/orders` FIRST: on 2026-10-20 the one-segment `/orders` answered
  /// the ledger's LEVEL_NOT_FOUND without reaching the gateway's handler. An
  /// older gateway has no `/book/orders`, so `/orders` is read when that
  /// answer is not a list (or no gateway gave one).
  Future<List<Object?>> _bookRows() async {
    Object? book;
    try {
      book = await _gatewayGet('/book/orders');
    } catch (_) {
      book = null;
    }
    if (book is List) return book;
    final legacy = await _gatewayGet('/orders');
    return legacy is List ? legacy : const [];
  }

  /// The resting order book, from the first gateway that answers.
  Future<List<OrderBookEntry>> getOrderBook() async {
    final book = await _bookRows();
    final out = <OrderBookEntry>[];
    for (final row in book) {
      if (row is! Map || row['order'] is! Map) continue;
      try {
        out.add(
          OrderBookEntry(
            order: Order.fromJson(row['order'] as Map),
            sig: _string(row['sig']),
            orderHash: '${row['orderHash']}',
            receivedAt: row['receivedAt'] is num
                ? (row['receivedAt'] as num).toInt()
                : null,
          ),
        );
      } catch (_) {
        // A malformed row is not an order.
      }
    }
    return out;
  }

  /// Signs a resting order off-ledger. NO LEDGER TRANSACTION.
  ///
  /// The maker commits to [give] for [want] until [expireMs], and a taker
  /// fills it later while the maker is offline. The result is a public
  /// artifact: post it to a matcher with [postOrder], and the contract - not
  /// the matcher - verifies it at settlement.
  Future<SignedOrder> createOrder({
    required OrderLeg give,
    required OrderLeg want,
    required int expireMs,
    String? salt,
  }) async {
    final swap = swapContract;
    if (swap == null || swap.isEmpty) {
      throw validationError(
        'createOrder needs the Varnir.Swap contract id. Pass VarnirClientOptions.swapContract',
      );
    }
    final giveAsset = await _resolveAsset(give.chain, give.token, give.amount);
    final wantAsset = await _resolveAsset(want.chain, want.token, want.amount);
    // A new order's give cannot exceed what is still AVAILABLE, or one of this
    // identity's own orders is left unfillable. Advisory.
    await _assertWithinAvailable(
      giveAsset.network,
      giveAsset.token,
      giveAsset.amount,
      'createOrder',
    );

    if (salt != null && salt.isNotEmpty && !_hexString.hasMatch(salt)) {
      throw validationError(
        'createOrder: salt must be a hex string when supplied',
      );
    }
    final order = Order(
      maker: identity,
      give: AssetAmount(
        network: giveAsset.network,
        token: giveAsset.token,
        amount: giveAsset.amount,
      ),
      want: AssetAmount(
        network: wantAsset.network,
        token: wantAsset.token,
        amount: wantAsset.amount,
      ),
      expire: expireMs,
      salt: salt == null || salt.isEmpty ? _randomSalt() : salt,
      domainNamespace: namespace,
      domainContract: swap,
    );
    final canonical = al.canonicalJson(order.toJson());
    return SignedOrder(
      order: order,
      sig: signPayload(canonical, privateKey),
      orderHash: sha256.convert(utf8.encode(canonical)).toString(),
    );
  }

  /// Publishes a signed order to EVERY gateway's matcher: whichever one ends
  /// up pairing it has to already hold it. One acceptance is enough.
  ///
  /// A gateway that answers `{status: "fail"}` refused the order: its
  /// open-orders plan cap is PLAN_LIMIT (with [VarnirError.planLimit]), its
  /// approval gate (`code: APPROVAL_REQUIRED`) is TREASURY_GATED - the order
  /// needs a second key's approval, see [placeOrder]. When no gateway
  /// accepts, a plan refusal is reported first, then an approval refusal.
  ///
  /// Posted to every gateway AT ONCE, as the reference's Promise.allSettled
  /// does, so the worst case is one gateway's timeout, not their sum. A
  /// gateway that answers no 2xx, or does not answer, counts as unreachable:
  /// when every gateway failed that way it is NODE_UNREACHABLE, never a
  /// rejection.
  Future<void> postOrder(SignedOrder signed) async {
    final body = al.canonicalJson(signed.toJson());
    final outcomes = await Future.wait([
      for (final node in transport.nodes) _postOrderTo(node, body),
    ]);
    if (outcomes.any((o) => o == null)) return;
    final failures = outcomes.whereType<Object>().toList();
    for (final code in [
      VarnirErrorCode.planLimit,
      VarnirErrorCode.treasuryGated,
    ]) {
      for (final f in failures) {
        if (f is VarnirError && f.code == code) throw f;
      }
    }
    final reasons = failures.join('; ');
    if (failures.every((f) => f is! VarnirError)) {
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'no gateway accepted /order (tried ${transport.nodes.length}): $reasons',
        cause: failures.isEmpty ? null : failures.last,
      );
    }
    throw VarnirError.rejection('No gateway accepted the order. $reasons');
  }

  /// One gateway's answer to a posted order: null when it accepted, else
  /// what refused it (never thrown, so every gateway's outcome is kept).
  Future<Object?> _postOrderTo(String node, String body) async {
    try {
      final text = await transport.postTo(node, '/order', body);
      Object? parsed;
      try {
        parsed = jsonDecode(text);
      } on FormatException {
        // minigate can answer an error path in bare text.
        parsed = text;
      }
      if (parsed is Map && parsed['status'] == 'fail') {
        final refusal = parsePlanLimit(parsed);
        if (refusal != null) {
          throw VarnirError(
            VarnirErrorCode.planLimit,
            refusal.error,
            planLimit: refusal,
          );
        }
        final error = _string(parsed['error']);
        if (parsed['code'] == 'APPROVAL_REQUIRED') {
          throw VarnirError(
            VarnirErrorCode.treasuryGated,
            error == null || error.isEmpty ? 'Order needs approval' : error,
          );
        }
        throw VarnirError.rejection(
          error == null || error.isEmpty ? 'order rejected' : error,
        );
      }
      return null;
    } catch (e) {
      return e;
    }
  }

  /// Asks every gateway to re-check one order's on-ledger marker now and
  /// drop it if terminal. A propagation speed-up only: a failure costs
  /// latency and nothing else.
  Future<void> pruneOrder(String orderHash) => transport.postAll(
    '/order/prune',
    al.canonicalJson({'orderHash': orderHash}),
  );

  /// Takes a maker's resting order. THIS client is the taker.
  ///
  /// [fillAmount] takes part of the order - a portion of its WANT leg, in
  /// smallest units - at the maker's own signed rate, and must divide it
  /// evenly. [minReceive] is this taker's floor of the GIVE asset; it can
  /// only reject a fill, never improve one. A maker cannot fill its own
  /// order.
  Future<String> fillOrder(
    SignedOrder signed, {
    String? fillAmount,
    String? minReceive,
  }) async {
    final contract = _requireContract(
      'fillOrder',
      swapContract,
      'swapContract',
    );
    if (signed.order.maker == identity) {
      throw validationError(
        'You cannot fill your own order (maker and taker are the same identity)',
      );
    }
    final want = signed.order.want;
    final give = signed.order.give;
    final fillWant = fillAmount ?? want.amount;
    final fill = _requireRawAmount(fillWant, 'fillAmount');
    final wantTotal = _requireRawAmount(want.amount, "the order's want amount");
    final giveTotal = _requireRawAmount(give.amount, "the order's give amount");
    if (fill > wantTotal) {
      throw validationError(
        "fillAmount $fillWant exceeds the order's want of ${want.amount}",
      );
    }
    // give x fill must divide by want exactly, or the fill leaves
    // fractional-unit dust. The contract refuses it too; this fails fast.
    if ((giveTotal * fill) % wantTotal != BigInt.zero) {
      throw validationError(
        'A partial fill of $fillWant does not divide the order evenly (give '
        '${give.amount} / want ${want.amount}) - it would leave fractional-unit '
        'dust. Pick a fill amount where give x fill is divisible by want',
      );
    }
    if (minReceive != null && minReceive.isNotEmpty) {
      _requireRawAmount(minReceive, 'minReceive');
    }
    return _submit({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'fill',
      r'$i': {
        'taker': {
          r'$stream': identity,
          'network': want.network,
          'token': want.token,
          'amount': fill.toString(),
          if (minReceive != null && minReceive.isNotEmpty)
            'minReceive': minReceive,
        },
      },
      r'$o': {
        'maker': {
          r'$stream': signed.order.maker,
          'order': signed.order.toJson(),
          'sig': signed.sig,
        },
      },
      r'$expire': _expire(),
    });
  }

  /// Settles two resting orders against each other, with THIS client as the
  /// neutral submitter. Neither party is live; funds move only by the two
  /// verified order signatures. v1 is FULL-FILL only: the orders must be
  /// exact counterparts at the same rate.
  Future<String> matchOrders(SignedOrder a, SignedOrder b) async {
    final contract = _requireContract(
      'matchOrders',
      swapContract,
      'swapContract',
    );
    if (a.order.maker == b.order.maker) {
      throw validationError(
        'Cannot match two orders from the same identity (self-trade)',
      );
    }
    bool sameAsset(AssetAmount x, AssetAmount y) =>
        x.network == y.network && x.token == y.token;
    if (!sameAsset(a.order.give, b.order.want) ||
        !sameAsset(a.order.want, b.order.give)) {
      throw validationError(
        'Orders do not match: a.give/b.want and a.want/b.give must be the same assets',
      );
    }
    final aWant = _requireRawAmount(a.order.want.amount, 'a.want');
    final aGive = _requireRawAmount(a.order.give.amount, 'a.give');
    final bWant = _requireRawAmount(b.order.want.amount, 'b.want');
    final bGive = _requireRawAmount(b.order.give.amount, 'b.give');
    // Cross-multiplied, so the rates compare exactly.
    if (aWant * bWant != aGive * bGive) {
      throw validationError(
        'Orders do not match: different price (only same-rate orders match)',
      );
    }
    Json side(SignedOrder s) => {
      r'$stream': s.order.maker,
      'order': s.order.toJson(),
      'sig': s.sig,
    };
    return _submit({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'match',
      r'$i': {
        'submitter': {r'$stream': identity},
      },
      r'$o': {'a': side(a), 'b': side(b)},
      r'$expire': _expire(),
    });
  }

  /// Consumes one of this identity's own resting orders - an instant,
  /// provable cancel, independent of the order's expiry.
  Future<String> cancelOrder(String orderHash) async {
    final contract = _requireContract(
      'cancelOrder',
      swapContract,
      'swapContract',
    );
    final umid = await _submit({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'cancel',
      r'$i': {
        'maker': {r'$stream': identity, 'orderHash': orderHash},
      },
      r'$expire': _expire(),
    });
    // Best-effort fan-out: the cancel has committed its marker, so the order
    // can never fill; this only tells each gateway to drop it NOW.
    try {
      await pruneOrder(orderHash);
    } catch (_) {}
    return umid;
  }

  /// Builds an UNSIGNED atomic swap: [maker] gives one leg, [taker] the
  /// other. Flow: buildSwap, signSwap on each party's client, submitSwap.
  /// The legs can be on different chains - the assets never leave L2.
  Future<al.Transaction> buildSwap({
    required SwapLeg maker,
    required SwapLeg taker,
  }) async {
    final contract = _requireContract(
      'buildSwap',
      swapContract,
      'swapContract',
    );
    if (maker.identity.isEmpty || taker.identity.isEmpty) {
      throw validationError('A swap needs both a maker and a taker identity');
    }
    if (maker.identity == taker.identity) {
      throw validationError(
        'A swap needs two different identities (maker and taker cannot be the same)',
      );
    }
    final makerAsset = await _resolveAsset(
      maker.chain,
      maker.token,
      maker.amount,
    );
    final takerAsset = await _resolveAsset(
      taker.chain,
      taker.token,
      taker.amount,
    );
    // Only when the maker is THIS identity: reserved is computed for this
    // identity's own orders, so a taker building the swap does not gate it.
    if (maker.identity == identity) {
      await _assertWithinAvailable(
        makerAsset.network,
        makerAsset.token,
        makerAsset.amount,
        'buildSwap',
      );
    }
    Json leg(
      String id,
      ({String network, String token, String amount}) asset,
    ) => {
      r'$stream': id,
      'network': asset.network,
      'token': asset.token,
      'amount': asset.amount,
    };
    return al.Transaction(
      tx: {
        r'$contract': contract,
        r'$namespace': namespace,
        r'$entry': 'swap',
        r'$i': {
          'maker': leg(maker.identity, makerAsset),
          'taker': leg(taker.identity, takerAsset),
        },
        r'$expire': _expire(),
      },
    );
  }

  /// Adds THIS client's signature to a swap and returns it, to be carried to
  /// the other party and then to [submitSwap].
  al.Transaction signSwap(al.Transaction swap) {
    swap.sigs[identity] = _sign(swap.tx);
    return swap;
  }

  /// Submits a swap both parties have signed.
  ///
  /// REFUSES AN UNSIGNED SWAP rather than sending an empty `$sigs` - a
  /// well-formed transaction that authorises nothing, which the ledger
  /// refuses without mentioning the missing signature.
  Future<String> submitSwap(al.Transaction swap) async {
    if (swap.sigs.isEmpty) {
      throw validationError(
        'Refusing to submit a swap with no signatures - call signSwap on both '
        "parties' clients first. Submitting it would send an empty \$sigs, "
        'which authorises nothing',
      );
    }
    return (await transport.submit(swap)).umid;
  }

  /// Reads the book and fills the best crossing order: spend [give], get the
  /// asset on [wantChain] (and [wantToken]), now.
  ///
  /// THROWS when nothing crosses, rather than returning an empty result: a
  /// market order that traded nothing is a failure to execute, and reporting
  /// it as a zero-sized success is how a caller comes to believe it holds an
  /// asset it never bought.
  Future<MarketOrderResult> marketOrder({
    required OrderLeg give,
    required String wantChain,
    String? wantToken,
    int maxSlippageBps = defaultMarketSlippageBps,
  }) async {
    if (swapContract == null || swapContract!.isEmpty) {
      throw validationError(
        'marketOrder needs the Varnir.Swap contract id. Pass VarnirClientOptions.swapContract',
      );
    }
    if (maxSlippageBps < 0 || maxSlippageBps >= _bpsDenominator) {
      throw validationError(
        'maxSlippageBps must be in [0, 10000) (basis points, 10000 = 100%)',
      );
    }
    final giveAsset = await _resolveAsset(give.chain, give.token, give.amount);
    final wantNetwork = toLedgerCode(wantChain);
    final wantKey = wantToken == null || wantToken.isEmpty
        ? '#native'
        : normaliseTokenAddress(wantToken);
    final budget = _requireRawAmount(giveAsset.amount, 'the give amount');

    final now = DateTime.now().millisecondsSinceEpoch;
    final candidates = [
      for (final entry in await getOrderBook())
        if (entry.order.maker != identity &&
            entry.order.expire > now &&
            entry.order.want.network == giveAsset.network &&
            entry.order.want.token == giveAsset.token &&
            entry.order.give.network == wantNetwork &&
            entry.order.give.token == wantKey)
          entry,
    ];
    if (candidates.isEmpty) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'No crossing liquidity available: no resting order gives '
        '$wantNetwork/$wantKey for ${giveAsset.network}/${giveAsset.token}',
      );
    }
    // Best price for the taker first - most give per want - cross-multiplied
    // so no division rounds the ranking. Ties: earliest received.
    final ranked = [...candidates];
    _stableSort(ranked, (a, b) {
      final cross =
          _big(a.order.give.amount) * _big(b.order.want.amount) -
          _big(b.order.give.amount) * _big(a.order.want.amount);
      if (cross != BigInt.zero) return cross > BigInt.zero ? -1 : 1;
      return (a.receivedAt ?? 0).compareTo(b.receivedAt ?? 0);
    });

    var sawUnsigned = false;
    var sawRaced = false;
    for (final candidate in ranked) {
      final sig = candidate.sig;
      if (sig == null || sig.isEmpty) {
        sawUnsigned = true;
        continue;
      }
      final orderGive = _big(candidate.order.give.amount);
      final orderWant = _big(candidate.order.want.amount);
      if (orderWant <= BigInt.zero) continue;
      // The smallest want increment that divides the order evenly.
      final step = orderWant ~/ orderGive.gcd(orderWant);
      final capped = budget < orderWant ? budget : orderWant;
      final fillWant = (capped ~/ step) * step;
      if (fillWant <= BigInt.zero) continue;
      final fillGive = orderGive * fillWant ~/ orderWant;
      final minReceive =
          fillGive *
          BigInt.from(_bpsDenominator - maxSlippageBps) ~/
          BigInt.from(_bpsDenominator);
      try {
        final umid = await fillOrder(
          SignedOrder(
            order: candidate.order,
            sig: sig,
            orderHash: candidate.orderHash,
          ),
          fillAmount: fillWant.toString(),
          minReceive: minReceive.toString(),
        );
        return MarketOrderResult(
          fills: [MarketFill(umid: umid, orderHash: candidate.orderHash)],
          spentGive: fillWant.toString(),
          receivedWant: fillGive.toString(),
          unfilledGive: (budget - fillWant).toString(),
        );
      } on VarnirError catch (e) {
        // Consumed between the book read and this fill: try the next best.
        if (e.code != VarnirErrorCode.alreadySettled) rethrow;
        sawRaced = true;
      }
    }
    if (sawRaced) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'Crossing liquidity for $wantNetwork/$wantKey existed, but every '
        'fillable order was consumed before this market order could take it - '
        'the book raced us. Retry against the refreshed book',
      );
    }
    if (sawUnsigned) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        "Crossing liquidity exists for $wantNetwork/$wantKey, but the gateway's "
        'book carried no maker signature for any of it, so it cannot be filled directly',
      );
    }
    throw validationError(
      'Crossing orders exist for $wantNetwork/$wantKey, but none can accept a '
      'fill of ${giveAsset.amount} without leaving fractional-unit dust',
    );
  }

  /// The ADVISORY phantom-order guard: refuses a debit only when it can
  /// POSITIVELY prove it would strand one of this identity's own resting
  /// orders (amount > total - reserved).
  ///
  /// Conservative both ways. Fund safety is the contract's job, so any
  /// failure reading the book lets the operation PROCEED - a flaky gateway
  /// must not block a send. And the balance is read only when something is
  /// reserved, so a caller with no open orders makes no extra requests.
  Future<void> _assertWithinAvailable(
    String network,
    String token,
    String amountRaw,
    String action,
  ) async {
    final key = '$network:$token';
    BigInt reserved;
    try {
      reserved = (await _reservedByPartition())[key] ?? BigInt.zero;
    } catch (_) {
      return;
    }
    if (reserved <= BigInt.zero) return;

    // There IS a reservation; now the total is needed. The same read names
    // the approved orders, whose give is already out of the balance (in a
    // hold) and so reserves nothing more.
    final BigInt total;
    try {
      final stream = await getIdentityStream();
      final balance = _dig(stream, ['layer2', network, token, 'balance']);
      total = _decimalInteger.hasMatch('${balance ?? '0'}')
          ? BigInt.parse('${balance ?? '0'}')
          : BigInt.zero;
      final held = heldOrderHashes(stream);
      if (held.isNotEmpty) {
        reserved = (await _reservedByPartition(held))[key] ?? BigInt.zero;
        if (reserved <= BigInt.zero) return;
      }
    } catch (_) {
      return;
    }
    var available = total - reserved;
    if (available < BigInt.zero) available = BigInt.zero;
    final amount = BigInt.tryParse(amountRaw);
    if (amount == null || amount <= available) return;
    throw VarnirError(
      VarnirErrorCode.insufficientBalance,
      '$action: amount $amountRaw exceeds the available balance of $available '
      'on $network/$token. Your total is $total, but $reserved is committed to '
      'your own open resting orders, which would be left unfillable. Cancel an '
      'order or reduce the amount. (Advisory: Varnir.Swap still guarantees '
      'fund safety regardless.)',
    );
  }

  /// What THIS identity's own open resting orders commit, per partition
  /// (`<network>:<token>`), raw units - the `reserved` half of the advisory
  /// guard. Orders in [held] (approved, their give already in a hold) are
  /// not counted again. Reads the book, so it can throw.
  Future<Map<String, BigInt>> _reservedByPartition([
    Set<String> held = const {},
  ]) async {
    final map = <String, BigInt>{};
    for (final row in await _bookRows()) {
      if (row is! Map) continue;
      final order = row['order'];
      if (order is! Map || order['maker'] != identity) continue;
      final hash = row['orderHash'];
      if (hash is String && hash.isNotEmpty && held.contains(hash)) continue;
      final give = order['give'];
      if (give is! Map) continue;
      final amount = '${give['amount']}';
      // A malformed row is not evidence of a reservation.
      if (!_decimalInteger.hasMatch(amount)) continue;
      final key = '${give['network']}:${give['token']}';
      map[key] = (map[key] ?? BigInt.zero) + BigInt.parse(amount);
    }
    return map;
  }

  // ---- Order proposals (treasury trading design 5.14) ----------------------

  /// Places an order the way this key is allowed to: posted to the book
  /// when it may trade alone, raised for approval ([proposeOrder]) when
  /// Varnir.Swap would require a second key (see [orderNeedsApproval]).
  ///
  /// When this client judged no approval was needed but the gateways refuse
  /// the order with APPROVAL_REQUIRED (state changed between the read and
  /// the post), that same signed order is raised for approval once and
  /// returned awaiting approval. It does not retry again after that.
  Future<PlacedOrder> placeOrder({
    required OrderLeg give,
    required OrderLeg want,
    required int expireMs,
    String? salt,
  }) async {
    if (await _orderNeedsApprovalFor(give)) {
      return proposeOrder(
        give: give,
        want: want,
        expireMs: expireMs,
        salt: salt,
      );
    }
    final signed = await createOrder(
      give: give,
      want: want,
      expireMs: expireMs,
      salt: salt,
    );
    try {
      await postOrder(signed);
    } on VarnirError catch (e) {
      if (e.code == VarnirErrorCode.treasuryGated) {
        return _submitOrderProposal(signed);
      }
      rethrow;
    }
    return PlacedOrder(order: signed, status: PlacedOrder.posted);
  }

  /// Whether this key's order giving [give] needs a second key's approval.
  Future<bool> _orderNeedsApprovalFor(OrderLeg give) async {
    final asset = await _resolveAsset(give.chain, give.token, give.amount);
    final own = await _ownLedgerKey();
    if (own == null) return false;
    final stream = await getIdentityStream();
    return orderNeedsApproval(stream, own.stake, own.policy, {
      'network': asset.network,
      'token': asset.token,
      'amount': asset.amount,
    });
  }

  /// This client's own key among the identity's authorities, or null.
  Future<LedgerKey?> _ownLedgerKey() async {
    final wire = onWirePublicKey(publicKey).publicKey;
    for (final key in await listLedgerKeys()) {
      if (samePublicKey(key.publicKey, wire)) return key;
    }
    return null;
  }

  /// Raises an order for approval (Varnir.Swap `proposeOrder`): signed as
  /// [createOrder] signs it and recorded on the ledger as a proposal. Moves
  /// and holds nothing. The order's [expireMs] must be at most 7 days away;
  /// the proposal can be approved for 24 hours.
  Future<PlacedOrder> proposeOrder({
    required OrderLeg give,
    required OrderLeg want,
    required int expireMs,
    String? salt,
  }) async {
    _requireContract('proposeOrder', swapContract, 'swapContract');
    return _submitOrderProposal(
      await createOrder(give: give, want: want, expireMs: expireMs, salt: salt),
    );
  }

  Future<PlacedOrder> _submitOrderProposal(SignedOrder signed) async {
    final contract = _requireContract(
      'proposeOrder',
      swapContract,
      'swapContract',
    );
    final result = await _submitTracked({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'proposeOrder',
      // The proposing key signs both the order and this transaction; the
      // contract requires the two to be the same key.
      r'$i': {
        'maker': {
          r'$stream': identity,
          'order': signed.order.toJson(),
          'sig': signed.sig,
        },
      },
      r'$expire': _expire(),
    }, 'order proposal');
    Map? reply;
    for (final r in result.responses) {
      if (r is Map && r['proposal'] is String) {
        reply = r;
        break;
      }
    }
    final proposal =
        reply?['proposal'] as String? ??
        (result.createdStreams.isEmpty ? null : result.createdStreams.first);
    if (proposal == null) {
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'Order proposal ${result.umid} COMMITTED, but the ledger named no '
        'proposal stream. Do NOT resend: check listPendingOrderApprovals() '
        'once the gateways catch up',
        committedUmid: result.umid,
      );
    }
    return PlacedOrder(
      order: signed,
      status: PlacedOrder.awaitingApproval,
      proposal: proposal,
      umid: result.umid,
      expiresAt: reply?['expiresAt'] is String
          ? reply!['expiresAt'] as String
          : null,
    );
  }

  /// An order proposal by its stream id, or null when that stream is not one.
  Future<OrderProposal?> getOrderProposal(String id) async =>
      orderProposalFromDoc(id, await _readStreamDoc(id));

  /// Order proposals on this identity waiting for an approving key: read off
  /// the identity's own `pendingOrderApprovals` and checked against each
  /// proposal stream, so one already approved or voided is not reported.
  Future<List<PendingOrderApproval>> listPendingOrderApprovals() async {
    final stream = await getIdentityStream();
    final pending = stream['pendingOrderApprovals'];
    if (pending is! Map) return [];
    final out = <PendingOrderApproval>[];
    for (final entry in pending.entries) {
      final id = '${entry.key}';
      final summary = entry.value is Map ? entry.value as Map : const {};
      OrderProposal? proposal;
      try {
        proposal = await getOrderProposal(id);
      } catch (_) {
        proposal = null;
      }
      if (proposal == null ||
          proposal.approved != null ||
          proposal.voided != null) {
        continue;
      }
      Map<String, dynamic> leg(Object? v, Object? fallback) => v is Map
          ? v.cast<String, dynamic>()
          : fallback is Map
          ? fallback.cast<String, dynamic>()
          : <String, dynamic>{};
      final expire = num.tryParse('${proposal.order['expire']}');
      out.add(
        PendingOrderApproval(
          id: id,
          orderHash: proposal.orderHash,
          give: leg(summary['give'], proposal.order['give']),
          want: leg(summary['want'], proposal.order['want']),
          expire: expire != null && expire.isFinite ? expire.toInt() : null,
          proposedBy: proposal.proposedBy,
          at: proposal.at,
          expiresAt: proposal.expiresAt,
          isExpired: proposal.isExpired,
        ),
      );
    }
    return out;
  }

  /// Approves an order proposal (Varnir.Swap `approveOrder`): the order's
  /// whole give moves from the balance into a hold on this identity, and the
  /// gateways may book it. Needs a live key with stake >= 80 that is not
  /// read-only or off-ledger and did NOT raise the proposal, signing alone.
  /// Checked here first; the contract is the enforcement.
  Future<({String proposal, String orderHash, String umid})> approveOrder(
    String proposalId,
  ) async {
    final contract = _requireContract(
      'approveOrder',
      swapContract,
      'swapContract',
    );
    final proposal = await getOrderProposal(proposalId);
    if (proposal == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$proposalId is not an order proposal on this network.',
      );
    }
    if (proposal.approved != null) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'Order proposal $proposalId was already approved by '
        '${proposal.approvedBy}.',
      );
    }
    if (proposal.voided != null) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'Order proposal $proposalId was voided by ${proposal.voidedBy} and '
        'cannot be approved.',
      );
    }
    if (proposal.isExpired) {
      throw VarnirError(
        VarnirErrorCode.expired,
        isInstantPast(proposal.expiresAt, DateTime.now())
            ? 'Order proposal $proposalId can no longer be approved: its '
                  'approval window ended'
                  '${proposal.expiresAt != null ? ' at ${proposal.expiresAt}' : ''}. '
                  'Void it, or raise it again.'
            : 'Order proposal $proposalId can no longer be approved: the order '
                  'itself has expired. Void it.',
      );
    }
    final own = await _ownLedgerKey();
    if (!_hasTreasuryAuthority(own) || own!.isExpired) {
      throw VarnirError(
        VarnirErrorCode.notOwner,
        'This key cannot approve order proposal $proposalId: approving needs '
        'a live key with stake >= 80 that is not read-only or off-ledger, and '
        'this key ${own == null ? 'is not attached to this identity at all' : "has role '${own.role}' at stake ${own.stake}${own.isExpired ? ' and has expired' : ''}"}.',
      );
    }
    if (proposal.proposedBy != null && proposal.proposedBy == _ownKeyHash()) {
      throw VarnirError(
        VarnirErrorCode.treasuryGated,
        'Cannot verify your own proposal: $proposalId was raised by this same '
        'key. Approve it with a different key.',
      );
    }
    final result = await _submitTracked({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'approveOrder',
      r'$i': {
        'maker': {r'$stream': identity},
      },
      // The terms are re-read by the contract from this stream; nothing
      // about them is sent.
      r'$o': {
        'proposal': {r'$stream': proposalId},
      },
      r'$expire': _expire(),
    }, 'approval');
    return (
      proposal: proposalId,
      orderHash: proposal.orderHash,
      umid: result.umid,
    );
  }

  /// Retires an unapproved order proposal (Varnir.Swap `voidOrder`). Open to
  /// the key that raised it, or any key with stake >= 80 that is not
  /// read-only or off-ledger; allowed after it expires. Moves nothing. An
  /// approved order is cancelled with [cancelOrder] instead.
  Future<({String proposal, String umid})> voidOrderProposal(
    String proposalId,
  ) async {
    final contract = _requireContract(
      'voidOrderProposal',
      swapContract,
      'swapContract',
    );
    final proposal = await getOrderProposal(proposalId);
    if (proposal == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$proposalId is not an order proposal on this network.',
      );
    }
    if (proposal.approved != null) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        "Order proposal $proposalId was already approved. Cancel the order "
        "with cancelOrder('${proposal.orderHash}') instead.",
      );
    }
    if (proposal.voided != null) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'Order proposal $proposalId was already voided by ${proposal.voidedBy}.',
      );
    }
    final isProposer =
        proposal.proposedBy != null && proposal.proposedBy == _ownKeyHash();
    final own = await _ownLedgerKey();
    final readOrOffledger =
        own != null &&
        (own.role == KeyRole.readonly || own.role == KeyRole.offledger);
    if (readOrOffledger || (!isProposer && !_hasTreasuryAuthority(own))) {
      throw VarnirError(
        VarnirErrorCode.notOwner,
        'This key cannot void order proposal $proposalId: voiding needs the '
        'key that raised it or a key with stake >= 80, never a read-only or '
        'off-ledger key, and this key ${own == null ? 'is not attached to this identity at all' : "has role '${own.role}' at stake ${own.stake}"}.',
      );
    }
    final result = await _submitTracked({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'voidOrder',
      r'$i': {
        'maker': {r'$stream': identity},
      },
      r'$o': {
        'proposal': {r'$stream': proposalId},
      },
      r'$expire': _expire(),
    }, 'void');
    return (proposal: proposalId, umid: result.umid);
  }

  /// Returns an approved order's hold to its owner's balance (Varnir.Swap
  /// `release`) once the order can no longer settle. Permissionless: the
  /// contract credits nobody but [owner] (this identity by default).
  Future<String> releaseOrderHold(String orderHash, {String? owner}) async {
    final contract = _requireContract(
      'releaseOrderHold',
      swapContract,
      'swapContract',
    );
    final result = await _submitTracked({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': 'release',
      r'$i': {
        'submitter': {r'$stream': identity},
      },
      r'$o': {
        'owner': {r'$stream': owner ?? identity, 'orderHash': orderHash},
      },
      r'$expire': _expire(),
    }, 'release');
    return result.umid;
  }
}

/// What [VarnirExchange.placeOrder] or [VarnirExchange.proposeOrder] did
/// with a signed order.
class PlacedOrder {
  const PlacedOrder({
    required this.order,
    required this.status,
    this.proposal,
    this.umid,
    this.expiresAt,
  });

  static const String posted = 'posted';
  static const String awaitingApproval = 'awaiting_approval';

  final SignedOrder order;

  /// [posted] (resting on the book) or [awaitingApproval].
  final String status;

  /// Awaiting approval only: the proposal's stream id, what approveOrder and
  /// voidOrderProposal take.
  final String? proposal;

  /// Awaiting approval only: the proposeOrder transaction.
  final String? umid;

  /// Awaiting approval only: when the proposal stops being approvable.
  final String? expiresAt;
}

/// A positive smallest-unit amount, or VALIDATION.
BigInt _requireRawAmount(String value, String what) {
  if (!_decimalInteger.hasMatch(value)) {
    throw validationError(
      '$what must be a decimal integer string in smallest units, got "$value"',
    );
  }
  final parsed = BigInt.parse(value);
  if (parsed <= BigInt.zero) {
    throw validationError('$what must be greater than 0');
  }
  return parsed;
}

BigInt _big(String value) => BigInt.tryParse(value) ?? BigInt.zero;

/// 32 random bytes, hex - the only thing distinguishing two identical orders.
String _randomSalt() {
  final random = Random.secure();
  return List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

/// List.sort is not guaranteed stable; ranking ties must keep book order.
void _stableSort<T>(List<T> list, int Function(T, T) compare) {
  final indexed = [for (var i = 0; i < list.length; i++) (i, list[i])];
  indexed.sort((a, b) {
    final c = compare(a.$2, b.$2);
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  for (var i = 0; i < list.length; i++) {
    list[i] = indexed[i].$2;
  }
}
