// Hostile and odd node replies: a node that sends junk gives NO answer, it
// never throws out of the read or stretches the per-node deadline.
// Reference: the TypeScript SDK's src/node-read.ts.
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

const _id = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

String _doc({Object? x = 1}) => jsonEncode([
  {'_id': _id, '_rev': '1-a', 'x': x},
  {'_id': '$_id:stream', '_rev': '1-m', 'umid': 'u1'},
]);

/// Node N (host nodeN.test) answers with replies[N-1] (a raw body).
http.Client _nodes(List<String> replies) => MockClient((request) async {
  final i = int.parse(
    RegExp(r'^node(\d+)\.test$').firstMatch(request.url.host)!.group(1)!,
  );
  return http.Response(replies[i - 1], 200);
});

Future<NodeReadResult> _read(
  http.Client c,
  int n, {
  int quorum = 2,
  Duration timeout = const Duration(milliseconds: 500),
}) async {
  final out = await readStreamsFromNodes(
    c,
    [for (var i = 1; i <= n; i++) 'http://node$i.test'],
    [_id],
    quorum: quorum,
    timeout: timeout,
  );
  return out[_id]!;
}

void main() {
  group('hostile node replies', () {
    test(
      'an out-of-range number from one node is that node giving no answer',
      () async {
        // 3 honest nodes + 1 sending "x":1e400 (decodes to infinity).
        final r = await _read(
          _nodes([
            _doc(),
            _doc(),
            _doc(),
            '[{"_id":"$_id","_rev":"1-a","x":1e400}]',
          ]),
          4,
          quorum: 3,
        );
        expect(r.ok, isTrue, reason: r.reason);
      },
    );

    test('nesting beyond 512 levels is that node giving no answer', () async {
      final deep = '${'[' * 600}${']' * 600}';
      final hostile = '[{"_id":"$_id","_rev":"1-a","x":$deep}]';
      // Two nodes agree on the deep document, yet it is refused: too deep.
      final r = await _read(_nodes([hostile, hostile]), 2);
      expect(r.ok, isFalse);
      expect(r.reason, contains('unusable answer'));
    });

    test('a body that is not JSON is no answer', () async {
      final r = await _read(_nodes([_doc(), _doc(), 'not json {']), 3);
      expect(r.ok, isTrue, reason: r.reason);
    });

    test('the per-node deadline covers headers AND body together', () async {
      final slow = MockClient.streaming((request, _) async {
        if (request.url.host != 'node2.test') {
          return http.StreamedResponse(Stream.value(utf8.encode(_doc())), 200);
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final body = Stream<List<int>>.fromFuture(
          Future<List<int>>.delayed(
            const Duration(milliseconds: 150),
            () => utf8.encode(_doc()),
          ),
        );
        return http.StreamedResponse(body, 200);
      });
      final r = await _read(
        slow,
        2,
        timeout: const Duration(milliseconds: 200),
      );
      // 150 ms + 150 ms is over the 200 ms total: node 2 gives no answer, so
      // node 1 stands alone and a 2-of-2 quorum is not reached.
      expect(r.ok, isFalse);
      expect(r.reason, contains('timed out'));
    });
  });

  group('lock marker and meta', () {
    test('a locked :stream meta gives no answer', () async {
      final locked = jsonEncode([
        {'_id': _id, '_rev': '1-a', 'x': 1},
        {'_id': '$_id:stream', 'locked': true},
      ]);
      final r = await _read(_nodes([_doc(), locked, locked]), 3);
      // 1 honest vs 2 locked: the locked nodes count for nothing.
      expect(r.ok, isFalse);
      expect(r.reason, contains('locked'));
    });

    test(
      '"locked":true with an explicit "_rev": null is NOT a lock marker',
      () async {
        // The TypeScript reference matches a MISSING _rev only. With a null
        // _rev the document has no string _rev: "no _rev", not "locked".
        final odd = jsonEncode([
          {'_id': _id, 'locked': true, '_rev': null},
        ]);
        final r = await _read(_nodes([odd, odd]), 2);
        expect(r.ok, isFalse);
        expect(r.reason, contains('no _rev'));
        expect(r.reason, isNot(contains('locked')));
      },
    );

    test('a non-string _rev gives no answer', () async {
      final bad = jsonEncode([
        {'_id': _id, '_rev': 5, 'x': 1},
      ]);
      final r = await _read(_nodes([_doc(), bad, bad]), 3);
      expect(r.ok, isFalse);
      expect(r.reason, contains('no _rev'));
    });
  });

  group('agreement', () {
    test('a 2-2 split between absent and present is not a read', () async {
      final r = await _read(_nodes(['[]', '[]', _doc(), _doc()]), 4);
      expect(r.ok, isFalse);
    });

    test('2 absent beating 1 present is an agreed "not found"', () async {
      final r = await _read(_nodes(['[]', '[]', _doc()]), 3);
      expect(r.ok, isTrue, reason: r.reason);
      expect(r.doc, isNull);
    });

    test('key order alone does not split nodes', () async {
      final a = jsonEncode([
        {'_id': _id, '_rev': '1-a', 'x': 1, 'y': 2},
      ]);
      final b = jsonEncode([
        {'y': 2, 'x': 1, '_rev': '1-a', '_id': _id},
      ]);
      final r = await _read(_nodes([a, b]), 2);
      expect(r.ok, isTrue, reason: r.reason);
    });
  });

  group('tenant tag fee config', () {
    final builds = (loadVectors('tenant-tag.json')['builds'] as List)
        .cast<Map<String, dynamic>>();
    Map<String, dynamic> input(String name) =>
        jsonDecode(
              jsonEncode(builds.firstWhere((c) => c['name'] == name)['input']),
            )
            as Map<String, dynamic>;

    MembershipTransfer build(Map<String, dynamic> i) => buildMembershipTransfer(
      cryptoTransferId: i['cryptoTransferId'] as String,
      namespace: i['namespace'] as String,
      from: i['from'] as String,
      to: i['to'] as String,
      network: i['network'] as String,
      token: i['token'] as String,
      amount: i['amount'] as String,
      tenantId: i['tenantId'] as String,
      master: (i['master'] as Map).cast<String, dynamic>(),
      parent: i['parent'] == null
          ? null
          : (i['parent'] as Map).cast<String, dynamic>(),
      senderState: (i['senderState'] as Map).cast<String, dynamic>(),
      expire: i['expire'] as int,
      now: i['now'] as int,
    );

    Matcher refusal(String code) =>
        throwsA(isA<VarnirError>().having((e) => e.code.wire, 'code', code));

    test('a truthy parent feeConfig that is not an object is VALIDATION', () {
      final i = input('sub-tenant');
      (i['parent'] as Map)['feeConfig'] = 'oops';
      expect(() => build(i), refusal('VALIDATION'));
    });

    test('a falsy parent feeConfig is still NOT_FOUND', () {
      final i = input('sub-tenant');
      (i['parent'] as Map)['feeConfig'] = null;
      expect(() => build(i), refusal('NOT_FOUND'));
    });

    test(
      'a truthy rate that is not an object refuses instead of quoting 0',
      () {
        final i = input('plain');
        ((i['master'] as Map)['feeConfig'] as Map)['rates'] = {'transfer': 7};
        expect(() => build(i), refusal('VALIDATION'));
      },
    );
  });

  group('parsed-size budget (spec rule 8)', () {
    final head = '[{"_id":"$_id","_rev":"1-a","x":';
    const eightMb = 8 * 1024 * 1024;

    String fill(String unit) {
      final b = StringBuffer(head)..write('[');
      var len = 0;
      while (len < eightMb - 1000) {
        b.write('$unit,');
        len += unit.length + 1;
      }
      b.write('$unit]}]');
      return b.toString();
    }

    String keys() {
      final b = StringBuffer(head)..write('{');
      var i = 0;
      var len = 0;
      while (len < eightMb - 1000) {
        final k = '"${i.toRadixString(36)}":1,';
        b.write(k);
        len += k.length;
        i++;
      }
      b.write('"z":1}}]');
      return b.toString();
    }

    final bodies = {'1,1,1': fill('1'), '[],[],[]': fill('[]'), 'keys': keys()};

    for (final e in bodies.entries) {
      test('8 MB of ${e.key} is no answer and memory stays bounded', () async {
        expect(e.value.length, lessThan(eightMb));
        final before = ProcessInfo.currentRss;
        final r = await _read(
          _nodes([e.value, e.value, e.value, e.value]),
          4,
          timeout: const Duration(seconds: 30),
        );
        expect(r.ok, isFalse);
        expect(r.reason, contains('more than 1000000 values'));
        // 4 bodies of 8 MB sit in memory; a built tree would add hundreds
        // of MB. Peak RSS growth must stay far below that.
        expect(
          ProcessInfo.maxRss - before,
          lessThan(150 * 1024 * 1024),
          reason: 'maxRss ${ProcessInfo.maxRss} before $before',
        );
      });
    }

    test('an honest 200,000-value state is still agreed', () async {
      final doc = jsonEncode([
        {'_id': _id, '_rev': '1-a', 'x': List<int>.generate(200000, (i) => i)},
        {'_id': '$_id:stream', '_rev': '1-m', 'umid': 'u1'},
      ]);
      final r = await _read(_nodes([doc, doc, doc]), 3);
      expect(r.ok, isTrue, reason: r.reason);
    });
  });
}
