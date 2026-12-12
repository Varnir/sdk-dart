// Cross-language conformance for node failover: Transport.submit must reach
// the same outcome as the TypeScript reference (sendToAnyNode) for a
// scripted sequence of node answers.
//
// test/vectors/failover.json is generated FROM @varnir/chain-client by
// generate-failover.ts. A "transport"
// answer is a genuine transport failure, "unreadable" is non-JSON text, and
// "body" is the given JSON at the given status (default 200). A non-2xx
// status with a parseable rejection body is still an ANSWER: offering its
// identical bytes to the next node is the replay hazard this guards.
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

void main() {
  final cases = (loadVectors('failover.json')['cases'] as List)
      .cast<Map<String, dynamic>>();
  if (cases.isEmpty) throw StateError('no failover cases loaded');

  for (final c in cases) {
    test(c['name'], () async {
      final answers = (c['answers'] as List).cast<Map<String, dynamic>>();
      final expected = c['expected'] as Map<String, dynamic>;
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        // Each node is its own host: node0.test, node1.test, ...
        final index = int.parse(
          RegExp(r'^node(\d+)\.test$').firstMatch(request.url.host)!.group(1)!,
        );
        final a = answers[index];
        switch (a['kind']) {
          case 'transport':
            throw http.ClientException(
              'connection closed (simulated)',
              request.url,
            );
          case 'unreadable':
            return http.Response('<html>502</html>', 502);
          default:
            return http.Response.bytes(
              utf8.encode(jsonEncode(a['body'])),
              (a['status'] as int?) ?? 200,
            );
        }
      });
      final transport = Transport([
        for (var i = 0; i < answers.length; i++) 'http://node$i.test',
      ], httpClient: client);

      Object? error;
      SubmitResult? result;
      try {
        result = await transport.submit(al.Transaction(tx: {'x': 1}));
      } catch (e) {
        error = e;
      }

      // Exactly as many node requests as the reference: a rejection stops
      // the loop, so its bytes are never replayed to another node.
      expect(calls, expected['calls']);
      switch (expected['outcome']) {
        case 'committed':
          expect(error, isNull);
          expect(result!.umid, expected['umid']);
        case 'rejection':
          expect(error, isA<VarnirError>());
          final e = error as VarnirError;
          expect(e.code.wire, expected['code']);
          expect(
            e.afterTransportFailure,
            expected['afterTransportFailure'] ?? false,
          );
          expect(e.priorUmid, expected['priorUmid']);
        default:
          expect(error, isA<VarnirError>());
          expect((error as VarnirError).code.wire, expected['code']);
      }
    });
  }
}
