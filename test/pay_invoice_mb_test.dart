// M-B: a tenancy member's invoice payment with tag-free tenancy fees on
// (the held-fee decision for policy members).
//
// test/vectors/pay-invoice-mb.json is generated FROM @varnir/chain-client by
// generate-pay-invoice-mb.ts and copied in by
// copy-vectors.sh (format: README-pay-invoice.md beside it). A separate file,
// so the count guards on pay-invoice-tenancy.json stay where they are. The
// payInvoice flow tests below run against the faithful fake ledger
// (invoice_world.dart), as pay_invoice_tenancy_test.dart does.
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/src/client.dart' show invoiceNodeReadOverride;
import 'package:varnir/varnir.dart';

import 'invoice_world.dart';
import 'support.dart';

List<Map<String, dynamic>> _cases(Map<String, dynamic> v, String key) =>
    (v[key] as List).cast<Map<String, dynamic>>();

Map<String, dynamic>? _m(Object? v) =>
    v == null ? null : (v as Map).cast<String, dynamic>();

Future<VarnirError> _err(Future<Object?> f) async {
  try {
    await f;
  } on VarnirError catch (e) {
    return e;
  }
  fail('expected a VarnirError, but the call returned');
}

/// Fakes each node's answer to the switch read from a vector's `replies`:
/// "down" (or no entry) is a failed request, otherwise `{status, body}`.
({http.Client client, List<String> asked, List<String> bodies}) _switchNodes(
  Map<String, dynamic> replies,
) {
  final asked = <String>[];
  final bodies = <String>[];
  final client = MockClient((request) async {
    final url = request.url.toString();
    asked.add(url);
    bodies.add(request.body);
    final reply = replies[url.substring(0, url.length - '/a/stream'.length)];
    if (reply is! Map) {
      throw http.ClientException('ECONNREFUSED', request.url);
    }
    return http.Response(reply['body'] as String, reply['status'] as int);
  });
  return (client: client, asked: asked, bodies: bodies);
}

void main() {
  group('pay-invoice-mb.json', _vectors);
  group('payInvoice under M-B', _flow);
}

