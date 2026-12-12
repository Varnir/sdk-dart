// payInvoice end to end against the faithful fake ledger (invoice_world.dart):
// agreed-node reads, refusals before signing, the signed bytes, lost replies.
import 'package:test/test.dart';
import 'package:varnir/src/client.dart' show invoiceNowMs;
import 'package:varnir/varnir.dart';

import 'invoice_world.dart';
import 'support.dart';

late InvoiceWorld env;
late void Function() restore;

const _amount = '2500000';
String get _key => invoiceIndexKey('niles', usdt, _amount);

Future<VarnirError> _err(Future<Object?> f) async {
  try {
    await f;
  } on VarnirError catch (e) {
    return e;
  }
  fail('expected a VarnirError, but the call returned');
}

/// An open hub invoice of another creator, on wallet [w1], and a payer balance.
void _stage({String balance = '9000000', Map<String, dynamic>? invoice}) {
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
    'tenantId': null,
    ...?invoice,
  };
  env.streams[vecIdentity] = {
    'layer2': {
      'niles': {
        usdt: {'balance': balance},
      },
    },
  };
}

void main() {
  setUp(() {
    env = InvoiceWorld();
    restore = fastInvoiceTiming();
  });
  tearDown(() => restore());

  test(
    'signs the payinvoice in the reference key order and returns the umid',
    () async {
      _stage();
      final paid = await env.clientFor().payInvoice(
        invInvoice,
        fixedExpireAt: 1800000000000,
      );
      final s = env.sent.single;
      expect(s.signatureOk, isTrue);
      expect(s.tx.keys.toList(), [
        r'$namespace',
        r'$contract',
        r'$entry',
        r'$i',
        r'$o',
        r'$expire',
      ]);
      expect(s.tx[r'$entry'], 'payinvoice');
      expect(s.tx[r'$contract'], '$vecTransferContract@1');
      expect(s.tx[r'$i'], {
        'owner': {
          r'$stream': vecIdentity,
          'network': 'niles',
          'token': usdt,
          'amount': _amount,
          'invoiceId': invInvoice,
          'ref': invInvoice,
        },
      });
      expect(s.tx[r'$o'], {
        'invoice': {r'$stream': invInvoice},
        'wallet': {r'$stream': w1},
        'to': {r'$stream': otherIdentity},
      });
      expect(s.tx[r'$expire'], 1800000000000);
      expect(paid.invoiceId, invInvoice);
      expect(paid.umid, env.umids.single);
      expect(paid.held, isFalse);
    },
  );

  for (final (label, code, setup)
      in <(String, VarnirErrorCode, void Function())>[
        (
          'not an invoice',
          VarnirErrorCode.notFound,
          () => _stage(invoice: {'kind': 'x'}),
        ),
        (
          'own invoice',
          VarnirErrorCode.validation,
          () => _stage(invoice: {'creator': vecIdentity}),
        ),
        (
          'paid',
          VarnirErrorCode.alreadySettled,
          () => _stage(invoice: {'state': 'paid'}),
        ),
        (
          'balance short',
          VarnirErrorCode.insufficientBalance,
          () => _stage(balance: '2499999'),
        ),
        (
          'wallet index missing',
          VarnirErrorCode.alreadySettled,
          () {
            _stage();
            env.streams[w1] = InvoiceWorld.walletDoc(w1);
          },
        ),
        (
          'reserved by a hold',
          VarnirErrorCode.validation,
          () {
            _stage();
            ((env.streams[w1]!['openInvoices'] as Map)[_key]
                as Map)['reserved'] = {
              'id': 'h',
            };
          },
        ),
        ('absent', VarnirErrorCode.notFound, () {}),
      ]) {
    test('refuses before signing: $label', () async {
      setup();
      final e = await _err(env.clientFor().payInvoice(invInvoice));
      expect(e.code, code);
      expect(env.sent, isEmpty);
    });
  }

  test('an expired invoice is already settled', () async {
    _stage();
    invoiceNowMs = () => 4102444800001;
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.alreadySettled);
    expect(env.sent, isEmpty);
  });

  test('a failed read is retryable, never not-found', () async {
    _stage();
    env.unreadable.add(invInvoice);
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.nodeUnreachable);
    expect(env.sent, isEmpty);
  });

  test('wants a 64 hex id', () async {
    final e = await _err(env.clientFor().payInvoice('INV123'));
    expect(e.code, VarnirErrorCode.validation);
  });

  test(
    'a lost reply that paid is already settled, otherwise unknown',
    () async {
      _stage();
      env.script.addAll([Act.dead, Act.refuse('Transaction Exists')]);
      var e = await _err(
        env
            .clientFor(gateways: ['https://gw1.test', 'https://gw2.test'])
            .payInvoice(invInvoice),
      );
      expect(e.code, VarnirErrorCode.outcomeUnknown);

      _stage();
      env.script.addAll([Act.lose, Act.refuse('Transaction Exists')]);
      e = await _err(
        env
            .clientFor(gateways: ['https://gw1.test', 'https://gw2.test'])
            .payInvoice(invInvoice),
      );
      expect(e.code, VarnirErrorCode.alreadySettled);
    },
  );

  test('a ledger acceptance with no umid is outcome unknown', () async {
    _stage();
    env.script.add(Act.noUmid);
    final e = await _err(env.clientFor().payInvoice(invInvoice));
    expect(e.code, VarnirErrorCode.outcomeUnknown);
  });
}
