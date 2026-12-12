// Cross-language conformance for paying a ledger invoice from a balance:
// test/vectors/pay-invoice.json (hub) and pay-invoice-tenancy.json (tenancy
// invoices and member payers) are generated FROM @varnir/chain-client by
// generate-pay-invoice.ts and copied in by
// copy-vectors.sh (see README-pay-invoice.md beside it). The key order of the
// builder IS the signed bytes.
import 'package:activeledger/activeledger.dart' as al;
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

List<Map<String, dynamic>> _cases(Map<String, dynamic> v, String key) =>
    (v[key] as List).cast<Map<String, dynamic>>();

void main() {
  final v = loadVectors('pay-invoice.json');

  test('every case is driven (exact counts)', () {
    expect(
      [
        for (final k in ['builds', 'checks']) _cases(v, k).length,
      ],
      [3, 41],
    );
  });

  test('the builder: the signed bytes equal the vector json', () {
    for (final c in _cases(v, 'builds')) {
      final i = c['input'] as Map<String, dynamic>;
      final tx = invoicePayTx(
        contract: i['contract'] as String,
        payer: i['payer'] as String,
        invoice: i['invoice'] as String,
        wallet: i['wallet'] as String,
        creator: i['creator'] as String,
        network: i['network'] as String,
        token: i['token'] as String,
        amount: i['amount'] as String,
        namespace: i['namespace'] as String,
        expire: c['expireAt'] as int,
      );
      expect(
        al.Transaction(tx: tx).signedString,
        c['json'],
        reason: '${c['name']}',
      );
    }
  });

  test('the refusals before anything is signed', () {
    var refused = 0;
    for (final c in _cases(v, 'checks')) {
      final name = '${c['name']}';
      final expected = c['expected'] as Map<String, dynamic>?;
      final expectedFields = c['expectedFields'] as Map<String, dynamic>?;
      final invoiceId = c['invoiceId'] as String;
      final doc = payInvoiceDocProblem(
        invoiceId,
        c['payer'] as String,
        (c['invoice'] as Map).cast<String, dynamic>(),
        c['now'] as int,
      );
      Map<String, dynamic>? got;
      if (doc.refusal != null) {
        got = {'code': doc.refusal!.code.wire, 'message': doc.refusal!.message};
        expect(expectedFields, isNull, reason: name);
      } else {
        final f = doc.fields!;
        expect(
          {
            'wallet': f.wallet,
            'creator': f.creator,
            'network': f.network,
            'token': f.token,
            'amount': f.amount,
          },
          expectedFields,
          reason: name,
        );
        final funds = payInvoiceFundsProblem(
          invoiceId,
          f,
          (c['wallet'] as Map?)?.cast<String, dynamic>(),
          (c['payerDoc'] as Map?)?.cast<String, dynamic>(),
        );
        if (funds != null) {
          got = {'code': funds.code.wire, 'message': funds.message};
        }
      }
      expect(got, expected, reason: name);
      if (expected != null) refused++;
    }
    expect(refused, greaterThan(0));
  });

  group('pay-invoice-tenancy.json', _tenancyVectors);
}

Map<String, dynamic> _m(Object? v) => (v as Map).cast<String, dynamic>();

