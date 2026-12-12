// Bitcoin conformance. test/vectors/bitcoin.json is generated FROM
// @varnir/btc-core and the network registry (generate-bitcoin.ts). A failure
// means this port accepts or refuses an address btc-core does not.
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final v = loadVectors('bitcoin.json');

  test('addresses match btc-core', () {
    final cases = (v['addresses'] as List).cast<Map<String, dynamic>>();
    expect(cases.length, greaterThanOrEqualTo(20));
    for (final c in cases) {
      final network = c['network'] as String;
      final input = c['input'] as String;
      final label = '$network "$input"';
      if (c['ok'] == true) {
        final d = decodeBtcAddress(network, input);
        expect(d.address, c['normalised'], reason: label);
        expect(d.type, c['type'], reason: label);
        expect(_hex(d.hash), c['hash'], reason: label);
        expect(normaliseBtcAddress(network, input), c['normalised']);
        expect(isValidBtcAddress(network, input), isTrue, reason: label);
      } else {
        expect(isValidBtcAddress(network, input), isFalse, reason: label);
        expect(
          () => normaliseBtcAddress(network, input),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.validation,
            ),
          ),
          reason: label,
        );
      }
    }
  });

  test('network families match the registry', () {
    final families = (v['families'] as List).cast<Map<String, dynamic>>();
    expect(families.any((f) => f['family'] == 'bitcoin'), isTrue);
    for (final f in families) {
      expect(networkFamily(f['canonical'] as String), f['family']);
      expect(networkFamily(f['ledger'] as String), f['family']);
    }
    expect(networkFamily('btc-testnet4'), 'bitcoin');
    expect(networkFamily('nope'), isNull);
  });
}
