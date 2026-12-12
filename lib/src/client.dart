import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:activeledger/activeledger.dart' as al;
import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;

import 'address.dart';
import 'amounts.dart';
import 'bitcoin.dart' show base58checkDecode;
import 'entry_node.dart';
import 'errors.dart';
import 'invoice_tenancy.dart';
import 'invoices.dart';
import 'keys.dart';
import 'keys.dart' as keys;
import 'markets_access.dart' show membershipMasterOf;
import 'networks.dart';
import 'node_read.dart';
import 'order_proposals.dart';
import 'plan_limits.dart';
import 'tenant_tag.dart';
import 'transactions.dart';
import 'transport.dart';
import 'wallet_check.dart' as wc;
import 'wallet_check.dart'
    show
        CheckWalletOptions,
        WalletCheckNotEnabledError,
        WalletCheckPage,
        WalletCheckQuote,
        WalletCheckResult,
        WalletCheckShare;
import 'withdrawal_hold.dart';

part 'commerce.dart';
part 'exchange.dart';
part 'holds.dart';
part 'ledger_invoices.dart';
part 'ledger_keys.dart';
part 'membership.dart';
part 'recovery.dart';
part 'transfers.dart';
part 'wallet_checks.dart';
part 'wallets.dart';

/// How long an unsubmitted transaction stays valid: three minutes, the
/// reference's LEDGER_TX_TTL_MS. Two ports once defaulted to fifteen and
/// nothing caught it, because the request vectors normalise `$expire` away.
const Duration ledgerTxTtl = Duration(minutes: 3);

/// Configures a [VarnirClient].
class VarnirClientOptions {
  const VarnirClientOptions({
    this.identity,
    required this.privateKey,
    required this.gateways,
    this.apiBaseUrl,
    this.transferContract,
    this.keysContract,
    this.onboardContract,
    this.swapContract,
    this.assignOwnerContract,
    this.recoveryContract,
    this.tenantsContract,
    this.invoicesContract,
    this.allowSingleNodeInvoiceReads = false,
    this.allowSingleNodeRecoveryReads = false,
    this.plansContract,
    this.plansConfig,
    this.namespace = 'varnir',
    this.tokenRegistryStream,
    this.expireAfter = ledgerTxTtl,
    this.httpClient,
    this.timeout = const Duration(seconds: 30),
    this.ledgerNodes = const [],
    this.nodeReadQuorum = defaultNodeReadQuorum,
    this.nodeReadGatewayFallback = false,
    this.nodeReadTimeout = defaultNodeReadTimeout,
  });

  /// The identity this client acts for. Leave it out for
  /// [VarnirClient.onboard], which computes it from the key.
  final String? identity;

  /// A Varnir private key string: "0x" hex for secp256k1, or
  /// `<type>:<base64 secret>:<base64 public>` for a post-quantum key.
  final String privateKey;

  /// The minigate gateways, tried in order. More than one is the point.
  final List<String> gateways;

  /// scanner-web's origin, for the /api routes (invoices, webhooks, payout
  /// speed). Optional: a client that only moves money on the ledger needs
  /// none, and the API methods refuse by name when it is unset.
  final String? apiBaseUrl;

  // Contract stream ids, per deployment. No defaults: a wrong contract id is
  // a transaction sent to the wrong code, and guessing one would be worse
  // than refusing to start.
  final String? transferContract;
  final String? keysContract;
  final String? onboardContract;
  final String? swapContract;
  final String? assignOwnerContract;

  /// Varnir.Recovery, for social recovery with guardian identities. Needed
  /// only by the recovery methods, which also need [ledgerNodes]: every
  /// recovery request goes straight to the ledger nodes and every recovery
  /// read comes from them.
  final String? recoveryContract;

  /// Varnir.Tenants, for [VarnirMembership.leaveTenant].
  final String? tenantsContract;

  /// Varnir.Invoices, for [VarnirLedgerInvoices.createInvoice] and
  /// [VarnirLedgerInvoices.cancelInvoice]. No default: without it
  /// `createInvoice` refuses (VALIDATION) and names `createScannerInvoice`,
  /// the scanner-only call for a network that has no invoices contract.
  final String? invoicesContract;

  /// Lets the invoice reads (the pay-to address, the amount recompute, the
  /// retry lookups) believe ONE node, as [nodeReadQuorum] says. Off: those
  /// reads need at least 2 agreeing nodes whatever [nodeReadQuorum] is,
  /// unless [invoicesContract] is the known testnet id. For a private
  /// dev/test ledger only.
  final bool allowSingleNodeInvoiceReads;

