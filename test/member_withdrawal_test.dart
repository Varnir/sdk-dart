// W2, the member-paid L1 withdrawal, and quoteTenantFee.
//
// Ported from chain-client test/tenant-tag.test.ts (the W2 block) and the
// Python SDK's tests/test_member_withdrawal.py. Spec:
// the W2 port spec. The expected values are computed
// here independently of the SDK: shard id = sha256(tenantId + "tenant.shard."
// + index), index = the priority map's entry else the first 8 hex of
// sha256(sender id) mod shards, fee = floor(amount * bps / 10000) + flat, and
// a sub-tenancy pays the parent's base plus its own overlay.
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

final _tenant = 'a' * 64;
final _sub = 'd' * 64;
final _l1To = '0x${'ab' * 20}';
const _wRates = {
  'transfer': {'bps': 100, 'flat': '5'},
  'withdrawal': {'bps': 200, 'flat': '7'},
};
const _off =
    'Tenants - a shard named without a tenant id needs tag-free fees (tenantFeeFromIdentity), which are not on';
const _nameShard =
    r'Tenants - this identity belongs to a tenancy: name its shard ($o.tenant)';

String _h(String text) => sha256.convert(utf8.encode(text)).toString();

String _shard(String tenantId, String sender, int shards) => _h(
  '${tenantId}tenant.shard.${int.parse(_h(sender).substring(0, 8), radix: 16) % shards}',
);

Map<String, dynamic> _asMap(Object? v) => (v as Map).cast<String, dynamic>();

Map<String, dynamic> _master({
  String? tenantId,
  Map<String, dynamic> over = const {},
}) {
  final id = tenantId ?? _tenant;
  return {
    '_id': id,
    '_rev': '5-0',
    'kind': 'varnir.tenant',
    'tenantId': id,
    'suspended': false,
    'signing': {'mode': 'membership'},
    'feeConfig': {
      'version': 2,
      'shards': 4,
      'rates': jsonDecode(jsonEncode(_wRates)),
    },
    ...over,
  };
}

Map<String, dynamic> _subMaster({Map<String, dynamic>? rates}) => _master(
  tenantId: _sub,
  over: {
    'parentId': _tenant,
    'feeConfig': {
      'version': 7,
      'shards': 2,
      'rates':
          rates ??
          {
            'withdrawal': {'bps': 30, 'flat': '1'},
          },
    },
  },
);

Map<String, dynamic> _member(
  Map<String, dynamic> master, {
  bool withM = true,
}) => {
  '_id': vecIdentity,
  '_rev': '9-0',
  'tm': {
    'h': tenantMemberHash(master, vecIdentity),
    'issued': 1,
    if (withM) 'm': master['tenantId'],
  },
};

Map<String, dynamic> _plain() => {
  r'$contract': '0' * 64,
  r'$namespace': 'varnir',
  r'$entry': 'sign',
  r'$i': {
    'owner': {
      r'$stream': vecIdentity,
      'network': 'SEP',
      'token': '#native',
      'amount': '10000',
      'to': _l1To,
    },
  },
  r'$r': <String, dynamic>{},
  r'$expire': 1800000000000,
};

MembershipTransfer _build({
  Map<String, dynamic>? tx,
  String amount = '10000',
  String? tenantId,
  Map<String, dynamic>? master,
  Map<String, dynamic>? parent,
  Map<String, dynamic>? senderState,
  String? maxFee,
}) {
  final m = master ?? _master();
  return buildMemberWithdrawal(
    tx: tx ?? _plain(),
    from: vecIdentity,
    amount: amount,
    tenantId: tenantId ?? _tenant,
    master: m,
    parent: parent,
    senderState: senderState ?? _member(m),
    maxFee: maxFee,
  );
}

VarnirErrorCode _code(void Function() fn) {
  try {
    fn();
  } on VarnirError catch (e) {
    return e.code;
  }
  fail('expected a VarnirError');
}

http.Response _reject(String message) => http.Response(
  jsonEncode({
    r'$summary': {
      'commit': 0,
      'errors': [message],
    },
    r'$umid': 'U',
  }),
  200,
);

