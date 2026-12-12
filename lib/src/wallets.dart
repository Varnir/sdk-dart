part of 'client.dart';

/// One L1 address assigned to this identity.
///
/// The user does NOT hold its key. A Varnir wallet is an address deposits
/// arrive at; the balance lives on L2, and which wallet signs a withdrawal is
/// the gateway's choice at signing time.
class VarnirWallet {
  const VarnirWallet({
    required this.id,
    required this.address,
    required this.chain,
    required this.symbol,
    this.keyMethod,
  });

  /// The wallet's own ledger stream id - what an invoice names.
  final String id;

  /// The L1 address people pay into.
  final String address;

  /// The alias ("niles", "sep", "tbnb").
  final String chain;

  /// The chain's native ticker, for display.
  final String symbol;

  /// "standard" or "mpc-tss".
  final String? keyMethod;
}

/// What one wallet's own L1 address holds.
class WalletL1Balance {
  const WalletL1Balance({required this.wallet, this.raw, this.amount});

  final VarnirWallet wallet;

  /// Smallest units, or null when NO PROVIDER COULD ANSWER. Null is "we do
  /// not know", which must not be rendered as zero.
  final String? raw;

  /// The human decimal form of [raw].
  final String? amount;
}

/// The ledger's refusal when a claimed pool wallet was assigned meanwhile.
final RegExp _keyAlreadyAssigned = RegExp(
  'key already assigned',
  caseSensitive: false,
);

extension VarnirWallets on VarnirClient {
  /// Every wallet assigned to this identity, on the chains this SDK knows.
  Future<List<VarnirWallet>> listWallets() async {
    final rows = jsonDecode(
      await transport.getRaw('/users/${encodePathSegment(identity)}/wallets'),
    );
    final out = <VarnirWallet>[];
    if (rows is! List) return out;
    for (final row in rows) {
      if (row is! Map) continue;
      final cfg = chainConfig(_string(row['network']) ?? '');
      // A chain this build does not know: nothing here could act on it, and
      // guessing its decimals would be worse than not listing it.
      if (cfg == null) continue;
      out.add(
        VarnirWallet(
          id: _string(row['id']) ?? '',
          address: _string(row['address']) ?? '',
          chain: cfg.alias,
          symbol: cfg.nativeSymbol,
          keyMethod: _string(row['key_method']),
        ),
      );
    }
    return out;
  }

  /// This identity's wallet on [chain], claiming a fresh one if it has none.
  /// The usual entry point: repeated calls are safe and cheap.
  Future<VarnirWallet> getWallet(String chain) async {
    final cfg = chainConfig(chain);
    if (cfg == null) throw validationError('Unknown chain "$chain"');
    for (final wallet in await listWallets()) {
      if (wallet.chain == cfg.alias) return wallet;
    }
    return createWallet(chain);
  }

  /// Claims a pregenerated L1 wallet from the pool and assigns it to this
  /// identity on-chain.
  ///
  /// The gateway only says which wallet is free; it never signs the
  /// assignment. Ownership is this identity's own signature, and AssignOwner
  /// refuses an already-owned wallet - a "Key already assigned" race is
  /// retried with a fresh claim, up to three attempts.
  ///
  /// EVERY GATEWAY IS ASKED, not just the first that answers: each serves its
  /// own watchlist, and an empty one replies 200 with an error body.
  Future<VarnirWallet> createWallet(
    String chain, {
    String keyMethod = 'standard',
  }) async {
    final wallets = await _claimAndAssign([
      (chain: chain, keyMethod: keyMethod),
    ]);
    // No wait-for-index here: the wallet index is fed asynchronously, so an
    // invoice against this wallet within a few seconds can still be refused.
    return wallets.single;
  }