  /// Lets the social recovery reads (a guardian configuration, a record's
  /// approvals and withdraw counts) believe [nodeReadQuorum] nodes. Off: they
  /// need at least 2 agreeing [ledgerNodes] whatever [nodeReadQuorum] is,
  /// testnet included. For a private dev/test ledger only.
  final bool allowSingleNodeRecoveryReads;

  /// Varnir.Plans and its config stream (`varnir.plans.config`), the pair a
  /// wallet check's credit hold is signed against. Both 64 hex, or
  /// [VarnirWalletChecks.checkWallet] refuses with CHECK_NOT_ENABLED.
  final String? plansContract;
  final String? plansConfig;

  final String namespace;

  /// The token registry's own stream id. PER DEPLOYMENT: a hardcoded id
  /// points a private deployment at testnet's registry, and that does not
  /// fail - it reads real entries with the wrong decimals, on the money path.
  final String? tokenRegistryStream;

  /// How far ahead `$expire` is stamped.
  final Duration expireAfter;

  /// Replaces the HTTP client - which is how the tests replace the socket
  /// and nothing else.
  final http.Client? httpClient;

  /// Bounds each single HTTP request.
  final Duration timeout;

  /// The public ledger nodes, in POSITION order (node1, node2, node3, node4):
  /// the order is part of the contract, because a tenant-tagged transfer
  /// enters at the node chosen by rendezvous hashing over positions, and the
  /// tenant gateway and minigates choose by the same rule. Used only by
  /// `transferOnLedger(tenant: ...)`, which reads the tenant's state from
  /// these nodes (`POST /a/stream`) and submits to them directly. No default:
  /// a wrong node list is a transfer sent to the wrong network.
  final List<String> ledgerNodes;

  /// How many of [ledgerNodes] must return the same state before a node read
  /// is accepted. Default 1: the first node that gives a usable answer. A whole
  /// number, at least 1; 2 or more is strict mode (that many must agree).
  final int nodeReadQuorum;

  /// When a node read cannot reach [nodeReadQuorum], read that stream through
  /// the gateways' `/console/stream` instead. Off by default: with it off, no
  /// gateway is contacted on the tenant path at all.
  final bool nodeReadGatewayFallback;

  /// How long each node gets to answer a node read.
  final Duration nodeReadTimeout;
}

/// Acts for exactly one Varnir identity.
///
/// It holds a private key and an identity, and every write is signed with
/// that key, in this process. It cannot be pointed at another identity -
/// construct a second client for that.
/// How long a switch-off refusal of a self-added tenancy tag is remembered
/// (in memory, per client, never persisted).
const Duration tagFreeOffMemory = Duration(minutes: 5);

class VarnirClient {
  /// A switch-off refusal of a self-added tenancy tag, remembered for the
  /// membership record (`tm`) it was seen with (transfers.dart).
  ({DateTime until, String tm})? _tagFreeOff;

  VarnirClient._(
    this.identity,
    this.privateKey,
    this.publicKey,
    this.transport,
    VarnirClientOptions options,
  ) : transferContract = options.transferContract,
      keysContract = options.keysContract,
      onboardContract = options.onboardContract,
      swapContract = options.swapContract,
      assignOwnerContract = options.assignOwnerContract,
      recoveryContract = options.recoveryContract,
      tenantsContract = options.tenantsContract,
      invoicesContract = options.invoicesContract,
      allowSingleNodeInvoiceReads = options.allowSingleNodeInvoiceReads,
      allowSingleNodeRecoveryReads = options.allowSingleNodeRecoveryReads,
      plansContract = options.plansContract,
      plansConfig = options.plansConfig,
      namespace = options.namespace,
      tokenRegistryStream = options.tokenRegistryStream,
      expireAfter = options.expireAfter,
      ledgerNodes = List.unmodifiable(options.ledgerNodes),
      nodeReadQuorum = options.nodeReadQuorum,
      nodeReadGatewayFallback = options.nodeReadGatewayFallback,
      nodeReadTimeout = options.nodeReadTimeout;

  /// A client for an identity that already exists. Use [onboard] to mint one.
  ///
  /// The key is checked here, not at the first signature: a client that
  /// constructs and then fails every write has told the caller nothing at the
  /// point they could still choose a different key. That includes Falcon-512
  /// without its add-on enabled.
  factory VarnirClient(VarnirClientOptions options) {
    final identity = options.identity;
    if (identity == null || identity.isEmpty) {
      throw validationError('An identity is required');
    }
    return _build(identity, options);
  }