void _vectors() {
  final v = loadVectors('pay-invoice-mb.json');
  final ctx = _m(v['context'])!;

  test('every case is driven (exact counts)', () {
    expect(v.keys.toList()..sort(), [
      'approvals',
      'confirms',
      'context',
      'proposals',
      'switchReads',
    ]);
    expect(
      [
        for (final k in ['approvals', 'switchReads', 'proposals', 'confirms'])
          _cases(v, k).length,
      ],
      [15, 17, 8, 14],
    );
  });

  test('approvals: tagged and tag-free on skips the policy and approval '
      'refusals only', () {
    for (final c in _cases(v, 'approvals')) {
      final k = _m(c['key']);
      final g = _m(c['give'])!;
      final key = k == null
          ? null
          : PayInvoiceKey(
              stake: k['stake'] as int,
              hash: k['hash'] as String?,
              policy: _m(k['policy']),
            );
      final give = (
        network: g['network'] as String,
        token: g['token'] as String,
        amount: g['amount'] as String,
      );
      // A case without tagFreeOn calls without it (OFF).
      final got = c.containsKey('tagFreeOn')
          ? payInvoiceApprovalProblem(
              _m(c['payerDoc']),
              key,
              give,
              tagged: c['tagged'] as bool,
              tenancyInvoice: c['tenancyInvoice'] as bool,
              tagFreeOn: c['tagFreeOn'] as bool,
            )
          : payInvoiceApprovalProblem(
              _m(c['payerDoc']),
              key,
              give,
              tagged: c['tagged'] as bool,
              tenancyInvoice: c['tenancyInvoice'] as bool,
            );
      final e = _m(c['expected']);
      expect(
        got == null ? null : {'code': got.code.wire, 'message': got.message},
        e,
        reason: '${c['name']}',
      );
    }
  });

  test(
    'switchReads: ON only for a majority of distinct nodes, else OFF',
    () async {
      for (final c in _cases(v, 'switchReads')) {
        final fake = _switchNodes(_m(c['replies'])!);
        clearTagFreeSwitchCache();
        final on = await readTagFreeFeesOnFromNodes(
          fake.client,
          (c['nodes'] as List).cast<String>(),
          c['cryptoTransferId'] as String,
          fresh: true,
        );
        clearTagFreeSwitchCache();
        expect(on, c['expected'], reason: '${c['name']}');
        expect(fake.asked..sort(), c['asked'], reason: '${c['name']}');
        for (final b in fake.bodies) {
          expect(jsonDecode(b), c['body'], reason: '${c['name']}');
        }
      }
    },
  );

  test('switch reads are cached 2 min, unless fresh', () async {
    final on = _cases(
      v,
      'switchReads',
    ).firstWhere((c) => c['name'] == 'all-four-on');
    final fake = _switchNodes(_m(on['replies'])!);
    final nodes = (on['nodes'] as List).cast<String>();
    final id = on['cryptoTransferId'] as String;
    clearTagFreeSwitchCache();
    addTearDown(clearTagFreeSwitchCache);
    expect(await readTagFreeFeesOnFromNodes(fake.client, nodes, id), isTrue);
    expect(await readTagFreeFeesOnFromNodes(fake.client, nodes, id), isTrue);
    expect(fake.asked, hasLength(4), reason: 'the second read is cached');
    expect(
      await readTagFreeFeesOnFromNodes(fake.client, nodes, id, fresh: true),
      isTrue,
    );
    expect(fake.asked, hasLength(8), reason: 'fresh asks the nodes again');
    final later = DateTime.now().millisecondsSinceEpoch + 121000;
    expect(
      await readTagFreeFeesOnFromNodes(
        fake.client,
        nodes,
        id,
        nowMs: () => later,
      ),
      isTrue,
    );
    expect(fake.asked, hasLength(12));
  });

  test('a switch read no node answered is cached 30 s only', () async {
    final down = _cases(
      v,
      'switchReads',
    ).firstWhere((c) => c['name'] == 'all-down-is-off');
    final fake = _switchNodes(_m(down['replies'])!);
    final nodes = (down['nodes'] as List).cast<String>();
    final id = down['cryptoTransferId'] as String;
    clearTagFreeSwitchCache();
    addTearDown(clearTagFreeSwitchCache);
    expect(await readTagFreeFeesOnFromNodes(fake.client, nodes, id), isFalse);
    expect(await readTagFreeFeesOnFromNodes(fake.client, nodes, id), isFalse);
    expect(fake.asked, hasLength(4));
    final later = DateTime.now().millisecondsSinceEpoch + 31000;
    expect(
      await readTagFreeFeesOnFromNodes(
        fake.client,
        nodes,
        id,
        nowMs: () => later,
      ),
      isFalse,
    );
    expect(fake.asked, hasLength(8));
  });

  test('proposals expose the invoice and the escrowed fee', () async {
    for (final c in _cases(v, 'proposals')) {
      final id = c['id'] as String;
      final client = VarnirClient(
        VarnirClientOptions(
          identity: ctx['identity'] as String,
          privateKey: ctx['privateKey'] as String,
          gateways: const [vecGateway],
          httpClient: MockClient((request) async {
            if (request.url.path == '/console/stream/$id') {
              return http.Response(jsonEncode(c['doc']), 200);
            }
            return http.Response('{"notFound":true}', 200);
          }),
        ),
      );
      final p = (await client.getTransferProposal(id))!;
      final r = p.recipient;
      final inv = p.invoice;
      expect(
        {
          'entry': p.entry,
          'recipient': r == null
              ? null
              : {
                  'stream': r.stream,
                  if (r.wallet != null) 'wallet': r.wallet,
                  if (r.toAddress != null) 'toAddress': r.toAddress,
                },
          'invoice': inv == null ? null : {'id': inv.id, 'wallet': inv.wallet},
          'tenantFee': p.tenantFee,
        },
        c['expected'],
        reason: '${c['name']}',
      );
    }
  });

  test('confirms: payinvoice names the invoice, its wallet and the creator '
      'shard, in the signed order', () async {
    addTearDown(() => invoiceNodeReadOverride = null);
    final ownWire = publicKeyFor(ctx['privateKey'] as String);
    for (final c in _cases(v, 'confirms')) {
      final name = '${c['name']}';
      final identity = c['identity'] as String;
      final proposalId = c['proposalId'] as String;
      final posted = <Map<String, dynamic>>[];
      final client = VarnirClient(
        VarnirClientOptions(
          identity: identity,
          privateKey: ctx['privateKey'] as String,
          gateways: const [vecGateway],
          ledgerNodes: const ['https://node1.test', 'https://node2.test'],
          transferContract: ctx['cryptoTransfer'] as String,
          namespace: ctx['namespace'] as String,
          httpClient: MockClient((request) async {
            if (request.method == 'POST') {
              posted.add(jsonDecode(request.body) as Map<String, dynamic>);
              return http.Response(
                jsonEncode({
                  r'$umid': 'cd' * 32,
                  r'$summary': {'commit': 1, 'errors': []},
                }),
                200,
              );
            }
            final id = Uri.decodeComponent(
              request.url.path.substring('/console/stream/'.length),
            );
            if (id == proposalId) {
              return http.Response(jsonEncode(c['proposal']), 200);
            }
            if (id == '$identity:stream') {
              return http.Response(
                jsonEncode({
                  'authorities': [
                    {
                      'public': ownWire,
                      'type': 'secp256k1',
                      'stake': 100,
                      'label': 'owner',
                    },
                  ],
                }),
                200,
              );
            }
            return http.Response('{"restrictions":{}}', 200);
          }),
        ),
      );
      final streams = _m(c['streams'])!;
      invoiceNodeReadOverride = (ids) async => {
        for (final id in ids)
          id: streams[id] == 'unreadable'
              ? const NodeReadResult.failed('no quorum of nodes answered')
              : NodeReadResult.ok(
                  streams.containsKey(id)
                      ? jsonDecode(jsonEncode(streams[id]))
                            as Map<String, dynamic>
                      : null,
                ),
      };
      final expected = _m(c['expected'])!;
      if (expected.containsKey('error')) {
        final e = await _err(client.confirmTransfer(proposalId));
        expect(
          {'code': e.code.wire, 'message': e.message},
          expected['error'],
          reason: name,
        );
        expect(posted, isEmpty, reason: '$name: nothing was signed');
        continue;
      }
      await client.confirmTransfer(proposalId);
      expect(posted, hasLength(1), reason: name);
      final tx = Map<String, dynamic>.of(_m(posted.single[r'$tx'])!);
      expect(tx.remove(r'$expire'), isA<int>(), reason: name);
      expect(tx, expected['tx'], reason: name);
      // Key order is the signed bytes' order.
      expect(
        (tx[r'$o'] as Map).keys.toList(),
        (_m(expected['tx'])![r'$o'] as Map).keys.toList(),
        reason: name,
      );
    }
    invoiceNodeReadOverride = null;
  });
}