http.Response _committed(String umid) => http.Response(
  jsonEncode({
    r'$summary': {'commit': 1, 'errors': []},
    r'$umid': umid,
  }),
  200,
);

/// Four ledger nodes holding [streams] and a gateway. A member's withdrawal
/// enters at a node (`nodePosts`); the plain withdrawal goes through the
/// gateway (`gatewayPosts`). [reply] answers a write by the tx it carries
/// (null = committed); [balance] and a one-unit order-book reservation make
/// the advisory check observable.
class _Net {
  _Net(this.streams);

  final Map<String, Map<String, dynamic>> streams;
  final reads = <String>[];
  final nodePosts = <({String host, Map<String, dynamic> tx})>[];
  final gatewayPosts = <Map<String, dynamic>>[];
  var writes = 0;
  Object? Function(int write, Map<String, dynamic> tx) reply = (_, _) => null;
  bool Function(List<String> ids)? readDown;
  String? balance;

  late final http.Client http_ = MockClient((request) async {
    final host = request.url.host;
    if (host == 'gateway.test') {
      final path = request.url.path;
      if (path.startsWith('/console/stream/')) {
        return http.Response(
          jsonEncode(
            balance == null
                ? {'notFound': true}
                : {
                    '_id': vecIdentity,
                    'layer2': {
                      'SEP': {
                        '#native': {'balance': balance},
                      },
                    },
                  },
          ),
          200,
        );
      }
      if (path == '/book/orders') {
        return http.Response(
          jsonEncode(
            balance == null
                ? []
                : [
                    {
                      'orderHash': 'h1',
                      'order': {
                        'maker': vecIdentity,
                        'give': {
                          'network': 'SEP',
                          'token': '#native',
                          'amount': '1',
                        },
                      },
                    },
                  ],
          ),
          200,
        );
      }
      if (path == '/orders') return http.Response('[]', 200);
      if (request.method == 'POST') {
        final tx = _asMap(jsonDecode(request.body)[r'$tx']);
        gatewayPosts.add(tx);
        return _answer(tx);
      }
      return http.Response('{}', 200);
    }
    if (request.url.path == '/a/stream') {
      final ids = (_asMap(jsonDecode(request.body))[r'$streams'] as List)
          .cast<String>();
      if (readDown != null && readDown!(ids)) {
        throw http.ClientException('down', request.url);
      }
      reads.add(ids.first);
      return http.Response(
        jsonEncode([
          for (final id in ids)
            if (streams.containsKey(id.replaceAll(':stream', '')))
              id.endsWith(':stream') ? {'_id': id, '_rev': '1-0'} : streams[id],
        ]),
        200,
      );
    }
    final tx = _asMap(jsonDecode(request.body)[r'$tx']);
    nodePosts.add((host: host, tx: tx));
    return _answer(tx);
  });

  http.Response _answer(Map<String, dynamic> tx) {
    writes++;
    final a = reply(writes, tx);
    if (a is Exception) throw a;
    if (a is http.Response) return a;
    return _committed('UMID-$writes');
  }

  /// Every write, in order.
  int get posts => nodePosts.length + gatewayPosts.length;
}

final _nodes = [for (var n = 1; n <= 4; n++) 'https://node$n.test'];

VarnirClient _client(_Net net) => VarnirClient(
  VarnirClientOptions(
    identity: vecIdentity,
    privateKey: vecPrivateKey,
    gateways: const [vecGateway],
    transferContract: vecTransferContract,
    tokenRegistryStream: vecRegistryStream,
    httpClient: net.http_,
    ledgerNodes: _nodes,
    nodeReadTimeout: const Duration(milliseconds: 200),
  ),
);

// 0.00000000000001 of an 18-decimals native coin = 10000 raw.
Future<SendResult> _withdraw(VarnirClient c, {String? cap}) => c.send(
  chain: 'sep',
  to: _l1To,
  amount: '0.00000000000001',
  settlement: Settlement.l1,
  maxTenantFee: cap,
);

Matcher _refusal(VarnirErrorCode code, [String? text]) => isA<VarnirError>()
    .having((e) => e.code, 'code', code)
    .having((e) => e.message, 'message', contains(text ?? ''));