  static VarnirClient _build(String identity, VarnirClientOptions options) {
    if (options.privateKey.isEmpty) {
      throw validationError('A private key is required');
    }
    if (options.gateways.isEmpty) {
      throw validationError('At least one gateway URL is required');
    }
    if (options.nodeReadQuorum < 1) {
      throw validationError(
        'nodeReadQuorum must be a whole number of at least 1 (1 = one node, '
        '2 or more = that many nodes must agree); got ${options.nodeReadQuorum}',
      );
    }
    if (keyTypeOf(options.privateKey) == VarnirKeyType.falcon512 &&
        !al.PostQuantum.isAvailable(al.KeyType.falcon512)) {
      throw falconUnavailable('VarnirClient');
    }
    final publicKey = publicKeyFor(options.privateKey);
    final transport = Transport(
      List.unmodifiable(options.gateways),
      apiBaseUrl: options.apiBaseUrl,
      httpClient: options.httpClient,
      timeout: options.timeout,
    );
    return VarnirClient._(
      identity,
      options.privateKey,
      publicKey,
      transport,
      options,
    );
  }

  /// Mints an identity from a key and returns a client bound to it.
  ///
  /// IDEMPOTENT, and cheaply so: the identity is a pure function of the
  /// public key, so this computes it, asks whether it exists, and submits
  /// nothing if it does. [VarnirClientOptions.identity] must be left out -
  /// accepting one would let a caller onboard a key under a name that is not
  /// its own.
  static Future<VarnirClient> onboard(VarnirClientOptions options) async {
    if (options.identity != null && options.identity!.isNotEmpty) {
      throw validationError(
        'onboard computes the identity from the key it is given - leave '
        'VarnirClientOptions.identity out. Use VarnirClient(...) for an '
        'identity that already exists',
      );
    }
    if (options.privateKey.isEmpty) {
      throw validationError('A private key is required');
    }
    final publicKey = publicKeyFor(options.privateKey);
    final client = _build(computeIdentity(publicKey), options);
    if (await client.identityExists(client.identity)) return client;

    final contract = client._requireContract(
      'onboard',
      client.onboardContract,
      'onboardContract',
    );
    final wire = onWirePublicKey(publicKey);
    // The UNTAGGED key and its type as two fields - which is also what the
    // identity hash is taken over, so the stream the contract creates is the
    // one computed above.
    final tx = onboardTx(
      publicKey: wire.publicKey,
      keyType: wire.type,
      contract: contract,
      namespace: client.namespace,
      expire: client._expire(),
    );
    try {
      // "otk", not the identity: there is no stream to key $sigs by yet.
      await client.transport.submit(
        // upstream's envelope; $selfsign sits outside $tx, so it is not
        // part of the signed message.
        al.Transaction(tx: tx, sigs: {'otk': client._sign(tx)}, selfsign: true),
      );
    } on VarnirError catch (e) {
      // Onboarded between the check and the submit: "Deterministic Stream
      // Name Exists", which is the computed id being right.
      if (e.code != VarnirErrorCode.alreadySettled) rethrow;
    }
    return client;
  }

  /// A fresh key pair. See [generateKey] for why the default is ml-dsa-65.
  static KeyPair generateKey([String type = VarnirKeyType.mlDsa65]) =>
      keys.generateKey(type);

  /// The identity a public key mints. Offline; see [computeIdentity].
  static String computeIdentity(String publicKey) =>
      keys.computeIdentity(publicKey);

  /// The recovery record id and the new identity a public key would get,
  /// computed locally - no transaction, no network call. Mirrors
  /// Varnir.Recovery's `newActivityStream("recovery", publicKey)` and
  /// `sha256(publicKey + "identity")` over the UNTAGGED on-wire key.
  static ({String recordId, String newIdentity}) recoveryIds(String publicKey) {
    final wire = onWirePublicKey(publicKey).publicKey;
    return (
      recordId: sha256.convert(utf8.encode('${wire}recovery')).toString(),
      newIdentity: sha256.convert(utf8.encode('${wire}identity')).toString(),
    );
  }

