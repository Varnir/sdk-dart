// checkWallet past its first request - everything the vectors cannot see
// (requests.json records only the quote): the TronGrid read and its proxy
// fallback, the Deep re-quote, the Varnir.Plans hold, POST /api/check and its
// hold_missing retries, the maxPrice guard, a 202, and cancellation. Each step
// is transcribed from the reference's wallet-check.ts.
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:varnir/src/client.dart' show walletCheckRetryDelay;
import 'package:varnir/varnir.dart';

import 'support.dart';

const _checkId = '0123456789abcdef0123456789abcdef';
const _start = 1800000000000;
final _notAfter = 4070908800000;

String _ref(String code) =>
    'c1.$code.${_notAfter.toRadixString(36)}.${'A' * 22}.${'B' * 22}';

Map<String, Object?> _quote({
  String depth = 'basic',
  String size = 'small',
  bool multisig = false,
  int price = 20,
  bool? free = false,
}) {
  final keys = depth == 'basic'
      ? ['check.basic']
      : ['check.deep.${size[0]}', if (multisig) 'check.multisig'];
  final credits = [
    for (var i = 0; i < keys.length; i++)
      i == 0 ? price - (keys.length - 1) : 1,
  ];
  return {
    'depth': depth,
    'size': size,
    'multisig': multisig,
    'premium': false,
    'service': 'check',
    'priceKeys': keys,
    'breakdown': [
      for (var i = 0; i < keys.length; i++)
        {'key': keys[i], 'credits': credits[i]},
    ],
    'price': price,
    'cap': 1000,
    'ref': _ref('${depth[0]}${size[0]}${multisig ? 1 : 0}0'),
    'notAfter': _notAfter,
    'holdMs': 900000,
    'freeEligible': free,
    'freeReason': null,
    'freeNextAt': null,
    'disclaimer': 'An internal indicator, not advice.',
  };
}

Map<String, Object?> _result({bool chargePending = false}) => {
  'id': _checkId,
  'report': {
    'v': 1,
    'chain': 'tron',
    'address': vecAddress,
    'depth': 'basic',
    'generatedAt': _start,
    'engineVersion': 1,
    'score': {
      'value': 72,
      'band': {'id': 'normal', 'min': 60, 'label': 'Normal'},
      'signals': [],
      'top3': [],
      'confidence': 'high',
      'notEnoughHistory': false,
      'scoringVersion': 1,
    },
    'adjustment': null,
    'writer': {
      'walletType': {'kind': 'personal', 'confidence': 'high', 'why': 'w'},
      'headline': 'A wallet.',
      'facts': [],
      'patterns': [],
      'changes': [],
      'caveats': [],
    },
    'verification': {'spotChecks': 3, 'passed': 3, 'verified': true},
    'disclaimer': 'An internal indicator, not advice.',
  },
  'score': 72,
  'band': 'normal',
  'cached': false,
  'older': false,
  'checkedAt': _start,
  'depth': 'basic',
  'requestedDepth': 'basic',
  'price': 20,
  'charged': !chargePending,
  'free': false,
  'chargePending': chargePending,
  'verified': true,
  'share': null,
  'disclaimer': 'An internal indicator, not advice.',
};

/// A TronGrid that knows one account and nothing else, and every URL it was
/// asked for.
class _TronGrid {
  _TronGrid({this.ownerKeys = 1, this.status = 200});

  final int ownerKeys;
  int status;
  final List<String> urls = [];

  Future<({int status, Object? body})> fetch(String url) async {
    urls.add(url);
    if (status != 200) return (status: status, body: null);
    final u = Uri.parse(url);
    if (u.path == '/v1/accounts/$vecAddress') {
      return (
        status: 200,
        body: {
          'data': [
            {
              'balance': 1000,
              'create_time': 5,
              'owner_permission': {
                'threshold': 1,
                'keys': [
                  for (var i = 0; i < ownerKeys; i++)
                    {'address': vecAddress, 'weight': 1},
                ],
              },
            },
          ],
        },
      );
    }
    return (
      status: 200,
      body: {'data': <Object>[], 'meta': <String, Object>{}},
    );
  }
}

