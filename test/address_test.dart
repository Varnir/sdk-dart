// send() destination validation. test/vectors/addresses.json is generated
// FROM the TypeScript reference (generate-addresses.ts). An invalid address
// must be refused with VALIDATION before any lookup, signature or request.
import 'dart:convert';

import 'package:test/test.dart';
import 'package:varnir/src/address.dart' show keccak256;
import 'package:varnir/varnir.dart';

import 'support.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final v = loadVectors('addresses.json');
  final cases = (v['cases'] as List).cast<Map<String, dynamic>>();

  test('keccak256 matches the reference', () {
    final list = (v['keccak'] as List).cast<Map<String, dynamic>>();
    expect(list.length, greaterThanOrEqualTo(5));
    for (final k in list) {
      expect(_hex(keccak256(utf8.encode(k['input'] as String))), k['hex']);
    }
  });

  test('the validator matches the reference', () {
    expect(cases.length, greaterThanOrEqualTo(30));
    for (final c in cases) {
      expect(
        isValidL1Address(c['network'] as String, c['address'] as String),
        c['ok'],
        reason: '${c['network']} "${c['address']}" (${c['why']})',
      );
    }
  });

  test('send refuses an invalid address before any request', () async {
    const sendChains = {
      'sep',
      'tbnb',
      'base-sepolia',
      'polygon-amoy',
      'niles',
      'btc-testnet4',
      'btc-signet',
      'sol',
      'soldev',
    };
    for (final c in cases) {
      final network = c['network'] as String;
      final address = c['address'] as String;
      if (c['ok'] == true || !sendChains.contains(network)) continue;
      for (final mode in Settlement.values) {
        // An identity id is a ledger target under auto/ledger; only l1
        // treats it as an address.
        if (RegExp(r'^[0-9a-f]{64}$').hasMatch(address) &&
            mode != Settlement.l1) {
          continue;
        }
        final rec = Recorder();
        await expectLater(
          vectorClient(
            rec,
          ).send(chain: network, to: address, amount: '1', settlement: mode),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.validation,
            ),
          ),
          reason: '$network "$address" $mode',
        );
        expect(rec.requests, isEmpty, reason: '$network "$address" $mode');
      }
    }
  });

  group('regressions stay refused', () {
    for (final r in (v['regressions'] as List).cast<Map<String, dynamic>>()) {
      test(r['id'] as String, () async {
        final rec = Recorder();
        await expectLater(
          vectorClient(rec).send(
            chain: r['network'] as String,
            to: r['address'] as String,
            amount: '1',
            settlement: Settlement.values.byName(r['settlement'] as String),
          ),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.validation,
            ),
          ),
        );
        expect(rec.requests, isEmpty);
      });
    }
  });
}