  /// Starts a recovery of [target] with a brand-new key
  /// ([VarnirClientOptions.privateKey]), self-signed (`$selfsign`, signature
  /// under `otk`, as [onboard]), taking the bond the [payer] identity holds
  /// for this key ([VarnirRecovery.bondRecovery], first). Never onboard the
  /// recovery key: the contract refuses a key that already has an identity.
  /// Sent straight to [VarnirClientOptions.ledgerNodes].
  ///
  /// [options] are the new client's, with [VarnirClientOptions.identity]
  /// left out (it is the record id). [carryKeys] names non-owner keys of
  /// [target] (their hash, from listLedgerKeys) to keep on the recovered
  /// identity; every co-sign (stake-80) key and the treasury key must be
  /// included. The returned client's identity IS the record: the one
  /// [VarnirRecovery.finalizeRecovery] and [VarnirRecovery.expireRecovery]
  /// are called from.
  static Future<RecoveryStart> startRecovery(
    VarnirClientOptions options, {
    required String target,
    required String payer,
    List<String> carryKeys = const [],
  }) async {
    if (options.identity != null && options.identity!.isNotEmpty) {
      throw validationError(
        'startRecovery computes the record id from the key it is given - '
        'leave VarnirClientOptions.identity out',
      );
    }
    if (options.privateKey.isEmpty) {
      throw validationError('A private key is required');
    }
    final wire = onWirePublicKey(publicKeyFor(options.privateKey));
    final ids = recoveryIds(wire.publicKey);
    final client = _build(ids.recordId, options);
    final contract = client._requireRecoveryContract('startRecovery');
    final s = recoveryStartInput(
      wire.publicKey,
      wire.type,
      target,
      payer,
      carryKeys,
    );
    final tx = recoveryTxBody(
      contract,
      client.namespace,
      'start',
      s.i,
      s.o,
      recoveryNowMs() + client.expireAfter.inMilliseconds,
    );
    // Nothing on the ledger vouches for this key yet: the transaction
    // carries the key inline and signs for itself, as onboard does.
    final umid = await client._sendRecoveryEnvelope('startRecovery', {
      r'$selfsign': true,
      r'$tx': tx,
      r'$sigs': {'otk': client._sign(tx)},
    });
    return RecoveryStart(
      client: client,
      recordId: ids.recordId,
      newIdentity: ids.newIdentity,
      umid: umid,
    );
  }

  final String identity;
  final String privateKey;

  /// This client's own public key, in Varnir's encoding (tagged for a
  /// post-quantum key).
  final String publicKey;

  final Transport transport;

  final String? transferContract;
  final String? keysContract;
  final String? onboardContract;
  final String? swapContract;
  final String? assignOwnerContract;
  final String? recoveryContract;
  final String? tenantsContract;
  final String? invoicesContract;
  final bool allowSingleNodeInvoiceReads;
  final bool allowSingleNodeRecoveryReads;
  final String? plansContract;
  final String? plansConfig;
  final String namespace;
  final String? tokenRegistryStream;

  /// The separate API key [VarnirCommerce.useApiKey] attached, or null to
  /// sign API requests with this identity's own key.
  KeyPair? _apiKey;

  /// Holds this client's own sends reported, by umid, so a later
  /// [VarnirHolds.waitForTransfer] given only the umid still sees the hold.
  /// Bounded: see [KnownHolds].
  final KnownHolds _knownHolds = KnownHolds();
  final Duration expireAfter;
  final List<String> ledgerNodes;
  final int nodeReadQuorum;
  final bool nodeReadGatewayFallback;
  final Duration nodeReadTimeout;

  int _expire() => DateTime.now().add(expireAfter).millisecondsSinceEpoch;

  /// A contract id as a transaction references it.
  ///
  /// Deploying an edited contract updates it in place and adds a version. A
  /// bare id can go on resolving to a stale, already-loaded version; `@1`
  /// matches any 1.x and picks up the current source.
  static String contractRef(String id) => id.contains('@') ? id : '$id@1';

  String _requireContract(String action, String? id, String option) {
    if (id == null || id.isEmpty) {
      throw validationError(
        '$action needs the $option contract id, which this client was not '
        'given. Pass VarnirClientOptions.$option',
      );
    }
    return contractRef(id);
  }

  /// This client's signature over a transaction body. Serialised ONCE by
  /// upstream's canonical JSON, and those exact bytes are signed.
  String _sign(Json tx) =>
      signPayload(al.Transaction(tx: tx).signedString, privateKey);

  /// [tx] in upstream's envelope, signed by this identity. `$sigs` is keyed
  /// by the STREAM ID being signed for, never by the `$i` label.
  al.Transaction _signed(Json tx) =>
      al.Transaction(tx: tx, sigs: {identity: _sign(tx)});

  Future<String> _submit(Json tx) async =>
      (await transport.submit(_signed(tx))).umid;

  /// Reads one ledger stream document through a gateway.
  ///
  /// REFUSES A `:volatile` ID. Those documents hold key-share material; the
  /// gateway blocks them too, but refusing here means a bug can never put
  /// one on the wire.
  Future<Object?> _readStream(String id) {
    if (id.contains(':volatile')) {
      throw validationError(
        'Refusing to read a volatile document: it holds key-share material',
      );
    }
    return transport.getJson('/console/stream/${encodePathSegment(id)}');
  }

