// A faithful fake LEDGER for the ledger-invoice tests.
//
// Only the socket is replaced (package:http's MockClient); the SDK's own
// signing, serialisation, node reads and gateway walking are the real ones.
// The world behaves as the ledger does, or a stale-read bug passes unseen:
//
//  * every claim hands out a NEW wallet id (a pool of ids, never reused);
//  * the claimed wallet can be hidden from the wallet list (`listLag`: the
//    list is fed asynchronously), and the AssignOwner can be unseen by the
//    nodes for N reads (`lagOwner`);
//  * the contract's own refusals are ENFORCED on a commit: the clash
//    (`INVOICE_AMOUNT_TAKEN <next>`) and `INVOICE_WALLET_FULL` (20 open);
//  * a read returns a FRESH COPY of a stream (a held reference never sees a
//    later commit), and a commit changes state only when the world commits;
//  * the signature of every transaction is verified against the identity's
//    key, and `$sigs` must be keyed by the identity's stream id;
//  * an invoice transaction's umid is derived from its bytes, as the ledger
//    takes it (sha256 of `$tx` at build 51103 or more, of the whole body as
//    sent below it: `oldBuild`), and the same bytes again are refused with
//    "Transaction Exists".
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:varnir/src/client.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

final w1 = 'a1' * 32;
final w2 = 'b2' * 32;
final w3 = 'c3' * 32;
final invInvoice = 'd4' * 32;
final foreignPrefix = 'f0' * 29;
const usdt = '9b28202c90af764ffa36279857a6d7cd928bb06c';
final otherIdentity = 'e' * 64;

/// What the world does with one POST of a transaction to a gateway.
class Act {
  const Act._(this.kind, [this.message = '']);

  /// Commit and answer.
  static const commit = Act._('commit');

  /// Commit, then the reply is lost (a connection error).
  static const lose = Act._('lose');

  /// Not committed, no answer (a connection error).
  static const dead = Act._('dead');

  /// Commit with an answer carrying no `$umid`.
  static const noUmid = Act._('noUmid');

  /// Refuse: nothing is committed.
  static Act refuse(String message) => Act._('refuse', message);

  /// Commit, then answer with this refusal (another node's answer to our own
  /// committed transaction).
  static Act commitThenRefuse(String message) =>
      Act._('commitThenRefuse', message);

  final String kind;
  final String message;
}

class SentTx {
  SentTx(this.gateway, this.body, this.signatureOk);
  final String gateway;
  final Map<String, dynamic> body;
  final bool signatureOk;
  Map<String, dynamic> get tx => body[r'$tx'] as Map<String, dynamic>;
  Map<String, dynamic> get sigs => (body[r'$sigs'] as Map).cast();
  String get entry => '${tx[r'$entry']}';
  String get wallet => '${(tx[r'$o'] as Map)['wallet'][r'$stream']}';
  Map<String, dynamic> get invoice =>
      ((tx[r'$i'] as Map)['owner'] as Map)['invoice'] as Map<String, dynamic>;
}

class InvoiceWorld {
  InvoiceWorld() {
    claimIds = [w3, 'c4' * 32, 'c5' * 32, 'c6' * 32];
  }

  /// Every stream the ledger holds, by id.
  final Map<String, Map<String, dynamic>> streams = {};

  /// Every transaction a gateway was sent (invoice create / cancel only).
  final List<SentTx> sent = [];
  List<SentTx> get invoiceTxs => [
    for (final s in sent)
      if (s.entry == 'create' || s.entry == 'cancel') s,
  ];
  List<SentTx> get creates => [
    for (final s in sent)
      if (s.entry == 'create') s,
  ];

  /// How many times the SDK SIGNED and sent an invoice transaction: every
  /// submit walks the gateways (or, for a tenancy write, the ledger nodes)
  /// from the first, so it is the posts to gw1 or node1.
  int get signs => invoiceTxs
      .where((s) => s.gateway == 'gw1.test' || s.gateway == 'node1.test')
      .length;

  /// What the next POSTs to a gateway do, one entry per POST; empty is commit.
  final List<Act> script = [];