  /// Claims one pool wallet per spec and assigns them all to this identity
  /// in ONE AssignOwner transaction (the contract assigns every `$o`
  /// stream), so several wallets cost one ledger round and lock this
  /// identity once rather than once per wallet. Returns them in spec order.
  ///
  /// Read-after-write, tolerates lag: a gateway marks a pool wallet assigned
  /// only when the AssignOwner event reaches it, so a claim can pick one
  /// another caller just took. The contract refuses the whole transaction
  /// ("Key already assigned"); nothing is assigned twice. The gateway leases
  /// a wallet it hands out, so claiming again gets a different one: that
  /// refusal is retried with fresh claims for EVERY wallet. Any other error,
  /// or the third refusal, is thrown.
  Future<List<VarnirWallet>> _claimAndAssign(
    List<({String chain, String keyMethod})> specs,
  ) async {
    final configs = <Chain>[];
    for (final spec in specs) {
      final cfg = chainConfig(spec.chain);
      if (cfg == null) throw validationError('Unknown chain "${spec.chain}"');
      configs.add(cfg);
    }
    final contract = _requireContract(
      'createWallet',
      assignOwnerContract,
      'assignOwnerContract',
    );
    const attempts = 3;
    for (var attempt = 1; ; attempt++) {
      final claims = <Map>[
        for (var i = 0; i < specs.length; i++)
          await _claimPoolWallet(configs[i], specs[i].keyMethod),
      ];
      try {
        // The owner is an INPUT (see assignOwnerWalletsTx). _submit signs
        // with $sigs keyed by the STREAM ID being signed for, not the $i
        // label, and the expiry is stamped here, BEFORE signing.
        await _submit(
          assignOwnerWalletsTx(
            identity: identity,
            walletStreams: [for (final c in claims) c['id'] as String],
            contract: contract,
            namespace: namespace,
            expire: _expire(),
          ),
        );
      } on VarnirError catch (e) {
        if (attempt < attempts && _keyAlreadyAssigned.hasMatch(e.message)) {
          continue;
        }
        rethrow;
      }
      return [
        for (var i = 0; i < claims.length; i++)
          VarnirWallet(
            id: claims[i]['id'] as String,
            address: claims[i]['address'] as String,
            chain: configs[i].alias,
            symbol: configs[i].nativeSymbol,
            keyMethod: _string(claims[i]['key_method']) ?? specs[i].keyMethod,
          ),
      ];
    }
  }

  /// One free pool wallet on [cfg] from the first gateway that has one.
  Future<Map> _claimPoolWallet(Chain cfg, String keyMethod) async {
    final path =
        '/pregen-pool/claim/${encodePathSegment(cfg.alias)}'
        '/${encodePathSegment(cfg.poolSymbol)}/${encodePathSegment(keyMethod)}'
        // ?identity= lets the gateway refuse an account already past its wallet cap.
        '?identity=${Uri.encodeComponent(identity)}';

    var lastAnswer = 'none';
    for (final node in transport.nodes) {
      try {
        final answer = jsonDecode(await transport.getFrom(node, path));
        if (answer is! Map) {
          lastAnswer = '$node returned no wallet';
          continue;
        }
        // A plan refusal is the account's, not this gateway's: every gateway
        // would say the same.
        if (answer['code'] == 'plan_limit') {
          throw VarnirError(
            VarnirErrorCode.planLimit,
            _string(answer['error']) ?? 'plan limit reached',
          );
        }
        final error = _string(answer['error']);
        if (error != null && error.isNotEmpty) {
          lastAnswer = error;
          continue;
        }
        if ((_string(answer['id']) ?? '').isNotEmpty &&
            (_string(answer['address']) ?? '').isNotEmpty) {
          return answer;
        }
        lastAnswer = '$node returned no wallet';
      } on VarnirError catch (e) {
        if (e.code == VarnirErrorCode.planLimit) rethrow;
        lastAnswer = '$e';
      } catch (e) {
        lastAnswer = '$e';
      }
    }
    throw VarnirError(
      VarnirErrorCode.notFound,
      'no ${cfg.alias} wallet could be claimed from any of the '
      '${transport.nodes.length} gateways. Last answer: $lastAnswer',
    );
  }

  /// What each of this identity's wallets on [chain] holds ON L1, live and
  /// per address. Not the pooled L2 balance: the pool can say 100 while no
  /// single wallet holds more than 20.
  Future<List<WalletL1Balance>> getWalletL1Balances(String chain) async {
    final cfg = chainConfig(chain);
    if (cfg == null) throw validationError('Unknown chain "$chain"');
    final mine = [
      for (final wallet in await listWallets())
        if (wallet.chain == cfg.alias) wallet,
    ];
    if (mine.isEmpty) return [];

    final response = await transport.postJson(
      '/l1-native-balance',
      al.canonicalJson({
        'network': cfg.alias,
        'addresses': [for (final w in mine) w.address],
      }),
    );
    final map = response is Map ? response : const {};
    if (map['status'] != 'ok') {
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        _string(map['error']) ?? 'reading L1 wallet balances failed',
      );
    }
    final balances = map['balances'] is Map ? map['balances'] as Map : const {};
    return [
      for (final wallet in mine)
        WalletL1Balance(
          wallet: wallet,
          raw: _string(balances[wallet.address]),
          amount: _string(balances[wallet.address]) == null
              ? null
              : fromRawAmount(
                  balances[wallet.address] as String,
                  cfg.nativeDecimals,
                ),
        ),
    ];
  }
}