  Future<Map<String, dynamic>> _readStreamMap(String id) async {
    final doc = await _readStream(id);
    return doc is Map<String, dynamic> ? doc : <String, dynamic>{};
  }

  /// The reference's `gatewayGet`: the first gateway to answer 2xx wins,
  /// any other status moves on; the body parsed as JSON, or the bare text
  /// when it is not JSON (`Stream not found` with a 200, say).
  Future<Object?> _gatewayGet(String path) async {
    final text = await transport.getChecked(path);
    try {
      return jsonDecode(text);
    } on FormatException {
      return text;
    }
  }

  /// One stream's document off the gateways, or null for a not-found or
  /// error body, or a body that is not a document. Gateway failures throw.
  Future<Map<String, dynamic>?> _readStreamDoc(String id) async {
    if (id.contains(':volatile')) {
      throw validationError(
        'Refusing to read a volatile document: it holds key-share material',
      );
    }
    final doc = await _gatewayGet('/console/stream/${encodePathSegment(id)}');
    if (doc is! Map) return null;
    if (_truthyJson(doc['notFound']) || _truthyJson(doc['error'])) return null;
    return doc.cast<String, dynamic>();
  }

  /// Signs and submits [tx] as this identity, refusing a commit that names
  /// no transaction - the reference's "accepted but returned no transaction
  /// id" error.
  Future<SubmitResult> _submitTracked(Json tx, String what) async {
    final result = await transport.submit(_signed(tx));
    if (result.umid.isEmpty) {
      throw StateError(
        'The ledger accepted the $what but returned no transaction id to '
        'track it by.',
      );
    }
    return result;
  }

  // ---- Reads ---------------------------------------------------------------

  /// This identity's on-ledger stream - the document balances are derived
  /// from.
  Future<Map<String, dynamic>> getIdentityStream() => _readStreamMap(identity);

  /// This identity's L2 balances, one per partition, read off its own
  /// ledger stream - the ledger's book-keeping, not a live L1 read.
  ///
  /// The token registry is read once for scale and symbol; a failure to
  /// read it does not fail the balances (raw amounts stay exact, only
  /// `amount` and `decimals` go null). `reserved` is what THIS identity's own
  /// open resting orders commit (orders already approved into a hold are
  /// not counted twice); a book that cannot be read leaves
  /// `reservedKnown: false` rather than failing. `held` is what approved
  /// orders hold (`orderHold`).
  Future<List<VarnirBalance>> getBalances() async {
    final stream = await getIdentityStream();
    List<VarnirToken> registry;
    try {
      registry = await listTokens();
    } catch (_) {
      registry = const [];
    }
    Map<String, BigInt>? reservedMap;
    try {
      reservedMap = await _reservedByPartition(heldOrderHashes(stream));
    } catch (_) {
      reservedMap = null;
    }
    final heldMap = heldByPartition(stream);
    // Every partition with a balance, plus any that is only held.
    final partitions = <String, Map<String, Object?>>{};
    final layer2 = stream['layer2'];
    if (layer2 is Map) {
      for (final entry in layer2.entries) {
        final tokens = entry.value;
        partitions['${entry.key}'] = tokens is Map
            ? {for (final t in tokens.entries) '${t.key}': t.value}
            : {};
      }
    }
    for (final key in heldMap.keys) {
      final sep = key.indexOf(':');
      final code = key.substring(0, sep);
      final token = key.substring(sep + 1);
      partitions.putIfAbsent(code, () => {});
      partitions[code]!.putIfAbsent(token, () => {'balance': '0'});
    }
    final balances = <VarnirBalance>[];
    for (final partition in partitions.entries) {
      final ledgerCode = partition.key;
      final chain = chainForLedgerCode(ledgerCode);
      for (final entry in partition.value.entries) {
        final token = entry.key;
        final data = entry.value;
        final balance = data is Map ? data['balance'] : null;
        final raw = balance == null ? '0' : '$balance';
        final key = '$ledgerCode:$token';
        final held = (heldMap[key] ?? BigInt.zero).toString();
        final reservedRaw = reservedMap?[key] ?? BigInt.zero;
        final rawBig = _decimalInteger.hasMatch(raw) ? BigInt.parse(raw) : null;
        final reserved = (rawBig == null ? BigInt.zero : reservedRaw)
            .toString();
        final available = rawBig == null
            ? raw
            : (rawBig > reservedRaw ? rawBig - reservedRaw : BigInt.zero)
                  .toString();
        final reservedKnown = reservedMap != null && rawBig != null;
        if (token == '#native') {
          final info = chain == null ? null : chainConfig(chain);
          balances.add(
            VarnirBalance(
              chain: chain,
              token: null,
              symbol: info?.nativeSymbol ?? ledgerCode,
              raw: raw,
              amount: info == null
                  ? null
                  : fromRawAmount(raw, info.nativeDecimals),
              decimals: info?.nativeDecimals,
              reserved: reserved,
              available: available,
              reservedKnown: reservedKnown,
              held: held,
            ),
          );
          continue;
        }
        // The registry is the only correct source for a token's scale.
        VarnirToken? meta;
        for (final t in registry) {
          if (t.network.toLowerCase() == ledgerCode.toLowerCase() &&
              normaliseTokenAddress(t.address) ==
                  normaliseTokenAddress(token)) {
            meta = t;
            break;
          }
        }
        final legacy = meta == null
            ? _legacySymbolDecimals[token.toUpperCase()]
            : null;
        final decimals = meta?.decimals ?? legacy?.decimals;
        balances.add(
          VarnirBalance(
            chain: chain,
            token: token,
            symbol: meta?.symbol ?? legacy?.symbol ?? token,
            raw: raw,
            amount: decimals == null ? null : fromRawAmount(raw, decimals),
            decimals: decimals,
            reserved: reserved,
            available: available,
            reservedKnown: reservedKnown,
            held: held,
          ),
        );
      }
    }
    return balances;
  }

