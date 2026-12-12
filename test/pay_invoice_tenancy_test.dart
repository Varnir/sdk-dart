// payInvoice of a TENANCY invoice, and as a tenancy MEMBER, end to end against
// the faithful fake ledger (invoice_world.dart): which shard the payment
// names, which tag it carries, and every refusal before anything is signed
// (decisions 2026-11-29: Q1 members always pay tagged, Q2 automatic only for
// the invoice's own tenancy, Q4 no approval step, Q5 live signing refused).
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:test/test.dart';
import 'package:varnir/src/client.dart' show invoiceNowMs;
import 'package:varnir/varnir.dart';

import 'invoice_world.dart';
import 'support.dart';

late InvoiceWorld env;
late void Function() restore;

const _amount = '2500000';
const day = 86400000;
final _tid = '7e' * 32; // the invoice's tenancy
final _ptid = '8f' * 32; // the payer's own, other tenancy
String get _key => invoiceIndexKey('niles', usdt, _amount);
int _now() => DateTime.now().millisecondsSinceEpoch;
final _keyHash = sha256.convert(utf8.encode(vecOwnWireKey)).toString();

Future<VarnirError> _err(Future<Object?> f) async {
  try {
    await f;
  } on VarnirError catch (e) {
    return e;
  }
  fail('expected a VarnirError, but the call returned');
}

Map<String, dynamic> _fc() => {
  'version': 3,
  'shards': 4,
  'rates': {
    'transfer': {'bps': 10, 'flat': '1000'},
  },
};

Map<String, dynamic> _master(String id, [Map<String, dynamic> o = const {}]) =>
    {
      'kind': 'varnir.tenant',
      'tenantId': id,
      'feeConfig': _fc(),
      'signing': {'mode': 'membership'},
      'suspended': false,
      ...o,
    };

String _creatorShard() =>
    shardStreamId(_tid, shardIndexFor(otherIdentity, _fc()));

/// A tenancy invoice (tenant [_tid]) of another creator, its creator's shard,
/// the wallet index, the payer's balance and the payer's own key.
void _stage({
  String balance = '9000000',
  Map<String, dynamic>? invoice,
  Map<String, dynamic>? copy,
  Map<String, dynamic>? payer,
  Map<String, dynamic>? policy,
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
    ...?invoice,
  };
  env.streams[_tid] = _master(_tid);
  final shardId = _creatorShard();
  env.streams[shardId] = {
    'kind': 'varnir.tenant.shard',
    'tenantId': _tid,
    'index': shardIndexFor(otherIdentity, _fc()),
    'copy': {
      'epoch': 1,
      'validUntil': 4102444800000,
      'tenantId': _tid,
      'seq': 1,
      'feeConfig': _fc(),
      'suspended': false,
      'creditPrices': {'invoice.service': 5},
      ...?copy,
    },
  };
  env.streams[vecIdentity] = {
    'layer2': {
      'niles': {
        usdt: {'balance': balance},
      },
    },
    if (policy != null)
      'restrictions': {
        _keyHash: {'policy': policy},
      },
    ...?payer,
  };
  env.streams['$vecIdentity:stream'] = {
    'authorities': [
      {'public': vecOwnWireKey, 'stake': 100, 'type': 'secp256k1'},
    ],
  };
}

/// Makes the payer a member of [master] (default: the invoice's tenancy).
void _member([
  Map<String, dynamic>? master,
  Map<String, dynamic> tm = const {},
]) {
  final m = master ?? _master(_tid);
  final id = m['tenantId'] as String;
  env.streams[id] = m;
  (env.streams[vecIdentity]!)['tm'] = {
    'h': tenantMemberHash(m, vecIdentity),
    'issued': 10,
    'expires': _now() + 10 * day,
    'm': id,
    ...tm,
  };
}