void main() {
  group('buildMemberWithdrawal', () {
    test(
      'names the shard unsigned with a bound and no id; the withdrawal fee is quoted; key order',
      () {
        final plain = _plain();
        final built = _build(tx: plain);
        final shard = _shard(_tenant, vecIdentity, 4);
        final tx = built.tx;
        expect(tx[r'$i']['owner'], {
          ..._asMap(_plain()[r'$i']['owner']),
          'tenant': {'version': 2},
        });
        expect(tx[r'$o'], {
          'tenant': {r'$stream': shard},
        });
        expect((tx[r'$i'] as Map).containsKey('tenant'), isFalse);
        expect(tx[r'$r'], <String, dynamic>{}, reason: r'no $r.tenant');
        // rates.withdrawal: floor(10000 * 200 / 10000) + 7 = 207.
        expect(built.quote.fee, '207');
        expect(built.quote.total, '10207');
        expect(built.quote.base, isNull);
        expect(built.quote.overlay, isNull);
        expect(built.shardId, shard);
        expect(built.entryLabel, _tenant);
        expect(jsonEncode(plain), jsonEncode(_plain()), reason: 'not mutated');
        // Key order is the signed bytes: $o after $r, $expire last.
        expect(tx.keys.toList(), [
          r'$contract',
          r'$namespace',
          r'$entry',
          r'$i',
          r'$r',
          r'$o',
          r'$expire',
        ]);
        expect((tx[r'$i']['owner'] as Map).keys.last, 'tenant');
      },
    );

    test('the fee rounds down and a priority shard is used', () {
      final m = _master(
        over: {
          'feeConfig': {
            'version': 3,
            'shards': 4,
            'priority': {vecIdentity: 257},
            'rates': {
              'withdrawal': {'bps': 33, 'flat': '2'},
            },
          },
        },
      );
      final built = _build(amount: '12345', master: m);
      // floor(12345 * 33 / 10000) = floor(40.7385) = 40, + 2 flat.
      expect(built.quote.fee, '42');
      expect(built.quote.total, '12387');
      expect(built.shardId, _h('${_tenant}tenant.shard.257'));
      expect(built.tx[r'$i']['owner']['tenant'], {'version': 3});
    });

    test(
      'a cap is signed as maxFee; below the quote or malformed it is refused',
      () {
        expect(_build(maxFee: '207').tx[r'$i']['owner']['tenant'], {
          'version': 2,
          'maxFee': '207',
        });
        expect(
          () => _build(maxFee: '206'),
          throwsA(
            _refusal(
              VarnirErrorCode.validation,
              "This identity's tenancy now charges a fee of 207 on this withdrawal, above the 206 agreed. Nothing was signed; review the fee and send again.",
            ),
          ),
        );
        expect(
          () => _build(maxFee: '2.5'),
          throwsA(
            _refusal(
              VarnirErrorCode.validation,
              "maxTenantFee must be a whole-number string in the asset's smallest unit",
            ),
          ),
        );
      },
    );

    test(
      'no withdrawal rate: fee 0, the shard still named, a cap of "0" valid',
      () {
        final m = _master(
          over: {
            'feeConfig': {
              'version': 2,
              'shards': 4,
              'rates': {
                'transfer': {'bps': 100, 'flat': '5'},
              },
            },
          },
        );
        final free = _build(master: m);
        expect(free.quote.fee, '0');
        expect(free.quote.total, '10000');
        expect(free.tx[r'$o'], {
          'tenant': {r'$stream': _shard(_tenant, vecIdentity, 4)},
        });
        expect(_build(master: m, maxFee: '0').tx[r'$i']['owner']['tenant'], {
          'version': 2,
          'maxFee': '0',
        });
        expect(
          _code(() => _build(maxFee: '0')),
          VarnirErrorCode.validation,
          reason: 'a fee of 207 above a cap of 0',
        );
      },
    );

    test(
      r'a sub-tenancy signs parentVersion and $r.parent and pays base + overlay',
      () {
        final sub = _subMaster();
        final built = _build(tenantId: _sub, master: sub, parent: _master());
        expect(built.tx[r'$i']['owner']['tenant'], {
          'version': 7,
          'parentVersion': 2,
        });
        expect(built.tx[r'$r'], {'parent': _tenant});
        // base: the parent's 200 bps of 10000 = 200, + 7 = 207; overlay:
        // 30 bps of 10000 = 30, + 1 = 31.
        expect(built.quote.toJson(), {
          'fee': '238',
          'total': '10238',
          'base': '207',
          'overlay': '31',
        });
        expect(built.shardId, _shard(_sub, vecIdentity, 2));
        expect(built.entryLabel, _tenant);
        expect(built.tx.keys.last, r'$expire');
      },
    );

    test('refusals, in the reference order', () {
      final sub = _subMaster();
      expect(
        () => _build(tenantId: _sub, master: sub),
        throwsA(
          _refusal(
            VarnirErrorCode.notFound,
            "The sub-tenant's parent master could not be read.",
          ),
        ),
      );
      expect(
        () => _build(
          master: _master(
            over: {
              'signing': {'mode': 'live'},
            },
          ),
        ),
        throwsA(
          _refusal(
            VarnirErrorCode.tenantNeedsGateway,
            'This tenant signs every operation (signing live): withdraw through the tenant gateway.',
          ),
        ),
      );
      expect(
        _code(() => _build(senderState: {})),
        VarnirErrorCode.tenantNotMember,
      );
      expect(
        _code(
          () => _build(
            master: _master(over: {'revokedBefore': 5}),
            senderState: _member(_master()),
          ),
        ),
        VarnirErrorCode.tenantNotMember,
      );
      expect(
        () => _build(amount: '0'),
        throwsA(
          _refusal(
            VarnirErrorCode.validation,
            'amount must be a positive whole-number string',
          ),
        ),
      );
      expect(
        () => _build(tenantId: 'nope'),
        throwsA(
          _refusal(
            VarnirErrorCode.validation,
            'the tenancy id must be the 64-character hex id of a tenant master',
          ),
        ),
      );
      expect(
        () => _build(master: _master(over: {'kind': 'other'})),
        throwsA(
          _refusal(VarnirErrorCode.notFound, '$_tenant is not a tenant stream'),
        ),
      );
      expect(
        () => _build(
          master: _master(
            over: {
              'feeConfig': {'version': 2},
            },
          ),
        ),
        throwsA(
          _refusal(
            VarnirErrorCode.validation,
            'The tenant has no usable fee config.',
          ),
        ),
      );
    });

    // The reference refuses every quote/shard failure as VALIDATION with the
    // plain message (refuse(e.message)): no Dart type name leaks into it.
    Matcher plainValidation(String message) => isA<VarnirError>()
        .having((e) => e.code, 'code', VarnirErrorCode.validation)
        .having((e) => e.message, 'message', message);
    Map<String, dynamic> withRates(Object? withdrawal, {Object? priority}) =>
        _master(
          over: {
            'feeConfig': {
              'version': 2,
              'shards': 4,
              'priority': ?priority,
              'rates': {'withdrawal': withdrawal},
            },
          },
        );

    test('a bps that is not a whole number: VALIDATION, plain message', () {
      final m = withRates({'bps': 'abc', 'flat': '7'});
      expect(
        () => _build(master: m),
        throwsA(plainValidation('not a whole number: abc')),
      );
    });

    test('a rate that is not an object: VALIDATION, plain message', () {
      final m = withRates('oops');
      expect(
        () => _build(master: m),
        throwsA(plainValidation('the rate for withdrawal is malformed')),
      );
    });

    test('a malformed priority map: VALIDATION, plain message', () {
      final m = withRates(
        {'bps': 200, 'flat': '7'},
        priority: {vecIdentity: 3},
      );
      expect(
        () => _build(master: m),
        throwsA(
          plainValidation("the tenant's priority shard map is malformed"),
        ),
      );
    });

    test('quoteMemberFee prices either op', () {
      expect(quoteMemberFee(_master(), null, 'transfer', '10000').toJson(), {
        'fee': '105',
      });
      expect(quoteMemberFee(_master(), null, 'withdrawal', '10000').toJson(), {
        'fee': '207',
      });
      final split = quoteMemberFee(
        _subMaster(),
        _master(),
        'withdrawal',
        '10000',
      );
      expect(split.toJson(), {'base': '207', 'overlay': '31', 'fee': '238'});
      expect(split.toJson().keys.toList(), ['base', 'overlay', 'fee']);
    });
  });

  group('send() to L1 as a member (W2)', () {
    test(
      r'one write, $entry sign, the shard named, entered at the tenant node, result.tenant set',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)});
        final result = await _withdraw(_client(net));
        expect(net.gatewayPosts, isEmpty);
        expect(net.nodePosts, hasLength(1));
        final post = net.nodePosts.single;
        final shard = _shard(_tenant, vecIdentity, 4);
        expect(post.tx[r'$entry'], 'sign');
        expect(post.tx[r'$i']['owner']['tenant'], {'version': 2});
        expect(post.tx[r'$o'], {
          'tenant': {r'$stream': shard},
        });
        expect(post.tx[r'$r'], <String, dynamic>{});
        expect(post.tx.keys.last, r'$expire');
        expect(
          post.host,
          Uri.parse(
            entryNodeOrder(_nodes, tenantEntryLabel(_tenant)).first,
          ).host,
        );
        expect(result.settledOn, 'l1');
        expect(result.tenant!.shardId, shard);
        expect(result.tenant!.quote.fee, '207');
        expect(result.tenant!.quote.total, '10207');
      },
    );

    test('the advisory balance check counts amount + fee (10207)', () async {
      final m = _master();
      // A one-unit reservation: available = balance - 1.
      final short = _Net({_tenant: m, vecIdentity: _member(m)})
        ..balance = '10207';
      await expectLater(
        _withdraw(_client(short)),
        throwsA(
          _refusal(VarnirErrorCode.insufficientBalance, 'amount 10207 exceeds'),
        ),
      );
      expect(short.posts, 0);
      final enough = _Net({_tenant: m, vecIdentity: _member(m)})
        ..balance = '10208';
      await _withdraw(_client(enough));
      expect(enough.nodePosts, hasLength(1));
    });

    test(
      'maxTenantFee "300" is signed as maxFee; the transfer quote "105" is refused before signing',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)});
        await _withdraw(_client(net), cap: '300');
        expect(net.nodePosts.single.tx[r'$i']['owner']['tenant'], {
          'version': 2,
          'maxFee': '300',
        });
        await expectLater(
          _withdraw(_client(net), cap: '105'),
          throwsA(
            _refusal(
              VarnirErrorCode.validation,
              'fee of 207 on this withdrawal, above the 105 agreed',
            ),
          ),
        );
        await expectLater(
          _withdraw(_client(net), cap: '1e3'),
          throwsA(_refusal(VarnirErrorCode.validation, 'maxTenantFee must')),
        );
        expect(net.posts, 1, reason: 'nothing signed or sent after the first');
      },
    );

    test(
      'a hub user: its cap is ignored and the plain withdrawal goes out',
      () async {
        final net = _Net({
          vecIdentity: {'_id': vecIdentity, '_rev': '1-0'},
        });
        final result = await _withdraw(_client(net), cap: '0');
        expect(net.nodePosts, isEmpty);
        expect(net.gatewayPosts, hasLength(1));
        expect(net.gatewayPosts.single.containsKey(r'$o'), isFalse);
        expect(result.tenant, isNull);
      },
    );

    final notMembers = <String, Map<String, Map<String, dynamic>>>{
      'no record': {
        _tenant: _master(),
        vecIdentity: {'_id': vecIdentity, '_rev': '9-0'},
      },
      'no m': {
        _tenant: _master(),
        vecIdentity: _member(_master(), withM: false),
      },
      'stopped': {
        _tenant: _master(over: {'suspended': true}),
        vecIdentity: _member(_master()),
      },
      'live signing': {
        _tenant: _master(
          over: {
            'signing': {'mode': 'live'},
          },
        ),
        vecIdentity: _member(_master()),
      },
      'own stream absent': {_tenant: _master()},
    };
    for (final c in notMembers.entries) {
      test(
        'not a member the ledger counts (${c.key}): plain withdrawal',
        () async {
          final net = _Net(c.value)..balance = '10000';
          await expectLater(
            _withdraw(_client(net)),
            throwsA(
              _refusal(
                VarnirErrorCode.insufficientBalance,
                'amount 10000 exceeds',
              ),
            ),
            reason: 'the advisory check got the bare amount',
          );
          net.balance = null;
          final result = await _withdraw(_client(net));
          expect(net.nodePosts, isEmpty);
          final tx = net.gatewayPosts.single;
          expect((tx[r'$i']['owner'] as Map).containsKey('tenant'), isFalse);
          expect(tx.containsKey(r'$o'), isFalse, reason: 'names no shard');
          expect(result.tenant, isNull);
        },
      );
    }

    test(
      'switch off: plain once and remembered; then switch on: memory cleared, rebuilt with the shard in the same call',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)});
        final client = _client(net);
        net.reply = (_, tx) => tx.containsKey(r'$o') ? _reject(_off) : null;
        final first = await _withdraw(client);
        expect(net.nodePosts, hasLength(1), reason: 'the shard named first');
        expect(net.gatewayPosts, hasLength(1), reason: 'then the plain one');
        expect(net.gatewayPosts.single.containsKey(r'$o'), isFalse);
        expect(first.tenant, isNull, reason: 'no tenancy fee was charged');
        expect(first.settled, isTrue);

        // Remembered: plain, and only this identity's own stream is read.
        net.nodePosts.clear();
        net.gatewayPosts.clear();
        net.reads.clear();
        await _withdraw(client);
        expect(net.nodePosts, isEmpty);
        expect(net.gatewayPosts, hasLength(1));
        expect(net.reads, isNotEmpty);
        expect(net.reads.every((id) => id == vecIdentity), isTrue);

        // A cap does not skip the memory on a withdrawal.
        net.gatewayPosts.clear();
        await _withdraw(client, cap: '300');
        expect(net.nodePosts, isEmpty);
        expect(net.gatewayPosts.single.containsKey(r'$o'), isFalse);

        // The switch turned on.
        net.gatewayPosts.clear();
        net.reply = (_, tx) =>
            tx.containsKey(r'$o') ? null : _reject(_nameShard);
        final third = await _withdraw(client);
        expect(
          net.gatewayPosts,
          hasLength(1),
          reason: 'the plain one, refused',
        );
        expect(net.nodePosts, hasLength(1), reason: 'then the shard named');
        expect(net.nodePosts.single.tx[r'$o'], isNotNull);
        expect(third.tenant, isNotNull);

        // The memory is cleared: the next withdrawal names the shard at once.
        await _withdraw(client);
        expect(net.nodePosts, hasLength(2));
        expect(net.gatewayPosts, hasLength(1));
      },
    );

    test(
      'switch on refusing both: the first refusal (needs tag-free fees) is thrown',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)});
        net.reply = (_, tx) =>
            _reject(tx.containsKey(r'$o') ? _off : _nameShard);
        await expectLater(
          _withdraw(_client(net)),
          throwsA(
            _refusal(VarnirErrorCode.contractRejected, 'needs tag-free fees'),
          ),
        );
        expect(net.posts, 2);
      },
    );

    test('any other refusal: one write, no retry', () async {
      final m = _master();
      final net = _Net({_tenant: m, vecIdentity: _member(m)});
      net.reply = (_, _) => _reject('Part-Balance to low : 1 < 2');
      await expectLater(_withdraw(_client(net)), throwsA(isA<VarnirError>()));
      expect(net.posts, 1);
    });

    test(
      'a transport failure then a switch-off refusal: never the plain withdrawal',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)});
        net.reply = (n, _) =>
            n == 1 ? http.ClientException('connection reset') : _reject(_off);
        await expectLater(
          _withdraw(_client(net)),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.afterTransportFailure,
              'afterTransportFailure',
              isTrue,
            ),
          ),
        );
        expect(
          net.gatewayPosts,
          isEmpty,
          reason: 'the first may have committed',
        );
        expect(net.nodePosts.every((p) => p.tx.containsKey(r'$o')), isTrue);
      },
    );

    test(
      'stale memory and the member left meanwhile: "name its shard" thrown, one write only',
      () async {
        final m = _master();
        final own = _member(m);
        final net = _Net({_tenant: m, vecIdentity: own});
        final client = _client(net);
        net.reply = (_, tx) => tx.containsKey(r'$o') ? _reject(_off) : null;
        await _withdraw(client);
        net.nodePosts.clear();
        net.gatewayPosts.clear();
        net.reply = (_, _) {
          (own['tm'] as Map).remove('m'); // the member left meanwhile
          return _reject(_nameShard);
        };
        await expectLater(
          _withdraw(client),
          throwsA(_refusal(VarnirErrorCode.contractRejected, 'name its shard')),
        );
        expect(net.gatewayPosts, hasLength(1));
        expect(net.nodePosts, isEmpty);
      },
    );

    test(
      'an unreadable tenancy is TENANT_READ_FAILED naming the withdrawal',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)})
          ..readDown = (ids) => ids.first == _tenant;
        await expectLater(
          _withdraw(_client(net)),
          throwsA(
            _refusal(
              VarnirErrorCode.tenantReadFailed,
              'whether this withdrawal carries its tenancy fee is unknown',
            ),
          ),
        );
        expect(net.posts, 0);
      },
    );
  });

  group('quoteTenantFee', () {
    test(
      'both ops for a member, a sub-tenancy and null for a hub sender',
      () async {
        final m = _master();
        final streams = <String, Map<String, dynamic>>{
          _tenant: m,
          vecIdentity: _member(m),
        };
        final net = _Net(streams);
        final client = _client(net);
        final q = (await client.quoteTenantFee(amountRaw: '10000'))!;
        expect(q.tenantId, _tenant);
        expect(q.shardId, _shard(_tenant, vecIdentity, 4));
        expect(q.transfer.toJson(), {'fee': '105'});
        expect(q.withdrawal.toJson(), {'fee': '207'});

        final sub = _subMaster(
          rates: {
            'transfer': {'bps': 30, 'flat': '1'},
          },
        );
        streams[_sub] = sub;
        streams[vecIdentity] = _member(sub);
        final s = (await client.quoteTenantFee(amountRaw: '10000'))!;
        expect(s.tenantId, _sub);
        expect(s.shardId, _shard(_sub, vecIdentity, 2));
        expect(s.transfer.toJson(), {
          'base': '105',
          'overlay': '31',
          'fee': '136',
        });
        expect(s.withdrawal.toJson(), {
          'base': '207',
          'overlay': '0',
          'fee': '207',
        });

        streams[vecIdentity] = {'_id': vecIdentity, '_rev': '1-0'};
        expect(await client.quoteTenantFee(amountRaw: '10000'), isNull);
        expect(net.posts, 0, reason: 'nothing signed or sent');
      },
    );

    test('a malformed amount is refused before any read', () async {
      final net = _Net({});
      await expectLater(
        _client(net).quoteTenantFee(amountRaw: '1.5'),
        throwsA(
          _refusal(
            VarnirErrorCode.validation,
            'amountRaw must be a whole-number string in the smallest unit of the asset sent.',
          ),
        ),
      );
      expect(net.reads, isEmpty);
    });

    test('ignores the switch-off memory', () async {
      final m = _master();
      final net = _Net({_tenant: m, vecIdentity: _member(m)});
      final client = _client(net);
      net.reply = (_, tx) => tx.containsKey(r'$o') ? _reject(_off) : null;
      await _withdraw(client); // remembered now
      final q = await client.quoteTenantFee(amountRaw: '10000');
      expect(q!.withdrawal.toJson(), {'fee': '207'});
    });

    test(
      'an unreadable tenancy is TENANT_READ_FAILED naming the send',
      () async {
        final m = _master();
        final net = _Net({_tenant: m, vecIdentity: _member(m)})
          ..readDown = (ids) => ids.first == _tenant;
        await expectLater(
          _client(net).quoteTenantFee(amountRaw: '10000'),
          throwsA(
            _refusal(
              VarnirErrorCode.tenantReadFailed,
              'whether this send carries its tenancy fee is unknown',
            ),
          ),
        );
      },
    );
  });
}