  /// Whether an identity exists on the ledger.
  ///
  /// SWALLOWS ERRORS AND RETURNS FALSE, matching the reference: an
  /// unreachable gateway is indistinguishable here from an identity that is
  /// not there. That is why onboarding is idempotent rather than guarded by
  /// this answer.
  Future<bool> identityExists([String? identity]) async {
    final who = identity ?? this.identity;
    try {
      final body = await transport.getJson(
        '/identity/${encodePathSegment(who)}/exists',
      );
      return body is Map && body['exists'] == true;
    } catch (_) {
      return false;
    }
  }

  /// The on-ledger token registry, read straight off its stream - consensus
  /// state, not a cache.
  Future<List<VarnirToken>> listTokens() async {
    final stream = tokenRegistryStream;
    if (stream == null || stream.isEmpty) {
      throw validationError(
        'listTokens needs the token registry stream id, which this client '
        'was not given. Pass VarnirClientOptions.tokenRegistryStream - it is '
        "per deployment, and reading another network's registry would return "
        'real entries with the wrong decimals',
      );
    }
    return _parseTokenRegistry(await _readStreamMap(stream));
  }

  /// One token by network and contract address, or null if this network
  /// does not credit it. Case-insensitive, tolerating an 0x or Tron 41
  /// prefix. There is no per-token route: this reads the whole registry.
  Future<VarnirToken?> getToken(String network, String address) async {
    final wanted = normaliseTokenAddress(address);
    for (final token in await listTokens()) {
      if (token.network.toLowerCase() == network.toLowerCase() &&
          normaliseTokenAddress(token.address) == wanted) {
        return token;
      }
    }
    return null;
  }

  /// A chain plus an optional token contract, resolved to the on-ledger form.
  ///
  /// An unknown token is REFUSED rather than scaled by a guess: the wrong
  /// decimals move a millionth or a million times what the caller wrote.
  Future<({String network, String token, String amount})> _resolveAsset(
    String chain,
    String? token,
    String amount,
  ) async {
    final cfg = chainConfig(chain);
    if (cfg == null) throw validationError('Unknown chain "$chain"');
    var decimals = cfg.nativeDecimals;
    var tokenKey = '#native';
    if (token != null && token.isNotEmpty && token != '#native') {
      final normalised = normaliseTokenAddress(token);
      final described = await getToken(cfg.ledgerCode, normalised);
      if (described == null) {
        throw validationError(
          '$token is not in the token registry for $chain, so its decimals '
          'are unknown and an amount cannot be scaled safely. Use listTokens '
          'to see what this network credits',
        );
      }
      tokenKey = normalised;
      decimals = described.decimals;
    }
    return (
      network: cfg.ledgerCode,
      token: tokenKey,
      amount: _raw(amount, decimals),
    );
  }

  static String _raw(String amount, int decimals) {
    try {
      return toRawAmount(amount, decimals);
    } on FormatException catch (e) {
      throw validationError(e.message);
    }
  }