void _tenancyVectors() {
  final v = loadVectors('pay-invoice-tenancy.json');

  test('every case is driven (exact counts)', () {
    expect(
      [
        for (final k in [
          'builds',
          'docChecks',
          'funds',
          'payerTenancy',
          'memberHere',
          'approvals',
          'creatorShard',
          'unpriceable',
        ])
          _cases(v, k).length,
      ],
      [5, 9, 4, 20, 5, 18, 8, 12],
    );
  });

  test('builds: untagged and member payers sign the vector bytes', () {
    var members = 0;
    for (final c in _cases(v, 'builds')) {
      final i = _m(c['input']);
      final name = '${c['name']}';
      if (i['tenantId'] == null) {
        final tx = invoicePayTx(
          contract: i['contract'] as String,
          payer: i['payer'] as String,
          invoice: i['invoice'] as String,
          wallet: i['wallet'] as String,
          creator: i['creator'] as String,
          network: i['network'] as String,
          token: i['token'] as String,
          amount: i['amount'] as String,
          namespace: i['namespace'] as String,
          expire: c['expireAt'] as int,
          invoiceTenant: i['invoiceTenant'] as String?,
        );
        expect(al.Transaction(tx: tx).signedString, c['json'], reason: name);
        expect(tx, c['expected'], reason: name);
      } else {
        members++;
        final built = memberPayInvoiceTx(
          contract: i['contract'] as String,
          payer: i['payer'] as String,
          invoice: i['invoice'] as String,
          wallet: i['wallet'] as String,
          creator: i['creator'] as String,
          network: i['network'] as String,
          token: i['token'] as String,
          amount: i['amount'] as String,
          namespace: i['namespace'] as String,
          expire: c['expireAt'] as int,
          tenantId: i['tenantId'] as String,
          master: _m(i['master']),
          parent: i['parent'] == null ? null : _m(i['parent']),
          payerState: _m(i['payerState']),
          now: c['now'] as int,
          invoiceTenant: i['invoiceTenant'] as String?,
        );
        expect(
          al.Transaction(tx: built.tx).signedString,
          c['json'],
          reason: name,
        );
        expect(built.tx, c['expected'], reason: name);
        expect(built.quote.fee, c['payerFee'], reason: name);
        expect(built.shardId, c['payerShard'], reason: name);
        expect(built.entryLabel, c['entryLabel'], reason: name);
      }
    }
    expect(members, 4);
  });

  test('docChecks: payInvoiceDocProblem(tenancy: true)', () {
    for (final c in _cases(v, 'docChecks')) {
      final name = '${c['name']}';
      final doc = payInvoiceDocProblem(
        c['invoiceId'] as String,
        c['payer'] as String,
        _m(c['invoice']),
        c['now'] as int,
        tenancy: true,
      );
      final expected = c['expected'] as Map<String, dynamic>?;
      if (doc.refusal != null) {
        expect(c['expectedFields'], isNull, reason: name);
        expect(
          {'code': doc.refusal!.code.wire, 'message': doc.refusal!.message},
          expected,
          reason: name,
        );
      } else {
        expect(expected, isNull, reason: name);
        final f = doc.fields!;
        expect(
          {
            'wallet': f.wallet,
            'creator': f.creator,
            'network': f.network,
            'token': f.token,
            'amount': f.amount,
            'kind': f.kind.wire,
            'tenantId': f.tenantId,
            'fees': f.fees,
          },
          c['expectedFields'],
          reason: name,
        );
      }
    }
  });

  test('the hub-only form still refuses a tenancy invoice', () {
    final c = _cases(v, 'docChecks').firstWhere((c) => c['name'] == 'tenancy');
    final doc = payInvoiceDocProblem(
      c['invoiceId'] as String,
      c['payer'] as String,
      _m(c['invoice']),
      c['now'] as int,
    );
    expect(doc.refusal!.code, VarnirErrorCode.validation);
  });

  test('funds: the balance covers the amount plus the payer fee', () {
    for (final c in _cases(v, 'funds')) {
      final f = _m(c['fields']);
      final got = payInvoiceFundsProblem(
        c['invoiceId'] as String,
        PayInvoiceFields(
          wallet: '',
          creator: '',
          network: f['network'] as String,
          token: f['token'] as String,
          amount: f['amount'] as String,
          key: f['key'],
        ),
        c['wallet'] == null ? null : _m(c['wallet']),
        c['payerDoc'] == null ? null : _m(c['payerDoc']),
        payerFee: c['payerFee'] as String,
      );
      expect(
        got == null ? null : {'code': got.code.wire, 'message': got.message},
        c['expected'],
        reason: '${c['name']}',
      );
    }
  });

  test('payerTenancy: who pays, and whose tag', () {
    for (final c in _cases(v, 'payerTenancy')) {
      final got = payInvoicePayerTenancy(
        _m(c['invoice']),
        c['payer'] as String,
        c['payerDoc'] == null ? null : _m(c['payerDoc']),
        c['at'] as int,
        named: c['named'] as String?,
        recordMasterGiven: c.containsKey('recordMaster'),
        recordMaster: c['recordMaster'] == null ? null : _m(c['recordMaster']),
      );
      final Map<String, dynamic> shape;
      if (got.error != null) {
        shape = {
          'error': {
            'code': got.error!.code.wire,
            'message': got.error!.message,
          },
        };
      } else if (got.lookup != null) {
        shape = {'lookup': got.lookup};
      } else {
        shape = {'tenantId': got.tenantId, 'named': got.named};
      }
      expect(shape, c['expected'], reason: '${c['name']}');
    }
  });

  test('memberHere: a caller that cannot name a tenancy', () {
    for (final c in _cases(v, 'memberHere')) {
      final got = payInvoiceMemberHereProblem(
        c['payerDoc'] == null ? null : _m(c['payerDoc']),
        c['at'] as int,
      );
      expect(
        got == null ? null : {'code': got.code.wire, 'message': got.message},
        c['expected'],
        reason: '${c['name']}',
      );
    }
  });

  test('approvals: a payment that names a tenancy is never raised', () {
    for (final c in _cases(v, 'approvals')) {
      final k = c['key'] == null ? null : _m(c['key']);
      final g = _m(c['give']);
      final got = payInvoiceApprovalProblem(
        c['payerDoc'] == null ? null : _m(c['payerDoc']),
        k == null
            ? null
            : PayInvoiceKey(
                stake: k['stake'] as int,
                hash: k['hash'] as String?,
                policy: k['policy'] == null ? null : _m(k['policy']),
              ),
        (
          network: g['network'] as String,
          token: g['token'] as String,
          amount: g['amount'] as String,
        ),
        tagged: c['tagged'] as bool,
        tenancyInvoice: c['tenancyInvoice'] as bool,
      );
      expect(
        got == null ? null : {'code': got.code.wire, 'message': got.message},
        c['expected'],
        reason: '${c['name']}',
      );
    }
  });

  test('creatorShard: the shard the contract proves', () async {
    for (final c in _cases(v, 'creatorShard')) {
      final streams = _m(c['streams']);
      Map<String, dynamic> shape;
      try {
        final shard = await invoiceCreatorShard(
          c['tenantId'] as String,
          c['creator'] as String,
          (id) async => streams[id] == null ? null : _m(streams[id]),
        );
        shape = {'id': shard.id};
      } on InvoiceShardError catch (e) {
        shape = {'error': e.message};
      }
      expect(shape, c['expected'], reason: '${c['name']}');
    }
  });

  test('unpriceable: why the tenancy cannot price a payment now', () {
    for (final c in _cases(v, 'unpriceable')) {
      expect(
        invoiceUnpriceable(
          _m(c['state']),
          c['tenantId'] as String,
          c['now'] as int,
        ),
        c['expected'],
        reason: '${c['name']}',
      );
    }
  });
}
