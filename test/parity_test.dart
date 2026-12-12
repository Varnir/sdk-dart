// What the shared vectors CANNOT see in the SDK parity wave 1 methods
// (the parity port list, "Vectors cannot see"): the client's
// memory of holds, the no-read owner-key path, the timing of
// watchPendingApprovals, the client-side refusals, which key signs an API
// request, the recovery client's missing-contract refusal, and checkWallet
// past its first request.
// Each is transcribed from the TypeScript reference and pinned here.
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:varnir/src/client.dart'
    show createdStreamRetryDelays, walletCheckRetryDelay;
import 'package:varnir/varnir.dart';

import 'support.dart';

final _until = '2099-01-01T00:00:00.000Z';

TypeMatcher<VarnirError> _code(VarnirErrorCode code) =>
    isA<VarnirError>().having((e) => e.code, 'code', code);

List<Captured> _ledgerPosts(Recorder rec) => [
  for (final r in rec.requests)
    if (r.verb == 'POST' && r.body.contains(r'$tx')) r,
];

Map<String, dynamic> _tx(Captured post) =>
    (jsonDecode(post.body) as Map<String, dynamic>)[r'$tx']
        as Map<String, dynamic>;

/// Answers ledger submits from [answers] in order, everything else from the
/// recorder's fixtures.
void _ledger(Recorder rec, List<Map<String, Object?>> answers) {
  rec.intercept = (request) async {
    if (request.method == 'POST' && request.body.contains(r'$tx')) {
      rec.requests.add(
        Captured('POST', 'gateway', '/', request.body, const []),
      );
      return http.Response(jsonEncode(answers.removeAt(0)), 200);
    }
    return null;
  };
}

Map<String, Object?> _committed([Map<String, Object?> extra = const {}]) => {
  r'$umid': 'ab' * 32,
  r'$summary': {'commit': 1},
  r'$streams': {'new': [], 'updated': []},
  ...extra,
};