  /// An identity's recent value movements, from the gateway's own
  /// /transactions feed. [from] and [limit] default to 0 and 25, and those
  /// defaults are in the recorded path - part of the contract. [identity]
  /// filters by another identity (the feed is public); it is not a
  /// credential swap.
  ///
  /// Null when the feed answered with something that is not a list - it is
  /// not indexed yet - which is different from an empty history.
  Future<List<Map<String, dynamic>>?> listTransactions({
    String? identity,
    int from = 0,
    int limit = 25,
  }) async {
    final who = identity ?? this.identity;
    final raw = await transport.getRaw(
      '/transactions?identity=${encodePathSegment(who)}'
      '&from=${max(from, 0)}&limit=${limit <= 0 ? 25 : limit}',
    );
    try {
      final list = jsonDecode(raw);
      if (list is List) return list.whereType<Map<String, dynamic>>().toList();
    } on FormatException {
      // Not indexed yet.
    }
    return null;
  }

  /// One submitted transfer's receipt, or null while it is still working
  /// through the gateway's presign queue.
  ///
  /// "Not found" and "not finished" are one answer from this route by
  /// design - as is the bare text `Invalid UMID` it sends with a 200. Once
  /// non-null, READ `success`: a refunded, failed withdrawal is a receipt
  /// too.
  Future<Map<String, dynamic>?> getTransfer(String umid) async {
    final String raw;
    try {
      raw = await transport.getRaw('/receipt/${encodePathSegment(umid)}');
    } on VarnirError catch (e) {
      if (e.code == VarnirErrorCode.notFound) return null;
      rethrow;
    }
    try {
      final receipt = jsonDecode(raw);
      return receipt is Map<String, dynamic> ? receipt : null;
    } on FormatException {
      return null;
    }
  }

  /// One L1 deposit's status, from two independent, best-effort signals.
  ///
  /// `/d/{txHash}` resolves once the credit has run on the ledger; it is
  /// node-local, so every gateway is asked. `/pull-verify/{chain}/{txHash}`
  /// asks the chain itself, which answers before Varnir has credited it.
  Future<DepositStatus> getDeposit(String chain, String txHash) async {
    final cfg = chainConfig(chain);
    if (cfg == null) throw validationError('Unknown chain "$chain"');

    for (final node in transport.nodes) {
      try {
        final doc = jsonDecode(
          await transport.getFrom(node, '/d/${encodePathSegment(txHash)}'),
        );
        final umidDoc = doc is Map ? doc['umid'] : null;
        final umid = umidDoc is Map ? umidDoc[r'$umid'] : null;
        if (umid is! String || umid.isEmpty) continue;
        String? userStream;
        final multi = _dig(umidDoc, [r'$tx', r'$i', 'admin', 'multi']);
        if (multi is List && multi.isNotEmpty && multi.first is Map) {
          final stream = (multi.first as Map)['userStream'];
          if (stream is String) userStream = stream;
        }
        return DepositStatus(
          chain: cfg.alias,
          txHash: txHash,
          status: 'confirmed',
          umid: umid,
          userStream: userStream,
        );
      } catch (_) {
        continue;
      }
    }

    try {
      final verify = await transport.getJson(
        '/pull-verify/${encodePathSegment(cfg.alias)}/${encodePathSegment(txHash)}',
      );
      final lookup = verify is Map ? verify['lookup'] : null;
      if (lookup is Map) {
        return DepositStatus(
          chain: cfg.alias,
          txHash: txHash,
          status: 'pending',
          l1: DepositL1Check(
            provider: verify is Map && verify['provider'] is String
                ? verify['provider'] as String
                : null,
            blockNumber: lookup['blockNumber'] is int
                ? lookup['blockNumber'] as int
                : null,
            status: lookup['status'] is String
                ? lookup['status'] as String
                : null,
          ),
        );
      }
    } catch (_) {
      // Best-effort: neither signal answering is "unknown", below.
    }
    return DepositStatus(chain: cfg.alias, txHash: txHash, status: 'unknown');
  }
}

Object? _dig(Object? value, List<String> path) {
  var current = value;
  for (final key in path) {
    if (current is! Map) return null;
    current = current[key];
  }
  return current;
}

/// One asset this network credits, as the on-ledger registry describes it.
class VarnirToken {
  const VarnirToken({
    required this.network,
    required this.address,
    required this.symbol,
    required this.decimals,
    required this.chargeable,
    required this.enabled,
    this.decimalsKnown = true,
  });

  /// The ledger's own code, e.g. "TRX-NILE".
  final String network;

  /// The L1 contract address, normalised - also the L2 partition key. A
  /// ticker names a different contract on every chain; this does not.
  final String address;

  /// For display. Never trust it to identify a token.
  final String symbol;

  final int decimals;

  /// False when the registry entry carries no `decimals` ([decimals] is then
  /// a placeholder 0). `createInvoice` refuses such a token: an amount cannot
  /// be scaled safely without the real decimals.
  final bool decimalsKnown;

  /// Whether transfers of this token bear the Varnir fee.
  final bool chargeable;

