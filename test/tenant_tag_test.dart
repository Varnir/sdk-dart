// Tenant-tagged transfers and quorum node reads: conformance with the
// TypeScript reference and the Dart client's own wiring.
//
// test/vectors/tenant-tag.json is generated FROM @varnir/chain-client by
// generate-tenant-tag.ts and copied in by
// ./copy-vectors.sh. Spec: the tenant-tag and node-reads port spec.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:activeledger/activeledger.dart' as al;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

const _tenant =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _recipient =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

Map<String, dynamic> _asMap(Object? v) => (v as Map).cast<String, dynamic>();

/// What a scripted node does, from the vectors' `answers[i]` shape.
http.Client _scriptedNodes(
  List<Map<String, dynamic>> answers,
  List<String> bodies, [
  List<int>? asked,
]) => MockClient((request) async {
  final index =
      int.parse(
        RegExp(r'^node(\d+)\.test$').firstMatch(request.url.host)!.group(1)!,
      ) -
      1;
  expect(request.method, 'POST');
  expect(request.url.path, '/a/stream');
  expect(request.headers['content-type'], 'application/json');
  bodies.add(utf8.decode(request.bodyBytes));
  asked?.add(index + 1);
  final a = answers[index];
  switch (a['kind']) {
    case 'transport':
      throw http.ClientException('connection refused (simulated)', request.url);
    case 'timeout':
      // Never answers; the caller's per-node timeout is what ends it.
      return Completer<http.Response>().future;
    case 'raw':
      // The reply text byte for byte: key order, 1.0, 1e0 and 1e999 survive.
      return http.Response.bytes(
        utf8.encode(a['text'] as String),
        a['status'] as int,
      );
    default:
      return http.Response.bytes(
        utf8.encode(jsonEncode(a['body'])),
        a['status'] as int,
      );
  }
});

