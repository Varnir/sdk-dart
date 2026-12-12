// The RESULT vectors (results.json), generated FROM the TypeScript reference
// by generate-results.ts.
//
// requests.json pins what a method SENDS, but its recorder refuses every
// request, so no return value is ever seen there. This is the other half:
// per case, every GET is answered from a scripted queue (the next answer, the
// last one repeating; no entry is a dead gateway), every ledger submit from a
// scripted list (past the end is a dead node), and the method's result or
// error is compared - together with EVERY request it made, in order and NOT
// deduplicated, so a failover walk shows as one request per gateway.
//
// Error messages need not match byte for byte; the code and the wallet-check
// guidance (retry, serverCode, status, retryAfterMs, reasons) must.
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/src/client.dart'
    show createdStreamRetryDelays, withdrawalSpeedRetryDelay;
import 'package:varnir/varnir.dart';

import 'support.dart';

// The reference's testnet config has four gateways; a read nobody answers is
// tried on each of them.
const _gateways = [
  'https://gate1.test',
  'https://gate2.test',
  'https://gate3.test',
  'https://gate4.test',
];

Object? _normalise(Object? value, [String key = '']) {
  if (key == r'$sigs' && value is Map) {
    return {for (final k in value.keys) k: '{sig}'};
  }
  if (key == r'$expire') return '{expire}';
  if (value is List) return [for (final v in value) _normalise(v)];
  if (value is Map) {
    return {
      for (final e in value.entries)
        e.key as String: _normalise(e.value, e.key as String),
    };
  }
  return value;
}

class _Harness {
  _Harness(Map<String, dynamic> c, this.substitute, this.restore) {
    // The answers carry the identity placeholders too: put the real ones
    // back, as the generator wrote them before substituting.
    Object? real(Object? json) => jsonDecode(restore(jsonEncode(json)));
    final reads = (real(c['reads'] ?? const {}) as Map).cast<String, dynamic>();
    for (final e in reads.entries) {
      queues[e.key] = [
        for (final a in e.value as List) (a as Map).cast<String, dynamic>(),
      ];
    }
    ledger.addAll(real(c['ledger'] ?? const []) as List);
    final posts = (real(c['posts'] ?? const {}) as Map).cast<String, dynamic>();
    for (final e in posts.entries) {
      postAnswers[e.key] = (e.value as Map).cast<String, dynamic>();
    }
  }

  final String Function(String) substitute;
  final String Function(String) restore;
  final Map<String, List<Map<String, dynamic>>> queues = {};
  final List<Object?> ledger = [];
  final Map<String, Map<String, dynamic>> postAnswers = {};
  final List<Map<String, Object?>> requests = [];

  http.Response _reply(Map<String, dynamic> a) {
    final status = a['status'] as int;
    final headers = (a['headers'] as Map? ?? const {}).cast<String, String>();
    if (a.containsKey('text')) {
      return http.Response.bytes(utf8.encode(a['text'] as String), status);
    }
    return http.Response.bytes(
      utf8.encode(jsonEncode(a['body'])),
      status,
      headers: {'content-type': 'application/json', ...headers},
    );
  }

  late final http.Client client = MockClient((request) async {
    var path = request.url.path.isEmpty ? '/' : request.url.path;
    if (request.url.hasQuery) path += '?${request.url.query}';
    final body = utf8.decode(request.bodyBytes);
    final isLedger = request.method == 'POST' && body.contains(r'$tx');
    Object? recordedBody;
    if (body.isNotEmpty) {
      final text = substitute(body);
      try {
        recordedBody = _normalise(jsonDecode(text));
      } on FormatException {
        recordedBody = text;
      }
    }
    requests.add({
      'verb': request.method,
      'base': path.startsWith('/api/')
          ? 'api'
          : isLedger
          ? 'ledger'
          : 'gateway',
      'path': substitute(path),
      'body': ?recordedBody,
    });
    if (isLedger) {
      if (ledger.isEmpty) {
        throw http.ClientException('scripted dead node', request.url);
      }
      return _reply({'status': 200, 'body': ledger.removeAt(0)});
    }
    if (request.method == 'POST' && postAnswers.containsKey(request.url.path)) {
      return _reply(postAnswers[request.url.path]!);
    }
    final queue = queues[path];
    if (queue == null || queue.isEmpty) {
      throw http.ClientException('scripted dead gateway', request.url);
    }
    return _reply(queue.length > 1 ? queue.removeAt(0) : queue.first);
  });
}