  /// Called before each submit with its number (1-based) and body, so a test
  /// can change the world at the moment a transaction arrives.
  void Function(int n, Map<String, dynamic> tx)? onSubmit;
  var _submits = 0;

  /// The wallet list the gateways answer (`/users/<id>/wallets`).
  final List<VarnirWallet> wallets = [];

  /// The ids the next claims hand out, in order.
  late List<String> claimIds;
  final List<String> claimedChains = [];

  /// A claimed wallet is not in the wallet list yet.
  var listLag = false;

  /// Reads of these wallet ids return the document WITHOUT its owner this many
  /// more times (a node that has not applied the AssignOwner yet).
  final Map<String, int> lagOwner = {};

  /// Streams that cannot be read from now on (no node gives an answer).
  final Set<String> unreadable = {};

  /// What the gateway's claim answer says the address is, when it differs from
  /// the ledger's; and what the ledger's own state says (default addr-xx).
  String? claimAnswerAddress;
  String? claimLedgerAddress;

  /// The identity the AssignOwner makes the owner (default: the caller).
  String? assignOwnerAs;

  /// The contract's open-invoices-per-wallet limit (20; at most 50).
  var openMax = 20;

  /// The scanner.
  final List<Map<String, dynamic>> api = [];
  final List<String> apiRefusals = [];
  Object apiResponse = {'id': 'x', 'url': '/pay/x'};
  String? apiRawBody;

  /// The registry the gateways serve (`listTokens`): network -> address ->
  /// meta.
  Map<String, Map<String, Map<String, dynamic>>> registry = {};

  /// What a LYING gateway serves as the registry (null: the truth).
  Map<String, Map<String, Map<String, dynamic>>>? gatewayRegistry;

  /// Node reads served: (node host, ids asked).
  final List<(String, List<String>)> reads = [];

  /// Gateway reads of a stream (`/console/stream/<id>`), except the registry.
  final List<String> gatewayStreamReads = [];

  /// Nodes that answer nothing.
  final Set<String> deadNodes = {};

  /// The nodes run a build below 51103: the umid is the hash of the whole
  /// body as sent, `$sigs` included.
  var oldBuild = false;

  /// The umids of the invoice transactions committed, in order.
  final List<String> umids = [];
  var _assigns = 0;

  http.Client? _client;
  http.Client get client => _client ??= MockClient(_handle);

  static String address(String wid) => 'addr-${wid.substring(0, 2)}';

  /// A wallet as the gateways list it.
  static VarnirWallet wallet(
    String wid, {
    String chain = 'niles',
    String keyMethod = 'standard',
    String? address,
  }) => VarnirWallet(
    id: wid,
    address: address ?? 'addr-${wid.substring(0, 2)}',
    chain: chain,
    symbol: 'TRX',
    keyMethod: keyMethod,
  );

  /// A wallet's ledger state.
  static Map<String, dynamic> walletDoc(
    String wid, [
    Map<String, dynamic>? extra,
  ]) => {
    'owner': vecIdentity,
    'network': 'niles',
    'address': 'addr-${wid.substring(0, 2)}',
    ...?extra,
  };

  /// Gives the wallet this ledger state, and lists it.
  void addWallet(
    String wid, {
    Map<String, dynamic>? extra,
    bool listed = true,
  }) {
    streams[wid] = walletDoc(wid, extra);
    if (listed) wallets.add(wallet(wid));
  }

  /// An open invoice of THIS identity that nobody can tell from ours: the
  /// index entry on the wallet and its stream.
  String addOwnOpen(
    String wid,
    String amount,
    int expires, {
    String? id,
    Map<String, dynamic>? change,
  }) {
    final iid = id ?? ('ab' * 31 + '01');
    (streams[wid]!.putIfAbsent('openInvoices', () => <String, dynamic>{})
        as Map)[invoiceIndexKey('TRX-NILE', '#native', amount)] = {
      'invoiceId': iid,
      'expires': expires,
    };
    streams[iid] = {
      'kind': 'varnir.invoice',
      'state': 'open',
      'creator': vecIdentity,
      'wallet': wid,
      'network': 'TRX-NILE',
      'token': '#native',
      'amount': amount,
      'expires': expires,
      ...?change,
    };
    return iid;
  }