  /// False for a token whose balances stay readable but takes no new
  /// deposits.
  final bool enabled;
}

/// What two best-effort signals say about one L1 deposit.
class DepositStatus {
  const DepositStatus({
    required this.chain,
    required this.txHash,
    required this.status,
    this.umid,
    this.userStream,
    this.l1,
  });

  /// The alias spelling ("niles", "sep", "tbnb").
  final String chain;
  final String txHash;

  /// "confirmed" once Varnir has credited it, "pending" when only the chain
  /// has seen it, "unknown" when neither answered. UNKNOWN IS NOT PROOF IT
  /// NEVER HAPPENED.
  final String status;

  /// The ledger transaction that credited it, when confirmed.
  final String? umid;

  /// The depositing identity, read out of that transaction.
  final String? userStream;

  /// An independent chain-side cross-check, when one answered.
  final DepositL1Check? l1;
}

/// minigate's own RPC cross-check of a deposit.
class DepositL1Check {
  const DepositL1Check({this.provider, this.blockNumber, this.status});

  final String? provider;
  final int? blockNumber;

  /// "success", "failed", or null when the provider did not say.
  final String? status;
}

/// One L2 balance: a partition of this identity's ledger stream.
class VarnirBalance {
  const VarnirBalance({
    this.chain,
    this.token,
    required this.symbol,
    required this.raw,
    this.amount,
    this.decimals,
    required this.reserved,
    required this.available,
    required this.reservedKnown,
    required this.held,
  });

  /// The chain alias ("niles", "sep"), or null for a ledger code this SDK
  /// does not know.
  final String? chain;

  /// The token's partition key (its normalised contract address, or a
  /// legacy symbol), or null for the chain's native asset.
  final String? token;

  /// For display only.
  final String symbol;

  /// Raw smallest units, exact.
  final String raw;

  /// [raw] scaled by [decimals]; null when the scale is unknown.
  final String? amount;
  final int? decimals;

  /// Raw units this identity's own open resting orders commit.
  final String reserved;

  /// [raw] minus [reserved], never below 0.
  final String available;

  /// False when the order book could not be read: [reserved] then says 0
  /// without knowing it.
  final bool reservedKnown;

  /// Raw units approved orders hold out of the balance (`orderHold`).
  final String held;

  Map<String, Object?> toJson() => {
    'chain': chain,
    'token': token,
    'symbol': symbol,
    'raw': raw,
    'amount': amount,
    'decimals': decimals,
    'reserved': reserved,
    'available': available,
    'reservedKnown': reservedKnown,
    'held': held,
  };
}

/// What [VarnirClient.startRecovery] started.
class RecoveryStart {
  const RecoveryStart({
    required this.client,
    required this.recordId,
    required this.newIdentity,
    required this.umid,
  });

  /// A client whose identity is the record: the only one the rest of the
  /// recovery can be signed from.
  final VarnirClient client;
  final String recordId;

  /// The identity the target migrates to if the recovery finalizes.
  final String newIdentity;

  /// The start transaction's umid.
  final String umid;
}

/// Decimals for balances recorded BEFORE L2 partitions were keyed by
/// contract address, whose key is a symbol. Not a token table: anything
/// current is resolved through the on-ledger registry.
const Map<String, ({String symbol, int decimals})> _legacySymbolDecimals = {
  'USDT': (symbol: 'USDT', decimals: 6),
  'TETHER': (symbol: 'USDT', decimals: 6),
};

/// The tokens a registry stream document holds: `tokens[network][address]`.
/// Shared by [VarnirClient.listTokens] (one gateway) and the invoice path (the
/// agreed node read), so both read the same shape.
List<VarnirToken> _parseTokenRegistry(Map<String, dynamic> doc) {
  final tokens = <VarnirToken>[];
  final byNetwork = doc['tokens'];
  if (byNetwork is Map) {
    for (final network in byNetwork.entries) {
      final entries = network.value;
      if (entries is! Map) continue;
      for (final entry in entries.entries) {
        final meta = entry.value is Map ? entry.value as Map : const {};
        final address = '${entry.key}';
        tokens.add(
          VarnirToken(
            network: '${network.key}',
            address: address,
            symbol: meta['symbol'] is String
                ? meta['symbol'] as String
                : address,
            decimals: meta['decimals'] is int ? meta['decimals'] as int : 0,
            decimalsKnown: meta['decimals'] is int,
            chargeable: meta['chargeable'] == true,
            // ABSENT MEANS ENABLED. Entries written before the field
            // existed are live tokens.
            enabled: meta['enabled'] is bool ? meta['enabled'] as bool : true,
          ),
        );
      }
    }
  }
  return tokens;
}