void main() {
  final v = loadVectors('tenant-tag.json');

  group(
    'tag-free fee vectors (identityTenancy, switch-off refusals, escrow shards, fee shapes)',
    () {
      final identity = (v['identityTenancy'] as List)
          .cast<Map<String, dynamic>>();
      final refusals = (v['switchOffRefusals'] as List)
          .cast<Map<String, dynamic>>();
      final shards = (v['escrowShards'] as List).cast<Map<String, dynamic>>();
      final shapes = (v['feeShapes'] as List).cast<Map<String, dynamic>>();
      final builds = (v['builds'] as List).cast<Map<String, dynamic>>();
      test('counts', () {
        expect(identity.length, 28);
        expect(
          identity.where((c) => c['expected']['tenantId'] != null).length,
          4,
        );
        expect(refusals.length, 8);
        expect(shards.length, 7);
        expect(shapes.length, 13);
        expect(
          shapes.where((c) => c['expected']['error'] == 'VALIDATION').length,
          2,
        );
      });
      for (final c in identity) {
        test('identityTenancy ${c['name']}', () {
          final i = _asMap(c['input']);
          Map<String, dynamic>? m(Object? x) => x == null ? null : _asMap(x);
          expect(
            membershipTenancyId(m(i['senderState'])),
            c['expected']['membershipTenancyId'],
          );
          expect(
            identityTenancy(
              i['senderId'] as String,
              m(i['senderState']),
              m(i['master']),
              m(i['parent']),
            ),
            c['expected']['tenantId'],
          );
        });
      }
      test('switch-off refusals and escrow shards', () {
        for (final c in refusals) {
          expect(
            isSwitchOffTagRefusal(c['message'] as String),
            c['expected'],
            reason: c['message'] as String,
          );
        }
        for (final c in shards) {
          expect(
            proposalEscrowShard(_asMap(c['proposal'])),
            c['expected'],
            reason: c['name'] as String,
          );
        }
      });
      for (final c in shapes) {
        test('feeBoundShape ${c['name']}', () {
          final input = _asMap(
            builds.firstWhere((b) => b['name'] == c['build'])['input'],
          );
          final b = _buildFromVectorInput(input);
          final expected = _asMap(c['expected']);
          if (expected['error'] != null) {
            expect(
              () => feeBoundShape(
                b.tx,
                c['quoteFee'] as String,
                c['maxFee'] as String?,
              ),
              throwsA(
                isA<VarnirError>().having(
                  (e) => e.code.wire,
                  'code',
                  expected['error'],
                ),
              ),
            );
            return;
          }
          final tx = feeBoundShape(
            b.tx,
            c['quoteFee'] as String,
            c['maxFee'] as String?,
          );
          expect(jsonEncode(tx), jsonEncode(expected['tx']));
        });
      }
    },
  );

  group('buildMembershipTransfer vectors', () {
    final builds = (v['builds'] as List).cast<Map<String, dynamic>>();
    if (builds.length != 28) {
      throw StateError('expected exactly 28 build cases, got ${builds.length}');
    }
    for (final c in builds) {
      test(c['name'] as String, () {
        final i = _asMap(c['input']);
        final expected = _asMap(c['expected']);
        MembershipTransfer build() => buildMembershipTransfer(
          cryptoTransferId: i['cryptoTransferId'] as String,
          namespace: i['namespace'] as String,
          from: i['from'] as String,
          to: i['to'] as String,
          network: i['network'] as String,
          token: i['token'] as String,
          amount: i['amount'] as String,
          tenantId: i['tenantId'] as String,
          master: _asMap(i['master']),
          parent: i['parent'] == null ? null : _asMap(i['parent']),
          senderState: _asMap(i['senderState']),
          expire: i['expire'] as int,
          now: i['now'] as int,
          ownerExtra: i['ownerExtra'] == null ? null : _asMap(i['ownerExtra']),
          toExtra: i['toExtra'] == null ? null : _asMap(i['toExtra']),
        );
        if (expected.containsKey('error')) {
          expect(
            build,
            throwsA(
              isA<VarnirError>().having(
                (e) => e.code.wire,
                'code',
                expected['error'],
              ),
            ),
          );
          return;
        }
        final got = build();
        // Signatures cover the tx in insertion order: the key order is part
        // of the bytes, so compare the serialised text, not the maps.
        expect(jsonEncode(got.tx), jsonEncode(expected['tx']));
        expect(nodeReadCanonicalJson(got.tx), expected['canonicalTx']);
        expect(
          al.Transaction(tx: got.tx).signedString,
          jsonEncode(expected['tx']),
          reason: 'what the SDK actually signs',
        );
        expect(got.shardId, expected['shardId']);
        expect(jsonEncode(got.quote.toJson()), jsonEncode(expected['quote']));
        expect(got.entryLabel, expected['entryLabel']);
      });
    }
  });

  group('readStreamsFromNodes vectors', () {
    final reads = (v['nodeReads'] as List).cast<Map<String, dynamic>>();
    if (reads.length != 69) {
      throw StateError(
        'expected exactly 69 node-read cases, got ${reads.length}',
      );
    }
    final singles = reads.where((c) => c['quorum'] == 1).length;
    if (singles != 20) {
      throw StateError('expected exactly 20 quorum-1 cases, got $singles');
    }
    for (final c in reads) {
      test(c['name'] as String, () async {
        final answers = (c['answers'] as List).cast<Map<String, dynamic>>();
        final ids = (c['ids'] as List).cast<String>();
        final bodies = <String>[];
        final asked = <int>[];
        final out = await readStreamsFromNodes(
          _scriptedNodes(answers, bodies, asked),
          [for (var i = 1; i <= answers.length; i++) 'http://node$i.test'],
          ids,
          quorum: c['quorum'] as int,
          timeout: const Duration(milliseconds: 20),
        );
        final expected = _asMap(c['expected']);
        if (expected['requests'] != null) {
          // Single-node mode: exactly these requests, in this order.
          final want = (expected['requests'] as List).cast<Map>();
          expect(asked, [for (final r in want) r['node'] as int]);
          expect(bodies.map(jsonDecode).toList(), [
            for (final r in want) r['body'],
          ]);
        } else {
          // Every node got exactly this body.
          for (final b in bodies) {
            expect(jsonDecode(b), expected['requestBody']);
          }
          expect(bodies, hasLength(answers.length));
        }
        final want = _asMap(expected['result']);
        for (final id in ids) {
          final w = _asMap(want[id]);
          expect(out[id]!.ok, w['ok'], reason: out[id]!.reason);
          if (w['ok'] == true) {
            expect(
              nodeReadCanonicalJson(out[id]!.doc),
              nodeReadCanonicalJson(w['doc']),
            );
          }
        }
      });
    }
  });

  group('hostile node transport (spec rule 2)', () {
    // A local server that streams bytes forever. The deadline must tear the
    // exchange down: the server sees the connection close, memory stays flat.
    // A raw TCP server, so the test sees the peer close the socket itself
    // (dart:io's HttpServer does not report a write to a vanished client).
    Future<(ServerSocket, List<int>)> endless({bool sendHeaders = true}) async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final live = <int>[0, 0]; // [currently open, ever opened]
      server.listen((socket) async {
        live[0]++;
        live[1]++;
        var closed = false;
        var started = false;
        socket.done.catchError((_) => null);
        socket.listen(
          (_) async {
            if (started) return;
            started = true;
            try {
              if (sendHeaders) {
                socket.add(
                  utf8.encode(
                    'HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n'
                    'transfer-encoding: chunked\r\n\r\n',
                  ),
                );
                final chunk = utf8.encode('10000\r\n${' ' * 65536}\r\n');
                while (!closed) {
                  socket.add(chunk);
                  await Future<void>.delayed(const Duration(milliseconds: 5));
                }
              }
            } catch (_) {}
          },
          onDone: () {
            if (!closed) live[0]--;
            closed = true;
          },
          onError: (_) {
            if (!closed) live[0]--;
            closed = true;
          },
          cancelOnError: true,
        );
      });
      return (server, live);
    }

    for (final headers in [true, false]) {
      test(
        '60 back-to-back reads against an endless ${headers ? 'body' : 'silence'}: '
        'each returns by the deadline, the connection is closed, memory is flat',
        () async {
          final (server, live) = await endless(sendHeaders: headers);
          final client = http.Client();
          addTearDown(() {
            client.close();
            server.close();
          });
          final node = 'http://127.0.0.1:${server.port}';
          final rssBefore = ProcessInfo.currentRss;
          var slowest = Duration.zero;
          for (var i = 0; i < 60; i++) {
            final sw = Stopwatch()..start();
            final out = await readStreamsFromNodes(
              client,
              [node, node],
              ['aa'],
              timeout: const Duration(milliseconds: 100),
            );
            sw.stop();
            if (sw.elapsed > slowest) slowest = sw.elapsed;
            expect(out['aa']!.ok, isFalse);
            expect(out['aa']!.reason, contains('timed out'));
          }
          expect(
            slowest,
            lessThan(const Duration(milliseconds: 100 + 700)),
            reason: 'a read is bounded by the per-node deadline',
          );
          // Every server-side exchange must see its socket closed.
          for (var i = 0; i < 100 && live[0] > 0; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(live[1], greaterThanOrEqualTo(60));
          expect(
            live[0],
            0,
            reason: 'connections left open after the deadline',
          );
          await Future<void>.delayed(const Duration(milliseconds: 500));
          final grew = ProcessInfo.currentRss - rssBefore;
          expect(
            grew,
            lessThan(150 * 1024 * 1024),
            reason: 'resident memory grew by ${grew ~/ (1024 * 1024)} MB',
          );
        },
        timeout: const Timeout(Duration(seconds: 120)),
      );
    }

    test('a body over 8 MB is no answer and reading stops', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var sent = 0;
      server.listen((req) async {
        await req.drain<void>();
        final res = req.response..bufferOutput = false;
        final chunk = List<int>.filled(64 * 1024, 0x20);
        try {
          res.add(utf8.encode('['));
          while (sent < 128 * 1024 * 1024) {
            res.add(chunk);
            sent += chunk.length;
            await res.flush();
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        } catch (_) {}
      });
      final client = http.Client();
      addTearDown(() {
        client.close();
        server.close(force: true);
      });
      final node = 'http://127.0.0.1:${server.port}';
      final out = await readStreamsFromNodes(
        client,
        [node, node],
        ['aa'],
        timeout: const Duration(seconds: 20),
      );
      expect(out['aa']!.ok, isFalse);
      expect(out['aa']!.reason, contains('over 8 MB'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(sent, lessThan(64 * 1024 * 1024));
    });

    test(
      'the returned doc is the agreed double, not the first node raw int64',
      () async {
        const id = 'aa';
        Map<String, dynamic> raw(String n) => {
          'kind': 'raw',
          'status': 200,
          'text':
              '[{"_id":"aa","_rev":"1-x","n":$n},'
              '{"_id":"aa:stream","_rev":"1-y","umid":"u"}]',
        };
        final out = await readStreamsFromNodes(
          _scriptedNodes([
            raw('9007199254740993'),
            raw('9007199254740992'),
            raw('9007199254740992'),
          ], <String>[]),
          ['http://node1.test', 'http://node2.test', 'http://node3.test'],
          [id],
          quorum: 2,
          timeout: const Duration(milliseconds: 50),
        );
        expect(out[id]!.ok, isTrue, reason: out[id]!.reason);
        expect(out[id]!.doc!['n'], 9007199254740992);
      },
    );

    test('numbers past 2^53 are one double, as in the reference', () {
      expect(
        nodeReadCanonicalJson(9007199254740993),
        nodeReadCanonicalJson(9007199254740992),
      );
      expect(nodeReadCanonicalJson(-0.0), nodeReadCanonicalJson(0));
    });
  });

  group('readStreamsFromNodes', () {
    test('refuses a quorum below 1 and any id that is not bare', () {
      final client = MockClient((_) async => http.Response('[]', 200));
      expect(
        () => readStreamsFromNodes(
          client,
          ['http://n.test'],
          [_tenant],
          quorum: 0,
        ),
        throwsArgumentError,
      );
      expect(
        () => readStreamsFromNodes(
          client,
          ['http://n.test'],
          ['$_tenant:volatile'],
        ),
        throwsArgumentError,
      );
      expect(
        () => readStreamsFromNodes(client, ['http://n.test'], ['']),
        throwsArgumentError,
      );
    });

    test(
      'sends a named User-Agent (Cloudflare refuses library defaults)',
      () async {
        String? agent;
        final client = MockClient((request) async {
          agent = request.headers['user-agent'];
          return http.Response('[]', 200);
        });
        await readStreamsFromNodes(client, ['http://n.test/'], [_tenant]);
        expect(agent, nodeReadUserAgent);
        expect(agent, isNot(contains('urllib')));
      },
    );
  });

  group('entry node', () {
    // Shared with the tenant gateway's test/entry-node.test.ts: the same label
    // picks the same position on every gateway, minigate and SDK.
    const vectors = {
      'a': [2, 0, 1, 3],
      'b': [3, 1, 2, 0],
      'c': [0, 1, 3, 2],
      'd': [1, 3, 2, 0],
      'e': [0, 3, 1, 2],
    };
    final nodes = [
      for (var n = 1; n <= 4; n++) 'https://node$n-testnet.varnir.site',
    ];
    vectors.forEach((c, order) {
      test('rendezvous order for $c', () {
        expect(entryNodeOrder(nodes, c * 64), [
          for (final i in order) nodes[i],
        ]);
      });
    });

    test('lock refusals are recognised and the delay doubles with jitter', () {
      expect(isLockRefusal('Busy Locks'), isTrue);
      expect(isLockRefusal('node 2 IBL01'), isTrue);
      expect(isLockRefusal('Signature Incorrect'), isFalse);
      expect(
        lockRetryDelay(1, const Duration(milliseconds: 250), 0),
        const Duration(milliseconds: 125),
      );
      expect(
        lockRetryDelay(1, const Duration(milliseconds: 250), 1),
        const Duration(milliseconds: 250),
      );
      expect(
        lockRetryDelay(3, const Duration(milliseconds: 250), 1),
        const Duration(milliseconds: 1000),
      );
    });

    // A node that refuses with a lock, then commits.
    Transport lockedThenCommit(int refusals, List<String> hits) {
      var n = 0;
      final client = MockClient((request) async {
        hits.add('${request.url.host}${request.url.path}');
        n++;
        final body = n <= refusals
            ? {
                r'$summary': {
                  'commit': 0,
                  'errors': ['Busy Locks'],
                },
              }
            : {
                r'$summary': {'commit': 1, 'errors': []},
                r'$umid': 'UMID-OK',
              };
        return http.Response(jsonEncode(body), 200);
      });
      return Transport([
        for (var i = 1; i <= 4; i++) 'http://node$i.test',
      ], httpClient: client);
    }

    test(
      'a lock refusal is retried at the SAME entry node, then commits',
      () async {
        final hits = <String>[];
        final slept = <Duration>[];
        final transport = lockedThenCommit(2, hits);
        final result = await sendToStreamNode(
          transport,
          [for (var i = 1; i <= 4; i++) 'http://node$i.test'],
          al.Transaction(tx: {'x': 1}),
          'a' * 64,
          sleep: (d) async => slept.add(d),
        );
        expect(result.umid, 'UMID-OK');
        // 'a' enters at position 2 (node3): all three sends go there.
        expect(hits, ['node3.test', 'node3.test', 'node3.test']);
        expect(slept, hasLength(2));
      },
    );

    test('a lock refusal is thrown as it is after the last attempt', () async {
      final hits = <String>[];
      final transport = lockedThenCommit(99, hits);
      await expectLater(
        sendToStreamNode(
          transport,
          [for (var i = 1; i <= 4; i++) 'http://node$i.test'],
          al.Transaction(tx: {'x': 1}),
          'a' * 64,
          sleep: (_) async {},
        ),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.message,
            'message',
            contains('Busy Locks'),
          ),
        ),
      );
      expect(hits, hasLength(4));
    });
  });

  group('transferOnLedger(tenant:)', () {
    final nodes = [for (var n = 1; n <= 4; n++) 'https://node$n.test'];

    // A client whose four ledger nodes answer `POST /a/stream` from [docs]
    // (id -> state document) and commit a `POST /`; the gateway is recorded.
    ({
      VarnirClient client,
      List<String> gateway,
      List<Map<String, dynamic>> submits,
      List<String> reads,
    })
    harness(
      Map<String, Map<String, dynamic>?> docs, {
      bool fallback = false,
      int quorum = 2,
      bool Function(String host)? down,
      Map<String, dynamic>? gatewayStream,
      List<String>? ledgerNodes,
      Future<http.Response> Function(int call)? submit,
      bool gatewayCommits = false,
      http.Response Function()? gatewayPost,
      List<String>? gateways,
    }) {
      final gateway = <String>[];
      final submits = <Map<String, dynamic>>[];
      final reads = <String>[];
      final http_ = MockClient((request) async {
        if (request.url.host == 'deadgw.test') {
          throw http.ClientException('connection reset', request.url);
        }
        if (request.url.host == 'gateway.test') {
          gateway.add('${request.method} ${request.url.path}');
          if (request.url.path.startsWith('/console/stream/')) {
            return http.Response(
              jsonEncode(gatewayStream ?? {'notFound': true}),
              200,
            );
          }
          if (request.url.path == '/orders') return http.Response('[]', 200);
          if (gatewayPost != null && request.method == 'POST') {
            return gatewayPost();
          }
          if (gatewayCommits && request.method == 'POST') {
            return http.Response(
              jsonEncode({
                r'$summary': {'commit': 1, 'errors': []},
                r'$umid': 'UMID-PLAIN',
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }
        if (down != null && down(request.url.host)) {
          throw http.ClientException('down', request.url);
        }
        if (request.url.path == '/a/stream') {
          reads.add(request.url.host);
          final ids =
              ((jsonDecode(utf8.decode(request.bodyBytes)) as Map)[r'$streams']
                      as List)
                  .cast<String>();
          final out = <Map<String, dynamic>>[];
          for (final id in ids) {
            final bare = id.replaceAll(':stream', '');
            final doc = docs[bare];
            if (doc == null) continue;
            out.add(
              id.endsWith(':stream')
                  ? {
                      '_id': id,
                      '_rev': '1-m',
                      'name': 'x',
                      'authorities': [],
                      'txs': [],
                      'umid': 'u' * 64,
                    }
                  : doc,
            );
          }
          return http.Response(jsonEncode(out), 200);
        }
        submits.add({
          'host': request.url.host,
          'body': jsonDecode(utf8.decode(request.bodyBytes)),
        });
        if (submit != null) return submit(submits.length);
        return http.Response(
          jsonEncode({
            r'$summary': {'commit': 1, 'errors': []},
            r'$umid': 'UMID-TENANT',
          }),
          200,
        );
      });
      final client = VarnirClient(
        VarnirClientOptions(
          identity: vecIdentity,
          privateKey: vecPrivateKey,
          gateways: gateways ?? const [vecGateway],
          transferContract: vecTransferContract,
          tokenRegistryStream: vecRegistryStream,
          httpClient: http_,
          ledgerNodes: ledgerNodes ?? nodes,
          nodeReadQuorum: quorum,
          nodeReadGatewayFallback: fallback,
          nodeReadTimeout: const Duration(milliseconds: 200),
        ),
      );
      return (client: client, gateway: gateway, submits: submits, reads: reads);
    }

    Map<String, dynamic> master({Map<String, dynamic> over = const {}}) => {
      '_id': _tenant,
      '_rev': '5-0',
      'kind': 'varnir.tenant',
      'tenantId': _tenant,
      'suspended': false,
      'signing': {'mode': 'membership', 'leaseMs': 2592000000},
      'feeConfig': {
        'version': 2,
        'shards': 4,
        'rates': {
          'transfer': {'bps': 100, 'flat': '5'},
        },
      },
      ...over,
    };

    Map<String, dynamic> member(
      Map<String, dynamic> m, {
      Map<String, dynamic> tm = const {},
    }) {
      final now = DateTime.now().millisecondsSinceEpoch;
      return {
        '_id': vecIdentity,
        '_rev': '9-0',
        'tm': {
          'h': tenantMemberHash(m, vecIdentity),
          'issued': now - 1000,
          'expires': now + 86400000,
          ...tm,
        },
      };
    }

    Future<SendResult> send(VarnirClient c, {String tenantId = _tenant}) =>
        c.transferOnLedger(
          chain: 'sep',
          to: _recipient,
          amount: '0.00000000000001',
          tenant: TenantRef(id: tenantId),
        );

    test(
      'builds the tagged tx, signs with the sender only, enters at the tenant node, asks no gateway for the read',
      () async {
        final m = master();
        final h = harness({_tenant: m, vecIdentity: member(m)});
        final result = await send(h.client);

        expect(result.settled, isTrue);
        expect(result.umid, 'UMID-TENANT');
        expect(
          result.tenant!.shardId,
          shardStreamId(_tenant, shardIndex(vecIdentity, 4)),
        );
        // 0.00000000000001 SEP = 10000 raw: 1% is 100, plus the flat 5.
        expect(result.tenant!.quote.fee, '105');
        expect(result.tenant!.quote.total, '10105');

        // Four reads (one per node), each with both ids; no gateway stream read.
        expect(h.reads.toSet(), {
          'node1.test',
          'node2.test',
          'node3.test',
          'node4.test',
        });
        expect(h.gateway.where((g) => g.contains('/console/stream')), isEmpty);

        // One submit, to the tenant label's entry node ('a' -> position 2).
        expect(h.submits, hasLength(1));
        expect(h.submits.single['host'], 'node3.test');
        final body = _asMap(h.submits.single['body']);
        expect((body[r'$sigs'] as Map).keys.toList(), [vecIdentity]);
        final tx = _asMap(body[r'$tx']);
        expect(tx[r'$contract'], '$vecTransferContract@1');
        expect(
          _asMap(_asMap(_asMap(tx[r'$i'])['owner'])['tenant'])['id'],
          _tenant,
        );
        expect(
          _asMap(_asMap(tx[r'$o'])['tenant'])[r'$stream'],
          result.tenant!.shardId,
        );
        // The signature covers exactly the transmitted $tx.
        expect(
          body[r'$sigs'][vecIdentity],
          signPayload(al.Transaction(tx: tx).signedString, vecPrivateKey),
        );
      },
    );

    test(
      'a sub-tenant enters at its PARENT family node and carries the split',
      () async {
        const sub =
            'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
        final parent = master();
        final s = master(
          over: {
            '_id': sub,
            'tenantId': sub,
            'parentId': _tenant,
            'feeConfig': {
              'version': 7,
              'shards': 2,
              'rates': {
                'transfer': {'bps': 30, 'flat': '1'},
              },
              'terms': {'baseAdjustBps': -2000},
            },
          },
        );
        final h = harness({_tenant: parent, sub: s, vecIdentity: member(s)});
        final result = await send(h.client, tenantId: sub);
        expect(result.tenant!.quote.base, isNotNull);
        expect(result.tenant!.quote.overlay, isNotNull);
        expect(
          h.submits.single['host'],
          'node3.test',
          reason: 'the parent label, not the sub id',
        );
        final tx = _asMap(_asMap(h.submits.single['body'])[r'$tx']);
        expect(_asMap(tx[r'$r'])['parent'], _tenant);
      },
    );

    test(
      'TENANT_READ_FAILED when the master reaches no quorum; nothing is signed or sent; no gateway',
      () async {
        final m = master();
        // Only one node holds it.
        final h = harness({
          _tenant: m,
          vecIdentity: member(m),
        }, down: (host) => host != 'node1.test');
        await expectLater(
          send(h.client),
          throwsA(
            isA<VarnirError>()
                .having((e) => e.code, 'code', VarnirErrorCode.tenantReadFailed)
                .having(
                  (e) => e.message,
                  'message',
                  startsWith(
                    'Could not read the tenant master $_tenant from the ledger nodes',
                  ),
                ),
          ),
        );
        expect(h.submits, isEmpty);
        expect(h.gateway.where((g) => g.contains('/console/stream')), isEmpty);
      },
    );

    test(
      'TENANT_READ_FAILED, not TENANT_NOT_MEMBER, when the member stream is unreadable',
      () async {
        final m = master();
        final h = harness({_tenant: m});
        await expectLater(
          send(h.client),
          throwsA(
            isA<VarnirError>()
                .having((e) => e.code, 'code', VarnirErrorCode.tenantReadFailed)
                .having(
                  (e) => e.message,
                  'message',
                  contains("this identity's own stream"),
                ),
          ),
        );
        expect(h.submits, isEmpty);
      },
    );

    test(
      'TENANT_READ_FAILED when a sub-tenant\'s parent cannot be read',
      () async {
        const sub =
            'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
        final s = master(
          over: {'_id': sub, 'tenantId': sub, 'parentId': _tenant},
        );
        final h = harness({sub: s, vecIdentity: member(s)});
        await expectLater(
          send(h.client, tenantId: sub),
          throwsA(
            isA<VarnirError>()
                .having((e) => e.code, 'code', VarnirErrorCode.tenantReadFailed)
                .having(
                  (e) => e.message,
                  'message',
                  startsWith("Could not read the sub-tenant's parent master"),
                ),
          ),
        );
      },
    );

    test('TENANT_NEEDS_GATEWAY for a live tenant', () async {
      final m = master(
        over: {
          'signing': {'mode': 'live'},
        },
      );
      final h = harness({_tenant: m, vecIdentity: member(m)});
      await expectLater(
        send(h.client),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.code,
            'code',
            VarnirErrorCode.tenantNeedsGateway,
          ),
        ),
      );
      expect(h.submits, isEmpty);
    });

    test(
      'no membership lease: a record past expires is still a member; TENANT_NOT_MEMBER comes from the member record',
      () async {
        final m = master();
        var h = harness({
          _tenant: m,
          vecIdentity: member(m, tm: {'expires': 1}),
        });
        await send(h.client);
        expect(h.submits, hasLength(1));
        h = harness({
          _tenant: m,
          vecIdentity: {'_id': vecIdentity, '_rev': '1-0'},
        });
        await expectLater(
          send(h.client),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.tenantNotMember,
            ),
          ),
        );
      },
    );

    test('VALIDATION for a malformed tenant id, before any read', () async {
      final m = master();
      final h = harness({_tenant: m, vecIdentity: member(m)});
      await expectLater(
        send(h.client, tenantId: 'not-hex'),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.code,
            'code',
            VarnirErrorCode.validation,
          ),
        ),
      );
      expect(h.reads, isEmpty);
    });

    test('VALIDATION when the client was built without ledger nodes', () async {
      final m = master();
      final h = harness({
        _tenant: m,
        vecIdentity: member(m),
      }, ledgerNodes: const []);
      await expectLater(
        send(h.client),
        throwsA(
          isA<VarnirError>()
              .having((e) => e.code, 'code', VarnirErrorCode.validation)
              .having((e) => e.message, 'message', contains('ledgerNodes')),
        ),
      );
    });

    test(
      'the gateway is read ONLY with nodeReadGatewayFallback, and then once per failed id',
      () async {
        final m = master();
        // No node holds anything usable (all down), so every node read fails.
        final off = harness({}, down: (_) => true);
        await expectLater(send(off.client), throwsA(isA<VarnirError>()));
        expect(
          off.gateway.where((g) => g.contains('/console/stream')),
          isEmpty,
        );

        final on = harness(
          {},
          down: (_) => true,
          fallback: true,
          gatewayStream: m,
        );
        // The fallback finds the master but the member stream is the same
        // master doc here, so membership is refused: proof the gateway doc was used.
        await expectLater(
          send(on.client),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.tenantNotMember,
            ),
          ),
        );
        expect(
          on.gateway.where((g) => g.contains('/console/stream')),
          hasLength(2),
        );
      },
    );

    test('nodeReadQuorum below 1 is refused when the client is built', () {
      expect(
        () => VarnirClient(
          VarnirClientOptions(
            identity: vecIdentity,
            privateKey: vecPrivateKey,
            gateways: const [vecGateway],
            nodeReadQuorum: 0,
          ),
        ),
        throwsA(
          isA<VarnirError>()
              .having((e) => e.code, 'code', VarnirErrorCode.validation)
              .having((e) => e.message, 'message', contains('at least 1')),
        ),
      );
    });

    test('a quorum of 3 needs three agreeing nodes', () async {
      final m = master();
      final h = harness(
        {_tenant: m, vecIdentity: member(m)},
        quorum: 3,
        down: (host) => host != 'node1.test' && host != 'node2.test',
      );
      await expectLater(
        send(h.client),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.code,
            'code',
            VarnirErrorCode.tenantReadFailed,
          ),
        ),
      );
    });

    group('no tenant: tag-free fees (plan B7)', () {
      Map<String, dynamic> withM(Map<String, dynamic> m) =>
          member(m, tm: {'m': _tenant});
      Future<SendResult> auto(VarnirClient c, {String? cap}) =>
          c.transferOnLedger(
            chain: 'sep',
            to: _recipient,
            amount: '0.00000000000001',
            maxTenantFee: cap,
          );

      test(
        'a member with no cap sends the tag-free form: shard, {version}, no id, no maxFee, no \$r.tenant',
        () async {
          final m = master();
          final h = harness({_tenant: m, vecIdentity: withM(m)});
          await auto(h.client);
          final tx = _asMap(_asMap(h.submits.single['body'])[r'$tx']);
          expect(tx[r'$i']['owner']['tenant'], {'version': 2});
          expect(tx[r'$o']['tenant'][r'$stream'], isA<String>());
          expect(tx.containsKey(r'$r'), isFalse);
        },
      );

      test(
        'a cap goes through as maxFee in the tagged form; below the quote it is refused before signing',
        () async {
          final m = master();
          final h = harness({_tenant: m, vecIdentity: withM(m)});
          await expectLater(
            auto(h.client, cap: '104'),
            throwsA(isA<VarnirError>()),
          );
          expect(h.submits, isEmpty);
          await auto(h.client, cap: '200');
          final tx = _asMap(_asMap(h.submits.single['body'])[r'$tx']);
          expect(tx[r'$i']['owner']['tenant'], {
            'id': _tenant,
            'version': 2,
            'maxFee': '200',
          });
          expect(tx[r'$r'], {'tenant': _tenant});
        },
      );

      http.Response reject(String m) => http.Response(
        jsonEncode({
          r'$summary': {
            'commit': 0,
            'errors': [m],
          },
          r'$umid': 'U',
        }),
        200,
      );
      const off =
          'Tenants - a shard named without a tenant id needs tag-free fees (tenantFeeFromIdentity), which are not on';

      test(
        'a switch-off refusal is sent once more untagged, then remembered for the same tm',
        () async {
          final m = master();
          final docs = {_tenant: m, vecIdentity: withM(m)};
          final h = harness(
            docs,
            submit: (_) async => reject(off),
            gatewayCommits: true,
          );
          // The untagged retry goes through the gateway (the stub answers it).
          await auto(h.client);
          expect(h.submits.length, 1, reason: 'one tagged send to a node');
          expect(
            h.gateway.where((g) => g == 'POST ').length,
            1,
            reason: 'then the same transfer untagged',
          );
          final readsBefore = h.reads.length;
          await auto(h.client);
          expect(h.submits.length, 1, reason: 'remembered: no tagged send');
          expect(
            h.reads.length - readsBefore,
            lessThanOrEqualTo(4),
            reason: 'only its own stream is read',
          );
        },
      );

      test(
        'the switch turned on during the memory: the untagged send refused "name its shard" is sent tagged in the same call',
        () async {
          final m = master();
          var switchOn = false;
          final committed = http.Response(
            jsonEncode({
              r'$summary': {'commit': 1, 'errors': []},
              r'$umid': 'UMID-X',
            }),
            200,
          );
          final h = harness(
            {_tenant: m, vecIdentity: withM(m)},
            submit: (_) async => switchOn ? committed : reject(off),
            gatewayPost: () => switchOn
                ? reject(
                    'Tenants - this identity belongs to a tenancy: name its shard (\$o.tenant)',
                  )
                : committed,
          );
          await auto(h.client);
          expect(h.submits.length, 1, reason: 'the switch is off: remembered');
          switchOn = true;
          final result = await auto(h.client);
          expect(
            h.gateway.where((g) => g == 'POST ').length,
            2,
            reason: 'the untagged send, refused',
          );
          expect(h.submits.length, 2, reason: 'then tagged in the same call');
          final tx = _asMap(_asMap(h.submits.last['body'])[r'$tx']);
          expect(tx[r'$o']['tenant'], isNotNull);
          expect(result.tenant, isNotNull);
          await auto(h.client);
          expect(
            h.submits.length,
            3,
            reason: 'the memory is cleared: the next send is tagged',
          );
          expect(h.gateway.where((g) => g == 'POST ').length, 2);
        },
      );

      Future<
        ({
          VarnirClient client,
          List<String> gateway,
          List<Map<String, dynamic>> submits,
          List<String> reads,
        })
      >
      remembering(
        Map<String, Map<String, dynamic>?> docs, {
        required http.Response Function() then,
        List<String>? gateways,
      }) async {
        var after = false;
        final committed = http.Response(
          jsonEncode({
            r'$summary': {'commit': 1, 'errors': []},
            r'$umid': 'UMID-X',
          }),
          200,
        );
        final h = harness(
          docs,
          submit: (_) async => after ? committed : reject(off),
          gatewayPost: () => after ? then() : committed,
          gateways: gateways,
        );
        await auto(h.client);
        expect(h.submits.length, 1, reason: 'the switch is off: remembered');
        after = true;
        h.submits.clear();
        h.gateway.clear();
        h.reads.clear();
        return h;
      }

      const shardRefusal =
          'Tenants - this identity belongs to a tenancy: name its shard (\$o.tenant)';

      test(
        'a cap skips the switch-off memory: the capped send is tagged',
        () async {
          final m = master();
          final h = await remembering({
            _tenant: m,
            vecIdentity: withM(m),
          }, then: () => reject(shardRefusal));
          await auto(h.client, cap: '200');
          expect(h.submits.length, 1);
          expect(h.gateway.where((g) => g == 'POST '), isEmpty);
          final tx = _asMap(_asMap(h.submits.single['body'])[r'$tx']);
          expect(tx[r'$i']['owner']['tenant'], {
            'id': _tenant,
            'version': 2,
            'maxFee': '200',
          });
        },
      );

      test(
        'the double-send guard under the memory: "name its shard" after a transport failure is thrown, never rebuilt tagged; the memory is cleared',
        () async {
          final m = master();
          final h = await remembering(
            {_tenant: m, vecIdentity: withM(m)},
            then: () => reject(shardRefusal),
            gateways: const ['https://deadgw.test', vecGateway],
          );
          await expectLater(
            auto(h.client),
            throwsA(
              isA<VarnirError>()
                  .having(
                    (e) => e.afterTransportFailure,
                    'afterTransportFailure',
                    isTrue,
                  )
                  .having(
                    (e) => e.message,
                    'message',
                    contains('name its shard'),
                  ),
            ),
          );
          expect(
            h.gateway.where((g) => g == 'POST ').length,
            1,
            reason: 'one untagged POST answered',
          );
          expect(h.submits, isEmpty, reason: 'no tagged send');
          // The memory is cleared: the next send reads the tenancy and is tagged.
          await auto(h.client);
          expect(h.submits.length, 1);
        },
      );

      test(
        'the fresh read after a stale memory finds no tenancy: the refusal is thrown, with no second send',
        () async {
          final m = master();
          final docs = <String, Map<String, dynamic>?>{
            _tenant: m,
            vecIdentity: withM(m),
          };
          final h = await remembering(
            docs,
            then: () {
              // The member left meanwhile: its record no longer names a tenancy.
              (docs[vecIdentity]!['tm'] as Map).remove('m');
              return reject(shardRefusal);
            },
          );
          await expectLater(
            auto(h.client),
            throwsA(
              isA<VarnirError>().having(
                (e) => e.message,
                'message',
                contains('name its shard'),
              ),
            ),
          );
          expect(
            h.gateway.where((g) => g == 'POST ').length,
            1,
            reason: 'no second send',
          );
          expect(h.submits, isEmpty);
        },
      );

      test(
        'a switch-off refusal after a transport failure is never retried untagged',
        () async {
          final m = master();
          final h = harness(
            {_tenant: m, vecIdentity: withM(m)},
            submit: (call) async => call == 1
                ? throw http.ClientException('connection reset')
                : reject(
                    'Tenants - a key with a spending policy cannot send a tenant-tagged transfer',
                  ),
          );
          await expectLater(
            auto(h.client, cap: '200'),
            throwsA(
              isA<VarnirError>().having(
                (e) => e.afterTransportFailure,
                'afterTransportFailure',
                isTrue,
              ),
            ),
          );
          expect(
            h.gateway.where((g) => g == 'POST '),
            isEmpty,
            reason: 'no untagged retry',
          );
        },
      );

      test('no m, revoked or stopped: untagged, never a shard', () async {
        for (final docs in [
          {_tenant: master(), vecIdentity: member(master())},
          {
            _tenant: master(
              over: {'revokedBefore': DateTime.now().millisecondsSinceEpoch},
            ),
            vecIdentity: withM(master()),
          },
          {
            _tenant: master(over: {'suspended': true}),
            vecIdentity: withM(master()),
          },
        ]) {
          final h = harness(docs);
          // Untagged goes to the gateway (the stub refuses it): nothing reaches a ledger node.
          await expectLater(auto(h.client), throwsA(isA<VarnirError>()));
          expect(h.submits, isEmpty);
          expect(h.gateway, contains('POST '));
        }
      });
    });
  });

  group('regressions', () {
    // A synced SUB-tenant drops `$r.tenant` and re-adds `$r` for the parent.
    // The re-added `$r` lands AFTER `$expire`; the signed bytes depend on it.
    test(
      'a synced sub-tenant puts \$r after \$expire with only the parent',
      () {
        const sub =
            'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
        const now = 1800000000000;
        final parent = {
          '_id': _tenant,
          'kind': 'varnir.tenant',
          'tenantId': _tenant,
          'suspended': false,
          'signing': {'mode': 'membership'},
          'feeConfig': {
            'version': 2,
            'shards': 4,
            'rates': {
              'transfer': {'bps': 100, 'flat': '5'},
            },
          },
        };
        final s = {
          '_id': sub,
          'kind': 'varnir.tenant',
          'tenantId': sub,
          'parentId': _tenant,
          'suspended': false,
          'signing': {'mode': 'membership'},
          'copySeq': 1,
          'copyEpoch': 1,
          'copyValidUntil': now + 86400000,
          'copySynced': [0, 1],
          'shardsCreated': 2,
          'feeConfig': {
            'version': 7,
            'shards': 2,
            'rates': {
              'transfer': {'bps': 30, 'flat': '1'},
            },
          },
        };
        final from = vecIdentity;
        final b = buildMembershipTransfer(
          cryptoTransferId: 'd' * 64,
          namespace: 'varnir',
          from: from,
          to: _recipient,
          network: 'SEP',
          token: '#native',
          amount: '10000',
          tenantId: sub,
          master: s,
          parent: parent,
          senderState: {
            'tm': {
              'h': tenantMemberHash(s, from),
              'issued': now - 1000,
              'expires': now + 86400000,
            },
          },
          expire: now + 180000,
          now: now,
        );
        expect(b.tx.keys.toList(), [
          r'$contract',
          r'$namespace',
          r'$entry',
          r'$i',
          r'$o',
          r'$expire',
          r'$r',
        ]);
        expect(jsonEncode(b.tx[r'$r']), jsonEncode({'parent': _tenant}));
      },
    );

    test(
      'sub-tenant fee: base from the parent scaled by baseAdjustBps, never above 10000 bps',
      () {
        final parent = {
          'feeConfig': {
            'rates': {
              'transfer': {'bps': 9000, 'flat': '100'},
            },
          },
        };
        final sub = {
          'feeConfig': {
            'rates': {
              'transfer': {'bps': 0, 'flat': '0'},
            },
            'terms': {'baseAdjustBps': 5000},
          },
        };
        final q = quoteSplit(sub, parent, 'transfer', '1000000');
        // 9000 * 1.5 = 13500 -> clamped to 10000 bps: the whole amount; flat 150.
        expect(q.base, '1000150');
        expect(q.overlay, '0');
        expect(q.fee, '1000150');
        expect(
          () => quoteSplit(
            {
              'feeConfig': {
                'terms': {'baseAdjustBps': 10001},
              },
            },
            parent,
            'transfer',
            '1',
          ),
          throwsArgumentError,
        );
      },
    );
  });
}

/// buildMembershipTransfer from a builds vector's input.
MembershipTransfer _buildFromVectorInput(Map<String, dynamic> i) =>
    buildMembershipTransfer(
      cryptoTransferId: i['cryptoTransferId'] as String,
      namespace: i['namespace'] as String,
      from: i['from'] as String,
      to: i['to'] as String,
      network: i['network'] as String,
      token: i['token'] as String,
      amount: i['amount'] as String,
      tenantId: i['tenantId'] as String,
      master: i['master'] == null ? null : _asMap(i['master']),
      parent: i['parent'] == null ? null : _asMap(i['parent']),
      senderState: i['senderState'] == null ? null : _asMap(i['senderState']),
      expire: i['expire'] as int,
      now: i['now'] as int,
      ownerExtra: i['ownerExtra'] == null ? const {} : _asMap(i['ownerExtra']),
      toExtra: i['toExtra'] == null ? const {} : _asMap(i['toExtra']),
    );