// ---- the payment flow -------------------------------------------------------

late InvoiceWorld env;
late void Function() restore;

const _amount = '2500000';
const _day = 86400000;
final _tid = '7e' * 32;
String get _key => invoiceIndexKey('niles', usdt, _amount);
int _now() => DateTime.now().millisecondsSinceEpoch;
final _keyHash = sha256.convert(utf8.encode(vecOwnWireKey)).toString();
const _switchId = '$vecTransferContract:data';

Map<String, dynamic> _fc() => {
  'version': 3,
  'shards': 4,
  'rates': {
    'transfer': {'bps': 10, 'flat': '1000'},
  },
};

Map<String, dynamic> _master() => {
  'kind': 'varnir.tenant',
  'tenantId': _tid,
  'feeConfig': _fc(),
  'signing': {'mode': 'membership'},
  'suspended': false,
};

/// The world of pay_invoice_tenancy_test.dart: a tenancy invoice of another
/// creator, the creator's shard, the wallet index, and this payer (a member
/// of the invoice's tenancy unless [member] is false) with [payer] on its
/// stream and its key at [stake].
void _stage({
  bool member = true,
  int stake = 100,
  Map<String, dynamic>? payer,
}) {
  env.streams[w1] = InvoiceWorld.walletDoc(w1, {
    'openInvoices': {
      _key: {'invoiceId': invInvoice, 'expires': 4102444800000},
    },
  });
  env.streams[invInvoice] = {
    'kind': 'varnir.invoice',
    'state': 'open',
    'creator': otherIdentity,
    'wallet': w1,
    'key': _key,
    'network': 'niles',
    'token': usdt,
    'amount': _amount,
    'expires': 4102444800000,
    'tenantId': _tid,
    'fees': {
      'service': {'bps': 100, 'min': '250000', 'flat': '0'},
      'deposit': null,
    },
  };
  env.streams[_tid] = _master();
  final index = shardIndexFor(otherIdentity, _fc());
  env.streams[shardStreamId(_tid, index)] = {
    'kind': 'varnir.tenant.shard',
    'tenantId': _tid,
    'index': index,
    'copy': {
      'epoch': 1,
      'validUntil': 4102444800000,
      'tenantId': _tid,
      'seq': 1,
      'feeConfig': _fc(),
      'suspended': false,
      'creditPrices': {'invoice.service': 5},
    },
  };
  env.streams[vecIdentity] = {
    'layer2': {
      'niles': {
        usdt: {'balance': '9000000'},
      },
    },
    if (member)
      'tm': {
        'h': tenantMemberHash(_master(), vecIdentity),
        'issued': 10,
        'expires': _now() + 10 * _day,
        'm': _tid,
      },
    ...?payer,
  };
  env.streams['$vecIdentity:stream'] = {
    'authorities': [
      {'public': vecOwnWireKey, 'stake': stake, 'type': 'secp256k1'},
    ],
  };
}