  /// An open invoice of ANOTHER identity: it takes the amount and nothing
  /// more.
  void addForeignOpen(String wid, String amount, [int? expires]) {
    final exp = expires ?? DateTime.now().millisecondsSinceEpoch + 3600000;
    final padded = amount.padLeft(6, '0');
    final iid = foreignPrefix + padded.substring(padded.length - 6);
    (streams
            .putIfAbsent(wid, () => walletDoc(wid))
            .putIfAbsent('openInvoices', () => <String, dynamic>{})
        as Map)[invoiceIndexKey('TRX-NILE', '#native', amount)] = {
      'invoiceId': iid,
      'expires': exp,
    };
    streams[iid] = {
      'kind': 'varnir.invoice',
      'state': 'open',
      'creator': otherIdentity,
      'wallet': wid,
      'network': 'TRX-NILE',
      'token': '#native',
      'amount': amount,
      'expires': exp,
    };
  }

  void removeOpen(String wid, String amount) {
    (streams[wid]!['openInvoices'] as Map).remove(
      invoiceIndexKey('TRX-NILE', '#native', amount),
    );
  }

  Map<String, dynamic> openOf(String wid) =>
      ((streams[wid]!['openInvoices'] as Map?) ?? {}).cast();

  // ---- the ledger ----------------------------------------------------------

  /// The contract's own refusals, so a test cannot sign what the ledger would
  /// refuse. Returns the refusal, or null.
  String? _enforce(Map<String, dynamic> tx) {
    if (tx[r'$entry'] != 'create') return null;
    final wid = '${(tx[r'$o'] as Map)['wallet'][r'$stream']}';
    final inv =
        ((tx[r'$i'] as Map)['owner'] as Map)['invoice'] as Map<String, dynamic>;
    final now = DateTime.now().millisecondsSinceEpoch;
    final open = <String, dynamic>{
      for (final e in openOf(wid).entries)
        if ((e.value['expires'] as num) > now) e.key: e.value,
    };
    String key(String amount) =>
        invoiceIndexKey('${inv['network']}', '${inv['token']}', amount);
    if (open.containsKey(key('${inv['amount']}'))) {
      var next = BigInt.parse('${inv['amount']}') + BigInt.one;
      while (open.containsKey(key(next.toString()))) {
        next += BigInt.one;
      }
      return 'Invoices - INVOICE_AMOUNT_TAKEN $next: an open invoice on this '
          "wallet already asks for ${inv['amount']}";
    }
    if (open.length >= openMax) {
      return 'Invoices - INVOICE_WALLET_FULL: this wallet already has $openMax '
          'open invoices; use another wallet, or cancel one';
    }
    return null;
  }

  /// The umid the ledger takes for this POST body.
  String _umidOf(String body, Map<String, dynamic> tx) => sha256
      .convert(utf8.encode(oldBuild ? body : al.canonicalJson(tx)))
      .toString();

  String _apply(Map<String, dynamic> tx, String umidOfBody) {
    final entry = tx[r'$entry'];
    final invoiceTx =
        entry == 'create' || entry == 'cancel' || entry == 'payinvoice';
    final umid = invoiceTx ? umidOfBody : 'assign-${++_assigns}';
    if (invoiceTx) umids.add(umid);
    final o = tx[r'$o'] as Map;
    if (entry == 'create') {
      final wid = '${o['wallet'][r'$stream']}';
      final inv =
          ((tx[r'$i'] as Map)['owner'] as Map)['invoice']
              as Map<String, dynamic>;
      final iid = invoiceIdOf(umid);
      final wdoc = streams.putIfAbsent(wid, () => walletDoc(wid));
      (wdoc.putIfAbsent('openInvoices', () => <String, dynamic>{})
          as Map)[invoiceIndexKey(
        '${inv['network']}',
        '${inv['token']}',
        '${inv['amount']}',
      )] = {
        'invoiceId': iid,
        'expires': inv['expires'],
      };
      streams[iid] = {
        'kind': 'varnir.invoice',
        'state': 'open',
        'creator': vecIdentity,
        'wallet': wid,
        'umid': umid,
        ...inv,
      };
    } else if (entry == 'payinvoice') {
      final iid = '${o['invoice'][r'$stream']}';
      final doc = streams[iid]!;
      doc['state'] = 'paid';
      doc['paidBy'] = vecIdentity;
      (streams['${doc['wallet']}']?['openInvoices'] as Map?)?.removeWhere(
        (_, v) => v['invoiceId'] == iid,
      );
    } else if (entry == 'cancel') {
      final iid = '${o['invoice'][r'$stream']}';
      final doc = streams[iid]!;
      doc['state'] = 'cancelled';
      doc['closedUmid'] = umid;
      final wdoc = streams['${doc['wallet']}'];
      (wdoc?['openInvoices'] as Map?)?.removeWhere(
        (_, v) => v['invoiceId'] == iid,
      );
    } else {
      // AssignOwner: every $o stream becomes the identity's.
      for (final v in o.values) {
        final wid = '${(v as Map)[r'$stream']}';
        streams[wid]?['owner'] = assignOwnerAs ?? vecIdentity;
        if (!listLag && streams[wid] != null) {
          wallets.add(wallet(wid, address: '${streams[wid]!['address']}'));
        }
      }
    }
    return umid;
  }