void main() {
  setUp(() {
    createdStreamRetryDelays = const [Duration.zero];
    walletCheckRetryDelay = Duration.zero;
  });

  group('withdrawal holds', () {
    test(
      'cancelling a held invoice payment names the invoice wallet as \$o.wallet; a plain ledger hold does not',
      () async {
        // A held payinvoice records `invoice: {id, wallet, key, tenantId}` on
        // its l2.hold stream; the contract refuses the cancel without it.
        final wallet = '9' * 64;
        Future<Object?> outputs(String doc) async {
          final rec = Recorder({'/console/stream/HOLDL2': doc});
          _ledger(rec, [_committed()]);
          await vectorClient(rec).cancelHeldTransfer('HOLDL2');
          final body = rec.requests
              .firstWhere((r) => r.body.contains('holdcancel'))
              .body;
          return (jsonDecode(body) as Map)[r'$tx'][r'$o'];
        }

        expect(
          await outputs(
            '{"to":"$vecOther","invoice":{"id":"${'b' * 64}","wallet":"$wallet","key":"niles:#native:5","tenantId":null},'
            '"hold":{"id":"HOLDL2","kind":"l2","state":"held","until":"$_until"}}',
          ),
          {
            'hold': {r'$stream': 'HOLDL2'},
            'wallet': {r'$stream': wallet},
          },
        );
        expect(
          await outputs(
            '{"to":"$vecOther","hold":{"id":"HOLDL2","kind":"l2","state":"held","until":"$_until"}}',
          ),
          {
            'hold': {r'$stream': 'HOLDL2'},
          },
        );
      },
    );

    test(
      'a send that reports a hold is remembered: waitForTransfer(umid) alone refuses it, and a cancel forgets it',
      () async {
        final rec = Recorder({
          '/console/stream/HOLDL2':
              '{"to":"$vecOther","hold":{"id":"HOLDL2","kind":"l2","state":"held","until":"$_until"}}',
        });
        _ledger(rec, [
          _committed({
            r'$responses': [
              [
                {'id': 'X'},
                {
                  'id': 'HOLDL2',
                  'hold': {'kind': 'l2', 'state': 'held', 'until': _until},
                },
              ],
            ],
          }),
          _committed(),
        ]);
        final c = vectorClient(rec);
        final sent = await c.send(chain: 'niles', to: vecOther, amount: '1');
        expect(sent.hold?.id, 'HOLDL2');
        expect(sent.settled, isFalse, reason: 'held money has not moved');
        expect(sent.held, isFalse, reason: 'held is the co-sign hold only');

        await expectLater(
          c.waitForTransfer(sent.umid!, interval: Duration.zero),
          throwsA(
            _code(VarnirErrorCode.withdrawalHeld)
                .having((e) => e.holdId, 'holdId', 'HOLDL2')
                .having((e) => e.holdUntil, 'holdUntil', _until),
          ),
        );

        await c.cancelHeldTransfer('HOLDL2');
        rec.responses['/receipt/${sent.umid}'] = '{"success":true}';
        rec.reset();
        final receipt = await c.waitForTransfer(
          sent.umid!,
          interval: Duration.zero,
        );
        expect(receipt['success'], isTrue);
        expect(rec.requests.map((r) => r.path), [
          '/receipt/${sent.umid}',
        ], reason: 'a forgotten hold is not re-read');
      },
    );

    test('samePublicKey: hex ignores case and 0x, base64 never folds case', () {
      expect(samePublicKey('0xABCDEF', 'abcdef'), isTrue);
      expect(samePublicKey(' 0Xabcdef ', '0xABCDEF'), isTrue);
      expect(samePublicKey('ml-dsa-65:AbC+/=', 'ml-dsa-65:AbC+/='), isTrue);
      expect(samePublicKey('AbCd', 'abcd'), isTrue, reason: 'both read as hex');
      expect(samePublicKey('AbC+/=', 'abc+/='), isFalse);
      expect(samePublicKey('', ''), isFalse);
    });

    test(
      'the owner-key gate matches an authority stored as upper-case hex',
      () async {
        final rec = Recorder({
          '/console/stream/$vecIdentity%3Astream':
              '{"authorities":[{"public":"${vecOwnWireKey.toUpperCase().replaceFirst('0X', '0x')}","type":"secp256k1","stake":100}]}',
          '/console/stream/$vecIdentity': '{"restrictions":{}}',
        });
        _ledger(rec, [_committed()]);
        await vectorClient(rec).setWithdrawalHold(false);
        expect(_ledgerPosts(rec), hasLength(1));
      },
    );

    test('a hold holding its tenancy fee names the shard and enters at the '
        "tenancy family's node", () async {
      // Decision D3 + review M2 (chain-client speedUpTransfer): while
      // `tenantFee` is "held" the release names that shard as `$o.tenant`
      // and enters at the tenancy's node (the parent's for a sub-tenancy,
      // read from the shard's copy).
      final key = generateKey(VarnirKeyType.secp256k1);
      const nodes = [
        'https://n1.test',
        'https://n2.test',
        'https://n3.test',
        'https://n4.test',
      ];
      // Ids whose entry node is neither the first node nor each other's,
      // so the check cannot pass by coincidence.
      String pick(List<String> avoid) => '123456789abcdef'
          .split('')
          .map((c) => c * 64)
          .firstWhere((id) => !avoid.contains(entryNodeOrder(nodes, id)[0]));
      final tenant = pick([nodes[0]]);
      final parent = pick([nodes[0], entryNodeOrder(nodes, tenant)[0]]);
      final shard = '7' * 64;
      final cases = <(String, String?, String?)>[
        ('held', '{"kind":"varnir.tenant.shard","tenantId":"$tenant"}', tenant),
        (
          'held',
          '{"kind":"varnir.tenant.shard","tenantId":"$tenant","copy":{"parentId":"$parent"}}',
          parent,
        ),
        ('paid', null, null),
      ];
      for (final (state, shardDoc, family) in cases) {
        final rec = Recorder({
          '/console/stream/HOLDL2':
              '{"to":"$vecOther","tenantFee":{"state":"$state","tenantId":"$tenant","shard":"$shard","fee":"105","asset":"sep:#native"},'
              '"hold":{"id":"HOLDL2","kind":"l2","state":"held","until":"$_until","failedAttempts":0}}',
          '/console/stream/$shard': ?shardDoc,
        });
        String? ledgerUrl;
        String? ledgerBody;
        rec.intercept = (request) async {
          if (request.method == 'POST' && request.body.contains(r'$tx')) {
            ledgerUrl = request.url.toString();
            ledgerBody = request.body;
            return http.Response(
              jsonEncode(
                _committed({
                  r'$responses': [
                    {
                      'hold': {
                        'id': 'HOLDL2',
                        'kind': 'l2',
                        'state': 'released-early',
                        'until': _until,
                        'failedAttempts': 0,
                      },
                    },
                  ],
                }),
              ),
              200,
            );
          }
          return null;
        };
        final c = VarnirClient(
          VarnirClientOptions(
            identity: key.identity,
            privateKey: key.privateKey,
            gateways: const [vecGateway],
            ledgerNodes: nodes,
            transferContract: vecTransferContract,
            httpClient: rec.client,
          ),
        );
        await c.speedUpTransfer('HOLDL2', 'ABCD-EFGH-JKMN-PQRS');
        final o =
            ((jsonDecode(ledgerBody!) as Map)[r'$tx'] as Map)[r'$o'] as Map;
        if (family == null) {
          expect(o.containsKey('tenant'), isFalse, reason: 'settled: no shard');
        } else {
          expect(o['tenant'], {r'$stream': shard});
          expect(ledgerUrl, startsWith(entryNodeOrder(nodes, family)[0]));
        }
      }
    });

    test(
      'speeding up a held invoice payment is refused before anything is sent',
      () async {
        // A held payinvoice's release needs the invoice's streams as outputs,
        // which speedUpTransfer does not name.
        final key = generateKey(VarnirKeyType.secp256k1);
        final rec = Recorder({
          '/console/stream/HOLDL2':
              '{"to":"$vecOther","invoice":{"id":"${'b' * 64}","wallet":"${'9' * 64}","key":"niles:#native:5","tenantId":null},'
              '"hold":{"id":"HOLDL2","kind":"l2","state":"held","until":"$_until"}}',
        });
        _ledger(rec, [_committed()]);
        final c = VarnirClient(
          VarnirClientOptions(
            identity: key.identity,
            privateKey: key.privateKey,
            gateways: const [vecGateway],
            transferContract: vecTransferContract,
            httpClient: rec.client,
          ),
        );
        await expectLater(
          c.speedUpTransfer('HOLDL2', 'ABCD-EFGH-JKMN-PQRS'),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.validation,
            ),
          ),
        );
        expect(_ledgerPosts(rec), isEmpty);
      },
    );

    test('an owner key that hashes to its identity needs no read', () async {
      final key = generateKey(VarnirKeyType.secp256k1);
      final rec = Recorder({
        '/console/stream/HOLDL1':
            '{"toAddress":"$vecAddress","hold":{"id":"HOLDL1","kind":"l1","state":"held","until":"$_until"}}',
      });
      _ledger(rec, [
        _committed({
          r'$responses': [
            {
              'hold': {
                'id': 'HOLDL1',
                'kind': 'l1',
                'state': 'released-early',
                'until': _until,
              },
            },
          ],
        }),
      ]);
      final c = VarnirClient(
        VarnirClientOptions(
          identity: key.identity,
          privateKey: key.privateKey,
          gateways: const [vecGateway],
          transferContract: vecTransferContract,
          httpClient: rec.client,
        ),
      );
      final r = await c.speedUpTransfer('HOLDL1', 'ABCD-EFGH-JKMN-PQRS');
      expect(r.released, isTrue);
      expect(rec.requests.map((r) => r.path), [
        '/console/stream/HOLDL1',
        '/',
      ], reason: 'no authority read for a key that IS the identity');
    });

    test(
      'setWithdrawalHold: on takes effect at submit time; off falls back to submit + 24 h',
      () async {
        final rec = Recorder({
          '/console/stream/$vecIdentity%3Astream':
              '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":100}]}',
          '/console/stream/$vecIdentity': '{"restrictions":{}}',
        });
        final c = vectorClient(rec);
        final before = DateTime.now().toUtc();
        final on = await c.setWithdrawalHold(true);
        final onAt = DateTime.parse(on.effectiveAt);
        expect(
          onAt.isBefore(before.subtract(const Duration(seconds: 1))),
          isFalse,
        );
        expect(on.effectiveAt, endsWith('Z'));

        // No $responses, and the read-back finds no pending turn-off.
        final off = await c.setWithdrawalHold(false);
        final offAt = DateTime.parse(off.effectiveAt);
        expect(
          offAt.difference(before).inHours,
          inInclusiveRange(23, 24),
          reason: 'the 24-hour estimate',
        );
      },
    );

    test(
      'learnKnownAddresses refuses before anything is sent: not 64 hex, or no ids',
      () async {
        final rec = Recorder();
        final c = vectorClient(rec);
        await expectLater(
          c.learnKnownAddresses(['abc']),
          throwsA(_code(VarnirErrorCode.validation)),
        );
        await expectLater(
          c.learnKnownAddresses(const []),
          throwsA(_code(VarnirErrorCode.validation)),
        );
        expect(rec.requests, isEmpty);
      },
    );

    test('waitForTransfer times out with a TimeoutException', () async {
      final rec = Recorder({'/receipt/U1': 'Invalid UMID'});
      await expectLater(
        vectorClient(rec).waitForTransfer(
          'U1',
          timeout: const Duration(milliseconds: 30),
          interval: const Duration(milliseconds: 5),
        ),
        throwsA(isA<TimeoutException>()),
      );
    });
  });

  group('watchPendingApprovals', () {
    test(
      'polls at once, reports each id once, hands errors to onError and stops',
      () async {
        var polls = 0;
        final rec = Recorder({
          '/console/stream/$vecIdentity':
              '{"pendingTreasury":{"P1":{"umid":"U1"}}}',
          '/console/stream/P1':
              '{"requiresTreasury":true,"expiresAt":"$_until"}',
        });
        rec.intercept = (request) async {
          if (request.url.path == '/console/stream/$vecIdentity') {
            polls++;
            // The third poll fails: reported, and the watcher goes on.
            if (polls == 3) throw http.ClientException('down');
          }
          return null;
        };
        final reported = <String>[];
        final errors = <Object>[];
        final stop = vectorClient(rec).watchPendingApprovals(
          (a) => reported.add(a.id),
          interval: const Duration(milliseconds: 5),
          onError: errors.add,
        );
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);
        expect(
          polls,
          greaterThanOrEqualTo(1),
          reason: 'the first poll is immediate',
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        stop();
        final at = polls;
        expect(reported, ['P1'], reason: 'an id is reported once per watcher');
        expect(errors, isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(polls, at, reason: 'nothing is polled after stop');
      },
    );
  });

  group('addKey', () {
    test('refuses what the contract would store and never enforce', () async {
      final rec = Recorder();
      final c = vectorClient(rec);
      for (final call in <Future<String> Function()>[
        () => c.addKey(vecPublicKey, approvalThreshold: '5'),
        () => c.addKey(
          vecPublicKey,
          role: KeyRole.offledger,
          approvalThreshold: '0',
        ),
        () => c.addKey(
          vecPublicKey,
          policy: const SpendPolicy(
            rules: {'TRX-NILE:#native': AssetRule(periodCap: '9')},
          ),
        ),
        () => c.addKey(vecPublicKey, keyType: 'ml-dsa-65'),
        () => c.addKey(vecPublicKey, role: 'admin'),
        () => c.addKey(vecPublicKey, expire: '2030-01-01T00:00:00'),
        () => c.addKey(vecPublicKey, expire: '2020-01-01T00:00:00Z'),
      ]) {
        await expectLater(call(), throwsA(_code(VarnirErrorCode.validation)));
      }
      expect(_ledgerPosts(rec), isEmpty);
    });

    test(
      'expire: read against the authorities, written into add, and never the last permanent key',
      () async {
        final rec = Recorder({
          '/console/stream/$vecIdentity%3Astream':
              '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":100}]}',
          '/console/stream/$vecIdentity': '{"restrictions":{}}',
        });
        final c = vectorClient(rec);
        await c.addKey(vecPublicKey, expire: '2030-01-01T00:00:00Z');
        final add =
            (_tx(_ledgerPosts(rec).single)[r'$i'] as Map)['owner']['add'];
        expect(add['expire'], '2030-01-01T00:00:00Z');

        // The owner key is the only permanent one: giving it an expiry
        // would lock the identity out.
        await expectLater(
          c.addKey(vecOwnWireKey, expire: '2030-01-01T00:00:00Z'),
          throwsA(_code(VarnirErrorCode.validation)),
        );
      },
    );

    test('the owner key that hashes to the identity cannot expire', () async {
      final key = generateKey(VarnirKeyType.secp256k1);
      final rec = Recorder();
      final c = VarnirClient(
        VarnirClientOptions(
          identity: key.identity,
          privateKey: key.privateKey,
          gateways: const [vecGateway],
          keysContract: vecKeysContract,
          httpClient: rec.client,
        ),
      );
      await expectLater(
        c.addKey(key.publicKey, expire: '2030-01-01T00:00:00Z'),
        throwsA(_code(VarnirErrorCode.validation)),
      );
      expect(rec.requests, isEmpty);
    });
  });

  group('useApiKey / useOwnKey', () {
    test('a half key pair is refused', () {
      final c = vectorClient(Recorder());
      expect(
        () => c.useApiKey(
          const KeyPair(type: 'secp256k1', privateKey: '', publicKey: '0x02'),
        ),
        throwsA(_code(VarnirErrorCode.validation)),
      );
    });

    test(
      'the attached key signs API requests; ledger writes and the payout speed record keep the own key',
      () async {
        final rec = Recorder({
          '/wallets/by-address/TRX-NILE/$vecAddress': notFoundFixture,
        });
        _ledger(rec, [_committed()]);
        final c = vectorClient(rec);
        final api = KeyPair(
          type: 'secp256k1',
          privateKey: vecApiPrivateKey,
          publicKey: publicKeyFor(vecApiPrivateKey),
        );
        c.useApiKey(api);
        await c.getWebhookSettings();
        await c.send(
          chain: 'niles',
          to: vecAddress,
          amount: '1',
          speed: PayoutSpeed.instant,
        );
        final keys = {
          for (final r in rec.requests)
            if (r.headerValues.containsKey('x-varnir-api-key'))
              r.path: r.headerValues['x-varnir-api-key'],
        };
        expect(keys['/api/users/$vecIdentity/webhook'], api.publicKey);
        expect(keys['/api/withdrawals/speed'], c.publicKey);
        expect(
          (jsonDecode(_ledgerPosts(rec).single.body) as Map)[r'$sigs']
              .keys
              .single,
          vecIdentity,
        );
      },
    );
  });

  // The guardian-key recovery client is pinned by recovery_test.dart
  // (recovery-guardian.json): its reads come from the ledger nodes, not a gateway.
  group('social recovery', () {
    test(
      'no Varnir.Recovery id is VALIDATION, before anything is sent',
      () async {
        final rec = Recorder();
        final c = VarnirClient(
          VarnirClientOptions(
            identity: vecIdentity,
            privateKey: vecPrivateKey,
            gateways: const [vecGateway],
            httpClient: rec.client,
          ),
        );
        await expectLater(
          c.disableRecovery(),
          throwsA(_code(VarnirErrorCode.validation)),
        );
        expect(rec.requests, isEmpty);
      },
    );
  });

  group('leaveTenant', () {
    test('naming this identity as the tenant is VALIDATION', () async {
      final rec = Recorder();
      await expectLater(
        vectorClient(rec).leaveTenant(tenantId: vecIdentity),
        throwsA(_code(VarnirErrorCode.validation)),
      );
      expect(rec.requests, isEmpty);
    });

    test('a commit with no umid is OUTCOME_UNKNOWN', () async {
      final rec = Recorder({'/': r'{"$summary":{"commit":1}}'});
      await expectLater(
        vectorClient(rec).leaveTenant(),
        throwsA(_code(VarnirErrorCode.outcomeUnknown)),
      );
    });
  });

  group('order proposals', () {
    test('placeOrder proposes when the key needs approval', () async {
      final rec = Recorder({
        '/console/stream/$vecIdentity%3Astream':
            '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":80,"label":"treasury"}]}',
        '/console/stream/$vecIdentity':
            '{"restrictions":{},"hasTreasury":true,"requiresTreasury":"0"}',
        '/':
            r'{"$summary":{"commit":1},"$umid":"UPROP","$responses":[{"proposal":"PROP9","expiresAt":"2099-01-01T00:00:00.000Z"}]}',
      });
      final placed = await vectorClient(rec).placeOrder(
        give: const OrderLeg(chain: 'niles', amount: '1.5'),
        want: const OrderLeg(chain: 'niles', amount: '1.5'),
        expireMs: 1800000000000,
      );
      expect(placed.status, PlacedOrder.awaitingApproval);
      expect(placed.proposal, 'PROP9');
      expect(placed.umid, 'UPROP');
      expect(_tx(_ledgerPosts(rec).single)[r'$entry'], 'proposeOrder');
      expect(rec.requests.where((r) => r.path == '/order'), isEmpty);
    });

    test(
      'placeOrder raises the signed order once when the gateway answers APPROVAL_REQUIRED',
      () async {
        final rec = Recorder({
          '/order':
              '{"status":"fail","code":"APPROVAL_REQUIRED","error":"needs approval"}',
          '/':
              r'{"$summary":{"commit":1},"$umid":"UPROP","$streams":{"new":[{"id":"PROPNEW"}]}}',
        });
        final placed = await vectorClient(rec).placeOrder(
          give: const OrderLeg(chain: 'niles', amount: '1.5'),
          want: const OrderLeg(chain: 'niles', amount: '1.5'),
          expireMs: 1800000000000,
        );
        expect(placed.status, PlacedOrder.awaitingApproval);
        expect(placed.proposal, 'PROPNEW', reason: r'from $streams.new');
        final posted = jsonDecode(
          rec.requests.firstWhere((r) => r.path == '/order').body,
        );
        final proposed = _tx(_ledgerPosts(rec).single)[r'$i']['maker'];
        expect(proposed['sig'], posted['sig'], reason: 'the same signed order');
      },
    );

    test('postOrder reports a plan cap as PLAN_LIMIT', () async {
      final rec = Recorder({
        '/order':
            '{"status":"fail","code":"plan_limit","limit":"openOrders","planId":"free","count":5,"cap":5}',
      });
      final c = vectorClient(rec);
      final signed = await c.createOrder(
        give: const OrderLeg(chain: 'niles', amount: '1'),
        want: const OrderLeg(chain: 'niles', amount: '1'),
        expireMs: 1800000000000,
      );
      await expectLater(
        c.postOrder(signed),
        throwsA(
          _code(
            VarnirErrorCode.planLimit,
          ).having((e) => e.planLimit?.limit, 'planLimit.limit', 'openOrders'),
        ),
      );
    });

    Future<SignedOrder> anOrder(VarnirClient c) => c.createOrder(
      give: const OrderLeg(chain: 'niles', amount: '1'),
      want: const OrderLeg(chain: 'niles', amount: '1'),
      expireMs: 1800000000000,
    );

    VarnirClient twoGateways(Recorder rec) => VarnirClient(
      VarnirClientOptions(
        identity: vecIdentity,
        privateKey: vecPrivateKey,
        gateways: const ['https://g1.test', 'https://g2.test'],
        swapContract: vecSwapContract,
        httpClient: rec.client,
      ),
    );

    test(
      'postOrder posts to every gateway at once: one slow gateway, not the sum',
      () async {
        final rec = Recorder();
        var inFlight = 0;
        var most = 0;
        rec.intercept = (request) async {
          if (request.url.path != '/order') return null;
          inFlight++;
          most = inFlight > most ? inFlight : most;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          inFlight--;
          return http.Response('{"status":"ok"}', 200);
        };
        final c = twoGateways(rec);
        final signed = await anOrder(c);
        await c.postOrder(signed);
        expect(most, 2, reason: 'both gateways were asked concurrently');
      },
    );

    test(
      'postOrder: a plan cap wins over an approval refusal from another gateway',
      () async {
        final rec = Recorder();
        rec.intercept = (request) async {
          if (request.url.path != '/order') return null;
          return request.url.host == 'g1.test'
              ? http.Response(
                  '{"status":"fail","code":"APPROVAL_REQUIRED","error":"x"}',
                  200,
                )
              : http.Response(
                  '{"status":"fail","code":"plan_limit","limit":"openOrders","planId":"free","count":1,"cap":1}',
                  200,
                );
        };
        final c = twoGateways(rec);
        await expectLater(
          c.postOrder(await anOrder(c)),
          throwsA(_code(VarnirErrorCode.planLimit)),
        );
      },
    );

    test(
      'postOrder: gateways answering 5xx or not at all is NODE_UNREACHABLE, not a rejection',
      () async {
        final rec = Recorder();
        rec.intercept = (request) async {
          if (request.url.path != '/order') return null;
          if (request.url.host == 'g1.test') {
            return http.Response('{"error":"upstream"}', 503);
          }
          throw http.ClientException('connection refused');
        };
        final c = twoGateways(rec);
        await expectLater(
          c.postOrder(await anOrder(c)),
          throwsA(_code(VarnirErrorCode.nodeUnreachable)),
        );
      },
    );

    test('approveOrder refuses the key that raised the proposal', () async {
      final ownHash = keysHash(vecOwnWireKey);
      final rec = Recorder({
        '/console/stream/PROP1':
            '{"kind":"swap-order","order":{"expire":1800000000000},"orderHash":"H",'
            '"proposedBy":"$ownHash","expiresAt":"$_until"}',
        '/console/stream/$vecIdentity%3Astream':
            '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":80,"label":"treasury"}]}',
        '/console/stream/$vecIdentity': '{"restrictions":{}}',
      });
      await expectLater(
        vectorClient(rec).approveOrder('PROP1'),
        throwsA(_code(VarnirErrorCode.treasuryGated)),
      );
      expect(_ledgerPosts(rec), isEmpty);
    });
  });
}

/// sha256 of a public key's on-wire string: how proposedBy names a key.
String keysHash(String wire) => sha256.convert(utf8.encode(wire)).toString();