/// A clock the reader's pacing advances by sleeping.
class _Clock {
  int now = _start;
  int call() => now;
  Future<void> sleep(Duration d) async => now += d.inMilliseconds;
}

String _quotePath(String query) =>
    '/api/check/quote?$query&identity=$vecIdentity';

void main() {
  setUp(() => walletCheckRetryDelay = Duration.zero);

  CheckWalletOptions options(
    _TronGrid grid,
    _Clock clock, {
    String? depth,
    int? maxPrice,
    String? ref,
    WalletCheckCancellation? cancellation,
  }) => CheckWalletOptions(
    address: vecAddress,
    depth: depth,
    maxPrice: maxPrice,
    ref: ref,
    cancellation: cancellation,
    fetch: grid.fetch,
    now: clock.call,
    sleep: clock.sleep,
  );

  test(
    'quote, read the chain, sign the Plans hold, POST /api/check, the result',
    () async {
      final rec = Recorder({
        _quotePath('depth=basic'): jsonEncode(_quote()),
        '/api/check': jsonEncode(_result()),
      });
      final grid = _TronGrid();
      final result = await vectorClient(
        rec,
      ).checkWallet(options(grid, _Clock()));
      expect(result.id, _checkId);
      expect(result.score, 72);
      expect(result.ref, _quote()['ref']);

      expect(rec.requests.map((r) => '${r.verb} ${r.path}'), [
        'GET ${_quotePath('depth=basic')}',
        'POST /',
        'POST /api/check',
      ]);
      // The hold: Varnir.Plans holdService, exactly what runHoldService reads.
      final hold = jsonDecode(rec.requests[1].body) as Map;
      final tx = hold[r'$tx'] as Map;
      expect(tx[r'$contract'], '$vecPlansContract@1');
      expect(tx[r'$entry'], 'holdService');
      expect(tx[r'$i'], {
        'owner': {
          r'$stream': vecIdentity,
          'service': 'check',
          'priceKeys': ['check.basic'],
          'credits': 20,
          'ref': _quote()['ref'],
          'notAfter': _notAfter,
        },
      });
      expect(tx[r'$o'], <String, Object>{});
      expect(tx[r'$r'], {'config': vecPlansConfig});
      expect((hold[r'$sigs'] as Map).keys, [vecIdentity]);

      final run = jsonDecode(rec.requests[2].body) as Map;
      expect(run.keys, ['owner', 'depth', 'ref', 'upload']);
      expect(run['owner'], vecIdentity);
      final upload = run['upload'] as Map;
      expect(upload['address'], vecAddress);
      expect(upload['depth'], 'basic');
      expect((upload['account'] as Map)['balance_sun'], '1000');
      expect(upload['partial'], isFalse);
      expect(
        rec.requests[2].headers,
        containsAll([
          'content-type',
          'x-varnir-api-key',
          'x-varnir-signature',
          'x-varnir-timestamp',
        ]),
      );
      // Account, transfers, the newest before the window, native txs.
      expect(grid.urls, hasLength(4));
    },
  );

  test('maxPrice refuses before the chain is read or anything held', () async {
    final rec = Recorder({_quotePath('depth=basic'): jsonEncode(_quote())});
    final grid = _TronGrid();
    await expectLater(
      vectorClient(rec).checkWallet(options(grid, _Clock(), maxPrice: 5)),
      throwsA(
        isA<PriceTooHighError>()
            .having((e) => e.price, 'price', 20)
            .having((e) => e.code, 'code', VarnirErrorCode.priceTooHigh),
      ),
    );
    expect(grid.urls, isEmpty);
    expect(rec.requests, hasLength(1));
  });

  test('a free check places no hold', () async {
    final rec = Recorder({
      _quotePath('depth=basic'): jsonEncode(_quote(free: true)),
      '/api/check': jsonEncode(_result()),
    });
    await vectorClient(rec).checkWallet(options(_TronGrid(), _Clock()));
    expect(rec.requests.map((r) => r.path), [
      _quotePath('depth=basic'),
      '/api/check',
    ]);
  });

  test(
    'a retry with its ref posts first, and holds only when the backend says hold_missing',
    () async {
      final rec = Recorder({_quotePath('depth=basic'): jsonEncode(_quote())});
      var checks = 0;
      rec.intercept = (request) async {
        if (request.url.path != '/api/check') return null;
        rec.requests.add(
          Captured('POST', 'api', '/api/check', request.body, const []),
        );
        checks++;
        return checks == 1
            ? http.Response('{"error":"hold_missing"}', 409)
            : http.Response(jsonEncode(_result()), 200);
      };
      final result = await vectorClient(rec).checkWallet(
        options(_TronGrid(), _Clock(), ref: _quote()['ref'] as String),
      );
      expect(result.ref, _quote()['ref']);
      expect(rec.requests.map((r) => '${r.verb} ${r.path}'), [
        'GET ${_quotePath('depth=basic')}',
        'POST /api/check',
        'POST /',
        'POST /api/check',
      ]);
    },
  );

  test(
    'a hold the backend still cannot see is retried 3 times, then refused',
    () async {
      final rec = Recorder({
        _quotePath('depth=basic'): jsonEncode(_quote()),
        '/api/check': '{"error":"hold_missing"}',
      });
      rec.intercept = (request) async {
        if (request.url.path != '/api/check') return null;
        rec.requests.add(Captured('POST', 'api', '/api/check', '', const []));
        return http.Response('{"error":"hold_missing"}', 409);
      };
      await expectLater(
        vectorClient(rec).checkWallet(options(_TronGrid(), _Clock())),
        throwsA(
          isA<HoldRejectedError>()
              .having((e) => e.retry, 'retry', WalletCheckRetry.sameRef)
              .having((e) => e.ref, 'ref', _quote()['ref']),
        ),
      );
      expect(rec.requests.where((r) => r.path == '/api/check'), hasLength(4));
      expect(rec.requests.where((r) => r.path == '/'), hasLength(1));
    },
  );

  test('a 202 is CHARGE_PENDING, carrying the result', () async {
    final rec = Recorder({_quotePath('depth=basic'): jsonEncode(_quote())});
    rec.intercept = (request) async => request.url.path == '/api/check'
        ? http.Response(jsonEncode(_result(chargePending: true)), 202)
        : null;
    await expectLater(
      vectorClient(rec).checkWallet(options(_TronGrid(), _Clock())),
      throwsA(
        isA<ChargePendingError>()
            .having((e) => e.id, 'id', _checkId)
            .having((e) => e.status, 'status', 202)
            .having((e) => e.retryable, 'retryable', isTrue),
      ),
    );
  });

  test(
    'TronGrid rate-limiting moves this and every later read to the signed proxy',
    () async {
      final rec = Recorder({
        _quotePath('depth=basic'): jsonEncode(_quote()),
        '/api/check': jsonEncode(_result()),
        '/api/check/chain/v1/accounts/$vecAddress?identity=$vecIdentity':
            jsonEncode({
              'data': [
                {'balance': 7},
              ],
            }),
        '/api/check/chain/v1/accounts/$vecAddress/':
            '{"data":[],"meta":{"links":{"next":"https://api.test/api/check/chain/v1/accounts/$vecAddress/transactions/trc20?fingerprint=X&identity=$vecIdentity"}}}',
      });
      final grid = _TronGrid(status: 429);
      await vectorClient(rec).checkWallet(options(grid, _Clock()));
      expect(grid.urls, hasLength(1), reason: 'TronGrid is asked once');
      final proxied = [
        for (final r in rec.requests)
          if (r.path.startsWith('/api/check/chain/')) r,
      ];
      expect(
        proxied.first.path,
        '/api/check/chain/v1/accounts/$vecAddress?identity=$vecIdentity',
      );
      expect(
        proxied[1].path,
        startsWith(
          '/api/check/chain/v1/accounts/$vecAddress/transactions/trc20?limit=200&contract_address=',
        ),
      );
      expect(proxied[1].path, endsWith('&identity=$vecIdentity'));
      // The next-page link was rewritten back to TronGrid, so it was followed
      // (through the proxy again), without the proxy's own parameters twice.
      expect(
        proxied.map((r) => r.path),
        contains(
          '/api/check/chain/v1/accounts/$vecAddress/transactions/trc20?fingerprint=X&identity=$vecIdentity',
        ),
      );
      for (final r in proxied) {
        expect(r.headers, contains('x-varnir-signature'));
        expect(r.headerValues['x-varnir-api-key'], vectorClient(rec).publicKey);
      }
    },
  );

  test(
    'a Deep dive is re-quoted at the size and signers the read found',
    () async {
      final rec = Recorder({
        _quotePath('depth=deep&size=small&multisig=0&premium=0'): jsonEncode(
          _quote(depth: 'deep'),
        ),
        _quotePath('depth=deep&size=small&multisig=1&premium=0'): jsonEncode(
          _quote(depth: 'deep', multisig: true, price: 30),
        ),
        '/api/check': jsonEncode(_result()),
      });
      // The report answers depth basic; keep the result self-consistent.
      await expectLater(
        vectorClient(rec).checkWallet(
          options(_TronGrid(ownerKeys: 2), _Clock(), depth: 'deep'),
        ),
        completes,
      );
      final quotes = [
        for (final r in rec.requests)
          if (r.path.startsWith('/api/check/quote')) r.path,
      ];
      expect(quotes, [
        _quotePath('depth=deep&size=small&multisig=0&premium=0'),
        _quotePath('depth=deep&size=small&multisig=1&premium=0'),
      ]);
      final hold = jsonDecode(
        rec.requests.firstWhere((r) => r.path == '/').body,
      );
      expect(hold[r'$tx'][r'$i']['owner']['credits'], 30);
    },
  );

  test('cancelled before it starts, nothing is sent', () async {
    final rec = Recorder();
    final cancel = WalletCheckCancellation()..cancel();
    await expectLater(
      vectorClient(
        rec,
      ).checkWallet(options(_TronGrid(), _Clock(), cancellation: cancel)),
      throwsA(isA<WalletCheckCancelled>()),
    );
    expect(rec.requests, isEmpty);
  });

  test('cancelled during the read, the error carries no ref yet', () async {
    final rec = Recorder({_quotePath('depth=basic'): jsonEncode(_quote())});
    final cancel = WalletCheckCancellation();
    final grid = _TronGrid();
    await expectLater(
      vectorClient(rec).checkWallet(
        CheckWalletOptions(
          address: vecAddress,
          cancellation: cancel,
          fetch: (url) {
            cancel.cancel();
            return grid.fetch(url);
          },
          now: _Clock().call,
          sleep: (_) async {},
        ),
      ),
      throwsA(isA<WalletCheckCancelled>().having((e) => e.ref, 'ref', isNull)),
    );
    expect(rec.requests.where((r) => r.path == '/'), isEmpty);
  });

  test(
    'without Plans ids checks are CHECK_NOT_ENABLED, before anything is sent',
    () async {
      final rec = Recorder();
      final c = VarnirClient(
        VarnirClientOptions(
          identity: vecIdentity,
          privateKey: vecPrivateKey,
          gateways: const [vecGateway],
          apiBaseUrl: vecApiBase,
          httpClient: rec.client,
        ),
      );
      await expectLater(
        c.checkWallet(const CheckWalletOptions(address: vecAddress)),
        throwsA(isA<WalletCheckNotEnabledError>()),
      );
      expect(rec.requests, isEmpty);
    },
  );

  test('bad options are VALIDATION, before anything is sent', () async {
    final rec = Recorder();
    final c = vectorClient(rec);
    for (final o in [
      const CheckWalletOptions(address: '0xabc'),
      const CheckWalletOptions(address: vecAddress, chain: 'eth'),
      const CheckWalletOptions(address: vecAddress, maxPrice: 0),
      const CheckWalletOptions(address: vecAddress, premium: true),
      const CheckWalletOptions(address: vecAddress, ref: 'nope'),
      CheckWalletOptions(address: vecAddress, depth: 'deep', ref: _ref('bs00')),
    ]) {
      await expectLater(
        c.checkWallet(o),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.code,
            'code',
            VarnirErrorCode.validation,
          ),
        ),
      );
    }
    expect(rec.requests, isEmpty);
  });

  test('tronHexToBase58 round-trips a TRON address', () {
    expect(isTronAddress(vecAddress), isTrue);
    // 41 + the 20-byte account of vecAddress.
    final payload = base58checkDecode(vecAddress);
    final hex = payload.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    expect(tronHexToBase58(hex), vecAddress);
  });
}