  Future<http.Response> _handle(http.Request request) async {
    final host = request.url.host;
    final path = request.url.path;
    if (host.startsWith('node')) {
      // A transaction sent straight to a ledger node (a tenancy write enters
      // at its tenancy's node); anything else is a read.
      if (request.body.contains(r'"$tx"')) return _submit(request);
      return _node(request);
    }
    if (host == 'api.test') return _api(request);
    // A gateway.
    if (request.method == 'POST') return _submit(request);
    if (path.endsWith('/wallets')) {
      return _json([
        for (final w in wallets)
          {
            'id': w.id,
            'address': w.address,
            'network': w.chain,
            'key_method': w.keyMethod,
          },
      ]);
    }
    if (path.startsWith('/pregen-pool/claim/')) return _claim(request);
    if (path.startsWith('/console/stream/')) {
      final id = Uri.decodeComponent(path.substring('/console/stream/'.length));
      if (id == vecRegistryStream) {
        return _json({'tokens': gatewayRegistry ?? registry});
      }
      gatewayStreamReads.add(id);
      final doc = streams[id];
      return doc == null ? _json({'notFound': true}) : _json(doc);
    }
    return http.Response('{}', 404);
  }

  http.Response _json(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  http.Response _claim(http.Request request) {
    final parts = request.url.path.split('/');
    final alias = parts[3];
    final method = parts[5];
    final wid = claimIds[claimedChains.length];
    claimedChains.add(alias);
    final ledgerAddress = claimLedgerAddress ?? address(wid);
    streams[wid] = {'network': alias, 'address': ledgerAddress};
    return _json({
      'id': wid,
      'address': claimAnswerAddress ?? ledgerAddress,
      'key_method': method,
    });
  }

  Future<http.Response> _submit(http.Request request) async {
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    final tx = body[r'$tx'] as Map<String, dynamic>;
    final sigs = (body[r'$sigs'] as Map).cast<String, String>();
    final sigOk =
        sigs.length == 1 &&
        sigs.containsKey(vecIdentity) &&
        verifyPayload(
          al.canonicalJson(tx),
          sigs[vecIdentity]!,
          publicKeyFor(vecPrivateKey),
        );
    sent.add(SentTx(request.url.host, body, sigOk));
    // The script is for the INVOICE transactions: the claim's AssignOwner is
    // not what a test is about, and it always commits.
    final invoiceTx =
        tx[r'$entry'] == 'create' ||
        tx[r'$entry'] == 'cancel' ||
        tx[r'$entry'] == 'payinvoice';
    if (invoiceTx) onSubmit?.call(++_submits, tx);
    final act = (!invoiceTx || script.isEmpty)
        ? Act.commit
        : script.removeAt(0);
    switch (act.kind) {
      case 'dead':
        throw http.ClientException('connection refused', request.url);
      case 'refuse':
        return _refusal(act.message);
    }
    final umidOfBody = _umidOf(request.body, tx);
    if (invoiceTx && umids.contains(umidOfBody)) {
      return _refusal('Transaction Exists : $umidOfBody');
    }
    final refusal = _enforce(tx);
    if (refusal != null) return _refusal(refusal);
    final umid = _apply(tx, umidOfBody);
    switch (act.kind) {
      case 'lose':
        throw http.ClientException('connection reset', request.url);
      case 'commitThenRefuse':
        return _refusal(act.message);
      case 'noUmid':
        return _json({
          r'$summary': {'vote': 3, 'commit': 1},
        });
    }
    return _json({
      r'$umid': umid,
      r'$summary': {'vote': 3, 'commit': 1},
      r'$streams': {'new': []},
    });
  }

  http.Response _refusal(String message) => _json({
    r'$summary': {
      'vote': 3,
      'commit': 0,
      'errors': [message],
    },
  });

  // ---- the nodes -----------------------------------------------------------

  http.Response _node(http.Request request) {
    if (deadNodes.contains(request.url.host)) {
      return http.Response('down', 503);
    }
    final ids = [
      for (final s in (jsonDecode(request.body)[r'$streams'] as List))
        if (!'$s'.endsWith(':stream')) '$s',
    ];
    reads.add((request.url.host, ids));
    final out = <Object?>[];
    for (final id in ids) {
      if (unreadable.contains(id)) {
        out.add({'_id': id, 'locked': true});
        continue;
      }
      final doc = id == vecRegistryStream ? {'tokens': registry} : streams[id];
      if (doc == null) continue;
      // A FRESH COPY, as a read is.
      final copy = jsonDecode(jsonEncode(doc)) as Map<String, dynamic>;
      if ((lagOwner[id] ?? 0) > 0) {
        lagOwner[id] = lagOwner[id]! - 1;
        copy.remove('owner');
      }
      out.add({...copy, '_id': id, '_rev': '1-a'});
      out.add({'_id': '$id:stream', '_rev': '1-m', 'umid': 'u-$id'});
    }
    return _json(out);
  }

  // ---- the scanner ---------------------------------------------------------

  http.Response _api(http.Request request) {
    if (apiRefusals.isNotEmpty) {
      return _json({'error': apiRefusals.removeAt(0)}, 400);
    }
    final raw = apiRawBody;
    if (raw != null) return http.Response(raw, 200);
    api.add({
      'raw': request.body,
      'method': request.method,
      'path': request.url.path,
      'headers': request.headers,
      'body': jsonDecode(request.body),
    });
    return _json(apiResponse);
  }

  // ---- clients -------------------------------------------------------------

  VarnirClient clientFor({
    List<String> gateways = const ['https://gw1.test'],
    List<String> nodes = const ['https://node1.test'],
    int quorum = 1,
    String? invoicesContract = testnetInvoicesContract,
    bool allowSingleNode = false,
    bool gatewayFallback = false,
    String? apiBaseUrl = 'https://api.test',
  }) => VarnirClient(
    VarnirClientOptions(
      identity: vecIdentity,
      privateKey: vecPrivateKey,
      gateways: gateways,
      apiBaseUrl: apiBaseUrl,
      assignOwnerContract: vecAssignContract,
      transferContract: vecTransferContract,
      invoicesContract: invoicesContract,
      allowSingleNodeInvoiceReads: allowSingleNode,
      tokenRegistryStream: vecRegistryStream,
      ledgerNodes: nodes,
      nodeReadQuorum: quorum,
      nodeReadGatewayFallback: gatewayFallback,
      nodeReadTimeout: const Duration(seconds: 2),
      httpClient: client,
    ),
  );
}

/// Zero delays and the real clock; restore with the returned callback.
void Function() fastInvoiceTiming() {
  final savedDelays = claimedWalletReadDelays;
  final savedRetryDelay = invoiceRegisterRetryDelay;
  final savedRetries = invoiceRegisterRetries;
  final savedNow = invoiceNowMs;
  claimedWalletReadDelays = const [
    Duration.zero,
    Duration.zero,
    Duration.zero,
    Duration.zero,
    Duration.zero,
  ];
  invoiceRegisterRetryDelay = Duration.zero;
  return () {
    claimedWalletReadDelays = savedDelays;
    invoiceRegisterRetryDelay = savedRetryDelay;
    invoiceRegisterRetries = savedRetries;
    invoiceNowMs = savedNow;
  };
}
