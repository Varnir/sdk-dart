// Cross-language conformance for the ledger-invoice follow-ups:
// test/vectors/invoices-followups.json is generated FROM @varnir/chain-client
// by generate-invoices-followups.ts and
// copied in by copy-vectors.sh (the entry umids of a "Transaction Exists",
// the tenancy invoice terms, the member-signed create bytes and the deposit
// minimum message).
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:crypto/crypto.dart' show sha256;
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

List<Map<String, dynamic>> _cases(Map<String, dynamic> v, String key) =>
    (v[key] as List).cast<Map<String, dynamic>>();

String _sha(String text) => sha256.convert(utf8.encode(text)).toString();

void main() {
  final v = loadVectors('invoices-followups.json');

  test('every case is driven (exact counts)', () {
    expect(
      {
        for (final k in [
          'entryUmids',
          'invoiceTerms',
          'tenancyCreates',
          'depositMinimums',
        ])
          k: _cases(v, k).length,
      },
      {
        'entryUmids': 2,
        'invoiceTerms': 9,
        'tenancyCreates': 2,
        'depositMinimums': 22,
      },
    );
  });

  test('entry umids: the two build rules, over this SDK\'s own bytes', () {
    for (final c in _cases(v, 'entryUmids')) {
      final entry = c['entry'] as Map<String, dynamic>;
      final expected = (c['expected'] as List).cast<String>();
      final t = al.Transaction(
        tx: (entry[r'$tx'] as Map).cast<String, Object?>(),
        sigs: (entry[r'$sigs'] as Map).cast<String, String>(),
      );
      final got = entryUmidCandidates(t);
      // Build 51103 or more: sha256 of `$tx` alone, the same bytes in every
      // language.
      expect(got[0], expected[0], reason: '${c['name']}');
      // Below it: sha256 of the whole entry AS SENT. The reference sends
      // `{"$tx":...,"$sigs":...}` (the vector's json); this SDK posts
      // upstream's envelope, `$sigs` first, and the node hashes the body it
      // parsed, so the candidate is over the Dart bytes.
      expect(_sha(c['json'] as String), expected[1], reason: '${c['name']}');
      final txJson = al.canonicalJson(entry[r'$tx']);
      final sigsJson = al.canonicalJson(entry[r'$sigs']);
      expect(t.toString(), '{"\$sigs":$sigsJson,"\$tx":$txJson}');
      expect(c['json'], '{"\$tx":$txJson,"\$sigs":$sigsJson}');
      expect(got[1], _sha(t.toString()), reason: '${c['name']}');
    }
  });

  test('tenancy invoice terms (Varnir.Invoices tenancyTerms)', () {
    for (final c in _cases(v, 'invoiceTerms')) {
      Object? got;
      try {
        got = invoiceTermsFor(
          c['master'],
          c['version'] as int,
          c['network'] as String,
          c['token'] as String?,
        );
      } on StateError catch (e) {
        got = {'error': e.message};
      }
      expect(
        got,
        c.containsKey('error') ? {'error': c['error']} : c['expected'],
        reason: '${c['name']}',
      );
    }
  });

  test('member-signed creates: the signed bytes equal the vector json', () {
    for (final c in _cases(v, 'tenancyCreates')) {
      final i = c['input'] as Map<String, dynamic>;
      final t = i['tenant'] as Map<String, dynamic>;
      final tx = invoiceCreateTx(
        contract: i['contract'] as String,
        creator: i['creator'] as String,
        wallet: i['wallet'] as String,
        network: i['network'] as String,
        token: i['token'] as String,
        amount: i['amount'] as String,
        expires: i['expires'] as int,
        namespace: i['namespace'] as String,
        expire: c['expireAt'] as int,
        tenant: (
          id: t['id'] as String,
          version: t['version'] as int,
          shardId: t['shardId'] as String,
          fees: (t['fees'] as Map).cast<String, dynamic>(),
          memberSigned: t['memberSigned'] == true,
        ),
      );
      // createInvoice appends `$r.tenant` after `$expire`.
      tx[r'$r'] = {'tenant': t['id']};
      expect(
        al.Transaction(tx: tx).signedString,
        c['json'],
        reason: '${c['name']}',
      );
    }
  });

  test('deposit minimums: the message, or none', () {
    var gated = 0;
    for (final c in _cases(v, 'depositMinimums')) {
      final ledgerCode = c['ledgerCode'] as String;
      final got = ledgerInvoiceMinimumProblem(
        ledgerCode,
        c['label'] as String,
        c['token'] as String,
        c['symbol'] as String,
        c['decimals'] as int,
        c['amountRaw'] as String,
      );
      expect(got, c['expected'], reason: '${c['name']}');
      if (got != null) gated++;
      // createInvoice names the network by the registry's label.
      expect(registryEntry(ledgerCode)?['label'], c['label']);
    }
    expect(gated, greaterThan(0));
  });
}
