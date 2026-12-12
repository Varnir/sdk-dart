// Cross-language conformance for invoices on the ledger: test/vectors/
// invoices.json is generated FROM @varnir/chain-client
// (the TypeScript SDK's src/invoices.ts) by
// generate-invoices.ts and copied in by
// copy-vectors.sh. The key order of the builders IS the signed bytes: the
// `json` strings are the reference's own serialisation, and the bytes the
// SDK SIGNS must equal them exactly.
import 'package:activeledger/activeledger.dart' as al;
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

List<Map<String, dynamic>> _cases(Map<String, dynamic> v, String key) =>
    (v[key] as List).cast<Map<String, dynamic>>();

void main() {
  final v = loadVectors('invoices.json');

  test('every case is driven (exact counts)', () {
    expect(
      [
        for (final k in [
          'ids',
          'indexKeys',
          'nextFree',
          'creates',
          'cancels',
          'refusals',
        ])
          _cases(v, k).length,
      ],
      [3, 11, 16, 3, 1, 8],
    );
  });

  test('invoice ids', () {
    for (final c in _cases(v, 'ids')) {
      expect(invoiceIdOf(c['umid'] as String), c['expected'], reason: '$c');
    }
  });

  test('index keys', () {
    for (final c in _cases(v, 'indexKeys')) {
      expect(
        invoiceIndexKey(
          c['network'] as String,
          c['token'] as String?,
          c['amount'] as String,
        ),
        c['expected'],
        reason: '${c['name']}',
      );
    }
  });

  test('next free amounts, 2^128 included (BigInt, not int)', () {
    var big = 0;
    for (final c in _cases(v, 'nextFree')) {
      final got = nextFreeInvoiceAmount(
        c['wallet'],
        c['network'] as String,
        c['token'] as String?,
        c['amount'] as String,
        c['now'] as int,
      );
      expect(got, c['expected'], reason: '${c['name']}');
      if ((c['amount'] as String).length > 20) big++;
    }
    expect(big, greaterThan(0), reason: 'the 2^128 case is in the vectors');
  });

  test('the create builder: the signed bytes equal the vector json', () {
    for (final c in _cases(v, 'creates')) {
      final i = c['input'] as Map<String, dynamic>;
      final tx = invoiceCreateTx(
        contract: i['contract'] as String,
        creator: i['creator'] as String,
        wallet: i['wallet'] as String,
        network: i['network'] as String,
        token: (i['token'] as String?) ?? '#native',
        amount: i['amount'] as String,
        expires: i['expires'] as int,
        namespace: i['namespace'] as String,
        expire: c['expireAt'] as int,
      );
      // What is SIGNED, not merely a map that compares equal.
      expect(
        al.Transaction(tx: tx).signedString,
        c['json'],
        reason: '${c['name']}',
      );
      expect(
        signPayload(al.Transaction(tx: tx).signedString, vecPrivateKey),
        isNotEmpty,
      );
    }
  });

  test('the cancel builder: the signed bytes equal the vector json', () {
    for (final c in _cases(v, 'cancels')) {
      final i = c['input'] as Map<String, dynamic>;
      final tx = invoiceCancelTx(
        contract: i['contract'] as String,
        creator: i['creator'] as String,
        invoice: i['invoice'] as String,
        wallet: i['wallet'] as String,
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

  test('amount-taken refusals name their number (diagnostics only)', () {
    for (final c in _cases(v, 'refusals')) {
      expect(
        parseInvoiceAmountTaken(c['message'] as String),
        c['expected'],
        reason: '${c['message']}'.substring(
          0,
          ('${c['message']}').length.clamp(0, 40),
        ),
      );
    }
  });

  test('a token is keyed by the WHOLE string', () {
    expect(invoiceToken('0xAB\n'), '0xAB\n');
    expect(invoiceToken('0xAB'), '0xab');
    expect(invoiceToken(''), '#native');
  });
}
