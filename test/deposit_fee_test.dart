// Cross-language conformance for the tenant deposit fee.
//
// test/vectors/deposit-fee.json is generated FROM @varnir/chain-client by
// generate-deposit-fee.ts and copied in by
// copy-vectors.sh.

import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

Map<String, dynamic>? _obj(Object? v) =>
    v == null ? null : (v as Map).cast<String, dynamic>();

void main() {
  final v = loadVectors('deposit-fee.json');
  final quotes = (v['quotes'] as List).cast<Map<String, dynamic>>();
  final charged = (v['charged'] as List).cast<Map<String, dynamic>>();
  final parses = (v['parses'] as List).cast<Map<String, dynamic>>();

  test('every vector case is driven', () {
    expect(quotes, hasLength(33));
    expect(charged, hasLength(43));
    expect(parses, hasLength(32));
  });

  group('quoteDepositFee vectors', () {
    for (final c in quotes) {
      test(c['name'], () {
        String run() => quoteDepositFee(
          c['rule'],
          c['assetKey'] as String,
          c['amount'] as String,
          c['first'] as bool,
        );
        if (c['expected'] is String) {
          expect(run(), c['expected']);
        } else {
          expect(run, throwsA(anything));
        }
      });
    }
  });

  group('depositFeeCharged vectors', () {
    for (final c in charged) {
      test(c['name'], () {
        expect(
          depositFeeCharged(
            c['wallet'],
            c['current'],
            c['ceiling'],
            c['assetKey'] as String,
            c['amount'] as String,
          ),
          c['expected'],
        );
      });
    }
  });

  group('parseDepositFeeRule vectors', () {
    for (final c in parses) {
      test(c['name'], () {
        expect(parseDepositFeeRule(_obj(c['state'])), equals(c['expected']));
      });
    }
  });
}
