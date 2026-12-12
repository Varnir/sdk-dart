// test/vectors/readback.json is generated FROM @varnir/chain-client by
// generate-readback.ts. It pins how a send reads back the streams its
// committed transaction created, through lagging and failing gateways: a
// proposal behind a lagging read is still held, and a stream that never
// appears is OUTCOME_UNKNOWN carrying the committed umid - never NOT_FOUND,
// which a caller would read as "nothing happened" and resend.
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/src/client.dart' show createdStreamRetryDelays;
import 'package:varnir/varnir.dart';

import 'support.dart';

final _streamRead = RegExp(
  r'^http://gate(\d)\.invalid/console/stream/([^/?]+)$',
);

void main() {
  final file = loadVectors('readback.json');
  final cases = (file['cases'] as List).cast<Map<String, dynamic>>();
  if (cases.isEmpty) throw StateError('readback.json has no cases');

  late List<Duration> saved;
  setUp(() {
    saved = createdStreamRetryDelays;
    createdStreamRetryDelays = List.filled(5, Duration.zero);
  });
  tearDown(() => createdStreamRetryDelays = saved);

  test('the retry schedule stays within maxReadsPerStream', () {
    // One first read plus one per delay, per gateway walk.
    expect(saved.length + 1, file['maxReadsPerStream']);
  });

  for (final c in cases) {
    test(c['name'], () async {
      final created = (c['created'] as List).cast<String>();
      final queues = {
        for (final e in (c['answers'] as Map<String, dynamic>).entries)
          e.key: List<Map<String, dynamic>>.of((e.value as List).cast()),
      };
      final readGateways = <String, List<int>>{};
      var sent = 0;

      http.Response reply(String body) => http.Response.bytes(
        utf8.encode(body),
        200,
        headers: {'content-type': 'application/json'},
      );

      final client = MockClient((request) async {
        if (request.method == 'POST' &&
            utf8.decode(request.bodyBytes).contains(r'$tx')) {
          sent++;
          return reply(
            jsonEncode({
              r'$umid': c['umid'],
              r'$summary': {'commit': 1},
              r'$streams': {
                'new': [
                  for (final id in created) {'id': id},
                ],
              },
            }),
          );
        }
        final m = _streamRead.firstMatch(request.url.toString());
        if (m != null) {
          final gateway = int.parse(m.group(1)!);
          final id = m.group(2)!;
          readGateways.putIfAbsent(id, () => []).add(gateway);
          final queue = queues[id] ?? [];
          var answer = const <String, dynamic>{'kind': 'notFound'};
          if (queue.length > 1) {
            answer = queue.removeAt(0);
          } else if (queue.length == 1) {
            answer = queue.single;
          }
          switch (answer['kind']) {
            case 'transport':
              throw http.ClientException(
                'connection refused (simulated)',
                request.url,
              );
            case 'doc':
              return reply(jsonEncode(answer['body']));
            default:
              return reply('{"error":"Stream not found"}');
          }
        }
        return reply('{"tokens":{}}');
      });

      final varnir = VarnirClient(
        VarnirClientOptions(
          identity: vecIdentity,
          privateKey: vecPrivateKey,
          gateways: [
            for (var i = 0; i < (c['gateways'] as int); i++)
              'http://gate$i.invalid',
          ],
          transferContract: vecTransferContract,
          tokenRegistryStream: vecRegistryStream,
          httpClient: client,
        ),
      );

      final expected = c['expected'] as Map<String, dynamic>;
      final send = varnir.transferOnLedger(
        chain: 'niles',
        to: 'f' * 64,
        amount: '1.5',
      );
      if (expected['outcome'] == 'OUTCOME_UNKNOWN') {
        await expectLater(
          send,
          throwsA(
            isA<VarnirError>()
                .having((e) => e.code, 'code', VarnirErrorCode.outcomeUnknown)
                .having(
                  (e) => e.committedUmid,
                  'committedUmid',
                  expected['committedUmid'],
                )
                .having((e) => e.retryable, 'retryable', isFalse),
          ),
        );
      } else {
        final res = await send;
        final held = expected['outcome'] == 'held';
        expect(res.held, held);
        expect(res.settled, !held);
        expect(res.proposalId, expected['proposalId']);
      }
      for (final e in ((expected['reads'] as Map?) ?? const {}).entries) {
        expect(
          readGateways[e.key]?.length ?? 0,
          e.value,
          reason: 'reads of ${(e.key as String).substring(0, 4)}',
        );
      }
      for (final e
          in ((expected['readGateways'] as Map?) ?? const {}).entries) {
        expect(
          readGateways[e.key],
          e.value,
          reason: 'gateways read for ${(e.key as String).substring(0, 4)}',
        );
      }
      expect(sent, 1, reason: 'exactly one transaction sent');
    });
  }
}