Map<String, Object?> _sendJson(SendResult r) => {
  'umid': r.umid,
  'settledOn': ?r.settledOn,
  'speed': ?r.speed?.name,
  if (r.hold != null) 'hold': r.hold!.toJson(),
};

void main() {
  final v = loadVectors('results.json');
  final identityPlaceholder = v['identityPlaceholder'] as String;
  final otherPlaceholder = v['otherIdentityPlaceholder'] as String;
  final privateKey = v['privateKey'] as String;
  final tenantsContract = v['tenantsContract'] as String;
  final cases = (v['cases'] as List).cast<Map<String, dynamic>>();
  if (cases.isEmpty) {
    throw StateError(
      'result vectors loaded but empty - a suite checking zero cases is worse than none',
    );
  }

  String substitute(String s) => s
      .replaceAll(vecIdentity, identityPlaceholder)
      .replaceAll(vecOther, otherPlaceholder);
  String restore(String s) => s
      .replaceAll(identityPlaceholder, vecIdentity)
      .replaceAll(otherPlaceholder, vecOther);
  Object? restoreJson(Object? value) => jsonDecode(restore(jsonEncode(value)));

  setUp(() {
    createdStreamRetryDelays = const [
      Duration.zero,
      Duration.zero,
      Duration.zero,
      Duration.zero,
      Duration.zero,
    ];
    withdrawalSpeedRetryDelay = Duration.zero;
  });

  VarnirClient client(_Harness h, String kind) => VarnirClient(
    VarnirClientOptions(
      identity: vecIdentity,
      privateKey: privateKey,
      gateways: _gateways,
      ledgerNodes: vecLedgerNodes,
      apiBaseUrl: vecApiBase,
      transferContract: vecTransferContract,
      keysContract: vecKeysContract,
      swapContract: vecSwapContract,
      recoveryContract: vecRecoveryContract,
      plansContract: vecPlansContract,
      plansConfig: vecPlansConfig,
      tenantsContract: kind == 'tenants' ? tenantsContract : null,
      tokenRegistryStream: vecRegistryStream,
      httpClient: h.client,
    ),
  );

  Future<Object?> call(
    VarnirClient c,
    String method,
    List<Object?> args,
  ) async {
    Map<String, dynamic> opt(int i) => args.length > i && args[i] is Map
        ? (args[i] as Map).cast<String, dynamic>()
        : <String, dynamic>{};
    switch (method) {
      case 'getBalances':
        return [for (final b in await c.getBalances()) b.toJson()];
      case 'transferOnLedger':
        final o = opt(0);
        return _sendJson(
          await c.transferOnLedger(
            chain: o['chain'] as String,
            to: o['to'] as String,
            amount: o['amount'] as String,
          ),
        );
      case 'send':
        final o = opt(0);
        return _sendJson(
          await c.send(
            chain: o['chain'] as String,
            to: o['to'] as String,
            amount: o['amount'] as String,
          ),
        );
      case 'getTransferHold':
        return (await c.getTransferHold(args[0] as String))?.toJson();
      case 'getWithdrawalHoldSetting':
        return (await c.getWithdrawalHoldSetting()).toJson();
      case 'speedUpTransfer':
        final r = await c.speedUpTransfer(args[0] as String, args[1] as String);
        return {
          'umid': r.umid,
          'released': r.released,
          'attemptsLeft': r.attemptsLeft,
        };
      case 'cancelHeldTransfer':
        return {'umid': await c.cancelHeldTransfer(args[0] as String)};
      case 'setWithdrawalHold':
        final r = await c.setWithdrawalHold(args[0] as bool);
        return {'umid': r.umid, 'effectiveAt': r.effectiveAt};
      case 'learnKnownAddresses':
        final r = await c.learnKnownAddresses(
          (args[0] as List).cast<String>(),
          ledgerTransferUmids:
              (opt(1)['ledgerTransferUmids'] as List?)?.cast<String>() ??
              const [],
        );
        return {'umid': r.umid, 'umids': r.umids, 'added': r.added};
      case 'waitForTransfer':
        final t = args[0];
        final interval = Duration(
          milliseconds: (opt(1)['intervalMs'] as num? ?? 2000).toInt(),
        );
        return t is String
            ? await c.waitForTransfer(t, interval: interval)
            : await c.waitForTransfer(
                (t as Map)['umid'] as String,
                hold: TransferHold.fromJson(t['hold']),
                interval: interval,
              );
      case 'quoteWalletCheck':
        return (await c.quoteWalletCheck()).toJson();
      case 'listWalletChecks':
        return (await c.listWalletChecks(
          limit: (opt(0)['limit'] as num? ?? 20).toInt(),
        )).toJson();
      case 'getWalletCheck':
        return (await c.getWalletCheck(args[0] as String))?.toJson();
      case 'shareWalletCheck':
        return (await c.shareWalletCheck(args[0] as String)).toJson();
      case 'revokeWalletCheckShare':
        await c.revokeWalletCheckShare(args[0] as String);
        return null;
      case 'leaveTenant':
        final r = await c.leaveTenant(tenantId: opt(0)['tenantId'] as String?);
        return {'umid': r.umid, 'alreadyLeft': r.alreadyLeft};
    }
    throw StateError(
      'results.json case for "$method", which nothing here drives',
    );
  }

  for (final c in cases) {
    test(c['name'], () async {
      final h = _Harness(c, substitute, restore);
      final args = (restoreJson(c['args']) as List).cast<Object?>();
      Object? result;
      Object? error;
      try {
        result = await call(
          client(h, c['client'] as String? ?? 'default'),
          c['method'] as String,
          args,
        );
      } catch (e) {
        error = e;
      }

      final want = (c['requests'] as List).cast<Map<String, dynamic>>();
      expect(
        [for (final r in h.requests) '${r['verb']} ${r['base']} ${r['path']}'],
        [for (final w in want) '${w['verb']} ${w['base']} ${w['path']}'],
        reason: 'the requests issued (count included) differ from the vector',
      );
      for (var i = 0; i < want.length; i++) {
        expect(
          jsonEncode(h.requests[i]['body']),
          jsonEncode(want[i]['body']),
          reason: 'request $i body - field order is the signed message',
        );
      }

      if (c.containsKey('error')) {
        final w = (c['error'] as Map).cast<String, dynamic>();
        expect(
          error,
          isA<VarnirError>(),
          reason: 'expected ${w['code']}, got ${error ?? 'result $result'}',
        );
        final e = error as VarnirError;
        expect(e.code.wire, w['code'], reason: e.message);
        final name = w['name'] as String;
        if (name != 'VarnirError') {
          expect(e.runtimeType.toString(), name);
        }
        if (e is WalletCheckError) {
          expect(e.retry, w['retry']);
          expect(e.serverCode, w['serverCode']);
          expect(e.status, w['status']);
          expect(e.retryAfterMs, w['retryAfterMs']);
          if (e is UploadRejectedError) expect(e.reasons, w['reasons'] ?? []);
        } else {
          for (final k in ['retry', 'serverCode', 'status', 'retryAfterMs']) {
            expect(
              w.containsKey(k),
              isFalse,
              reason: 'a plain error has no $k',
            );
          }
        }
        if (e.code == VarnirErrorCode.withdrawalHeld) {
          expect(e.holdId, isNotNull, reason: 'WITHDRAWAL_HELD names its hold');
        }
      } else {
        if (error != null) {
          fail('expected a result, got $error');
        }
        expect(
          jsonDecode(substitute(jsonEncode(result))),
          c['result'],
          reason: 'the result differs from the reference',
        );
      }
    });
  }
}