void main() {
  setUp(() {
    env = InvoiceWorld();
    restore = fastInvoiceTiming();
  });
  tearDown(() => restore());

  test(
    'a non-member pays a tenancy invoice naming the creator shard',
    () async {
      _stage();
      final paid = await env.clientFor().payInvoice(
        invInvoice,
        fixedExpireAt: 1800000000000,
      );
      final tx = env.sent.single.tx;
      expect((tx[r'$o'] as Map).keys.toList(), [
        'invoice',
        'wallet',
        'to',
        'invoiceTenant',
      ]);
      expect((tx[r'$o'] as Map)['invoiceTenant'], {
        r'$stream': _creatorShard(),
      });
      expect(
        ((tx[r'$i'] as Map)['owner'] as Map).containsKey('tenant'),
        isFalse,
      );
      expect(paid.serviceFee, '250000');
      expect(paid.payerFee, '0');
      expect(paid.shardIds, {'invoice': _creatorShard()});
      expect(
        env.sent.single.gateway,
        'node1.test',
        reason: 'enters at the tenancy node',
      );
    },
  );

  test(
    'a member of the invoice\'s own tenancy pays tagged, automatically',
    () async {
      _stage();
      _member();
      final paid = await env.clientFor().payInvoice(
        invInvoice,
        fixedExpireAt: _now() + 180000,
      );
      final tx = env.sent.single.tx;
      final owner = (tx[r'$i'] as Map)['owner'] as Map;
      expect(tx[r'$entry'], 'payinvoice');
      expect(owner['tenant']['id'], _tid);
      expect(owner['invoiceId'], invInvoice);
      expect(owner['ref'], invInvoice);
      expect((tx[r'$o'] as Map)['tenant'][r'$stream'], paid.shardIds['payer']);
      expect((tx[r'$o'] as Map)['invoiceTenant'], {
        r'$stream': _creatorShard(),
      });
      expect(paid.payerFee, owner['tenant']['maxFee']);
      expect(paid.payerFee, isNot('0'));
    },
  );

  test('a member of another tenancy must name it', () async {
    _stage();
    _member(_master(_ptid));
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.validation);
    expect(e.message, contains('pass tenant'));
    expect(e.message, contains('Nothing was signed'));
    expect(env.sent, isEmpty);

    final paid = await env.clientFor().payInvoice(invInvoice, tenantId: _ptid);
    final owner = (env.sent.single.tx[r'$i'] as Map)['owner'] as Map;
    expect(owner['tenant']['id'], _ptid);
    expect(paid.shardIds.keys, containsAll(['invoice', 'payer']));
  });

  test('a member paying a hub invoice is tagged too (Q1)', () async {
    _stage(invoice: {'tenantId': null, 'fees': null});
    _member(_master(_ptid));
    var e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.validation);
    expect(env.sent, isEmpty);
    final paid = await env.clientFor().payInvoice(invInvoice, tenantId: _ptid);
    final tx = env.sent.single.tx;
    expect((tx[r'$o'] as Map).containsKey('invoiceTenant'), isFalse);
    expect(paid.serviceFee, '0');
    expect(paid.payerFee, isNot('0'));
  });

  test('a payer whose tenancy revoked its record pays untagged', () async {
    _stage();
    _member(_master(_tid, {'revokedBefore': 50}));
    await env.clientFor().payInvoice(invInvoice);
    final owner = (env.sent.single.tx[r'$i'] as Map)['owner'] as Map;
    expect(owner.containsKey('tenant'), isFalse);
  });

  test(
    'refuses before signing: the balance must cover the amount and fee',
    () async {
      _stage(balance: '2500000');
      _member();
      final e = await _err(env.clientFor().payInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.insufficientBalance);
      expect(e.message, contains('tenancy fee'));
      expect(env.sent, isEmpty);
    },
  );

  test('refuses before signing: a live-signing tenancy', () async {
    _stage();
    _member(
      _master(_tid, {
        'signing': {'mode': 'live'},
      }),
    );
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.tenantNeedsGateway);
    expect(env.sent, isEmpty);
  });

  test('refuses before signing: a suspended tenancy', () async {
    _stage();
    _member(_master(_ptid, {'suspended': true}));
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.contractRejected);
    expect(e.message, contains('Nothing was signed'));
    expect(env.sent, isEmpty);
  });

  for (final (label, copy) in <(String, Map<String, dynamic>)>[
    ('no credit price', {'creditPrices': <String, dynamic>{}}),
    ('a lapsed copy', {'validUntil': 1}),
    ('another epoch', {'epoch': 2}),
  ]) {
    test(
      'refuses before signing, retryable: an unpriceable tenancy ($label)',
      () async {
        _stage(copy: copy);
        final e = await _err(env.clientFor().payInvoice(invInvoice));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(e.message, contains('Nothing was signed'));
        expect(env.sent, isEmpty);
      },
    );
  }

  test(
    'refuses before signing, retryable: the creator shard is unreadable',
    () async {
      _stage();
      env.unreadable.add(_creatorShard());
      final e = await _err(env.clientFor().payInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(env.sent, isEmpty);
    },
  );

  test(
    'refuses before signing: a key over its co-sign limit on a tenancy invoice',
    () async {
      _stage(policy: {'coSignOver': '0'});
      final e = await _err(env.clientFor().payInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.validation);
      expect(e.message, contains('approval'));
      expect(env.sent, isEmpty);
    },
  );

  test('refuses before signing: a governed key paying tagged', () async {
    _stage(policy: {'coSignOver': '-1'});
    _member();
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.validation);
    expect(e.message, contains('spending policy'));
    expect(env.sent, isEmpty);
  });

  test(
    'refuses before signing, retryable: the key is not among the identity\'s',
    () async {
      _stage();
      env.streams['$vecIdentity:stream'] = {'authorities': <Object?>[]};
      final e = await _err(env.clientFor().payInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(env.sent, isEmpty);
    },
  );

  test('asMember refuse: a member signs nothing', () async {
    _stage();
    _member();
    final e = await _err(
      env.clientFor().payInvoice(
        invInvoice,
        asMember: PayInvoiceAsMember.refuse,
      ),
    );
    expect(e.code, VarnirErrorCode.validation);
    expect(e.message, contains('not available here yet'));
    expect(e.message, contains('Nothing was signed'));
    expect(env.sent, isEmpty);
  });

  test('asMember refuse: a non-member still pays', () async {
    _stage();
    await env.clientFor().payInvoice(
      invInvoice,
      asMember: PayInvoiceAsMember.refuse,
    );
    expect(env.sent, hasLength(1));
  });

  test('tenantId must be 64 hex', () async {
    _stage();
    final e = await _err(env.clientFor().payInvoice(invInvoice, tenantId: 'x'));
    expect(e.code, VarnirErrorCode.validation);
    expect(env.sent, isEmpty);
  });

  test('a malformed tenancy invoice is paid naming no shard', () async {
    _stage(invoice: {'fees': null});
    final paid = await env.clientFor().payInvoice(invInvoice);
    expect(
      (env.sent.single.tx[r'$o'] as Map).containsKey('invoiceTenant'),
      isFalse,
    );
    expect(paid.serviceFee, '0');
  });

  // The default clock, so a lapsed membership lease is judged at real time.
  test('invoiceNowMs is the real clock here', () {
    expect((invoiceNowMs() - _now()).abs(), lessThan(5000));
  });
}