/// The switch, as every node serves it.
void _switch(bool on) => env.streams[_switchId] = {
  'data': {
    'tenantFeeFromIdentity': {'enabled': on},
  },
};

Map<String, dynamic> _policy(Map<String, dynamic> policy) => {
  'restrictions': {
    _keyHash: {'policy': policy},
  },
};

int get _switchReads =>
    [for (final r in env.reads) ...r.$2].where((id) => id == _switchId).length;

void _flow() {
  setUp(() {
    env = InvoiceWorld();
    restore = fastInvoiceTiming();
  });
  tearDown(() => restore());

  test('a policy key pays tagged with the switch on, and is refused off '
      'reading it fresh', () async {
    _stage(stake: 0, payer: _policy({'rules': <String, dynamic>{}}));
    final client = env.clientFor();
    final off = await _err(client.payInvoice(invInvoice));
    expect(off.code, VarnirErrorCode.validation);
    expect(
      off.message,
      contains('spending policy cannot send a payment tagged'),
    );
    expect(env.sent, isEmpty);
    expect(_switchReads, 1, reason: 'read just before signing');

    _switch(true);
    final paid = await client.payInvoice(invInvoice);
    final tx = env.sent.single.tx;
    expect(tx[r'$entry'], 'payinvoice');
    expect(((tx[r'$i'] as Map)['owner'] as Map)['tenant']['id'], _tid);
    expect(paid.payerFee, isNot('0'));
    expect(_switchReads, 2, reason: 'fresh: never the cached answer');
  });

  for (final how in ['treasury', 'cosign']) {
    test('a tagged payment that needs approval ($how) is sent with the '
        'switch on, refused off', () async {
      _stage(
        stake: 0,
        payer: how == 'treasury'
            ? {'hasTreasury': true, 'requiresTreasury': '1000'}
            : _policy({'coSignOver': '1000'}),
      );
      _switch(false);
      final e = await _err(env.clientFor().payInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.validation);
      expect(env.sent, isEmpty);
      _switch(true);
      await env.clientFor().payInvoice(invInvoice);
      expect(env.sent, hasLength(1));
      expect(
        ((env.sent.single.tx[r'$i'] as Map)['owner'] as Map)['tenant']['id'],
        _tid,
      );
    });
  }

  test('a switch read that fails is OFF', () async {
    _stage(stake: 0, payer: _policy({'rules': <String, dynamic>{}}));
    _switch(true);
    env.unreadable.add(_switchId);
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.validation);
    expect(e.message, contains('spending policy'));
    expect(env.sent, isEmpty);
  });

  test('an untagged tenancy invoice payment that needs approval stays '
      'refused and reads no switch', () async {
    _stage(
      member: false,
      stake: 0,
      payer: {'hasTreasury': true, 'requiresTreasury': '1000'},
    );
    _switch(true);
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.validation);
    expect(e.message, contains('a tenancy invoice'));
    expect(env.sent, isEmpty);
    expect(_switchReads, 0);
  });

  test("the owner key's member payment never reads the switch", () async {
    _stage();
    _switch(true);
    await env.clientFor().payInvoice(invInvoice);
    expect(env.sent, hasLength(1));
    expect(_switchReads, 0);
  });

  test('a key not listed stays retryable and reads no switch', () async {
    _stage();
    _switch(true);
    env.streams['$vecIdentity:stream'] = {'authorities': <Object?>[]};
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.nodeUnreachable);
    expect(_switchReads, 0);
    expect(env.sent, isEmpty);
  });
}
