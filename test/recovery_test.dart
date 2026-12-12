// Social recovery with guardian identities (Varnir.Recovery, identity-v1).
//
// test/vectors/recovery-guardian.json is THE shared recovery vector file, read
// by all eight ports. It is generated FROM @varnir/chain-client by
// generate-recovery-guardian.ts
// (cross-checked there against the live drill,
// Varnir's live testnet recovery drill) and copied in by
// copy-vectors.sh (format: README-recovery.md beside it). Every builder and
// every posted body is compared as the exact JSON string, signatures
// included: field order is the signed bytes.
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/src/client.dart' show recoveryNowMs;
import 'package:varnir/varnir.dart';

import 'support.dart';

List<Map<String, dynamic>> _cases(Object? v) =>
    (v as List).cast<Map<String, dynamic>>();

Map<String, dynamic>? _m(Object? v) =>
    v == null ? null : (v as Map).cast<String, dynamic>();

List<String> _strings(Object? v) => (v as List).cast<String>();

String _canon(Object? v) => al.canonicalJson(v);

/// Cases a typed port cannot express (README-recovery.md): a fractional
/// number where the port's type is an integer.
const _untyped = {'setup-threshold-fraction', 'bond-fraction'};

void main() {
  final v = loadVectors('recovery-guardian.json');
  final ctx = _m(v['context'])!;
  final constants = _m(v['constants'])!;

  test('every group is present with its exact count', () {
    expect(
      {
        for (final e in v.entries)
          if (e.value is List) e.key: (e.value as List).length,
      },
      {
        'refusalTable': 40,
        'builds': 19,
        'buildErrors': 22,
        'configs': 24,
        'refusals': 67,
        'flows': 71,
      },
    );
  });

  test('constants', () {
    expect(constants['scheme'], recoveryScheme);
    expect(constants['domains'], {
      'approve': RecoveryDomains.approve,
      'withdraw': RecoveryDomains.withdraw,
      'acknowledge': RecoveryDomains.acknowledge,
      'bond': RecoveryDomains.bond,
    });
    expect(
      [
        constants['minGuardians'],
        constants['maxGuardians'],
        constants['minThreshold'],
        constants['statementWindowMs'],
        constants['statementTtlMs'],
        constants['bondHoldMs'],
        constants['waitMs'],
        constants['bondRefundPercent'],
        constants['bondMinCredits'],
        constants['bondMaxCredits'],
      ],
      [
        recoveryMinGuardians,
        recoveryMaxGuardians,
        recoveryMinThreshold,
        recoveryStatementWindowMs,
        recoveryStatementTtlMs,
        recoveryBondHoldMs,
        recoveryWaitMs,
        recoveryBondRefundPercent,
        recoveryBondMinCredits,
        recoveryBondMaxCredits,
      ],
    );
  });

  test('the refusal table is the reference table, in order', () {
    expect([
      for (final k in recoveryRefusals)
        {'kind': k.kind, 'match': k.match, 'reason': k.reason},
    ], v['refusalTable']);
  });

  group('helpers', () {
    final h = _m(v['helpers'])!;
    test('sha256', () {
      for (final c in _cases(h['sha256'])) {
        expect(recoverySha256(c['input'] as String), c['expected']);
      }
    });
    test('carryKeysHash', () {
      for (final c in _cases(h['carryKeysHash'])) {
        expect(recoveryCarryKeysHash(_strings(c['carryKeys'])), c['expected']);
      }
    });
    test('epochOf', () {
      for (final c in _cases(h['epochOf'])) {
        expect(
          recoveryEpochOf(_m(c['record']), c['guardian'] as String),
          c['expected'],
          reason: c['name'] as String,
        );
      }
    });
    test('bondSplit', () {
      for (final c in _cases(h['bondSplit'])) {
        final s = recoveryBondSplit(c['credits'] as int);
        expect({'refund': s.refund, 'burnt': s.burnt}, c['expected']);
      }
    });
    test('recoveryIds', () {
      for (final c in _cases(h['recoveryIds'])) {
        final ids = VarnirClient.recoveryIds(c['publicKey'] as String);
        expect({
          'recordId': ids.recordId,
          'newIdentity': ids.newIdentity,
        }, c['expected']);
      }
    });
  });

  group('builds', () {
    for (final c in _cases(v['builds'])) {
      test(c['name'], () {
        final built = _build(c['builder'] as String, _m(c['args'])!);
        expect(_canon(built), c['json']);
      });
    }
  });

  group('buildErrors: refused before signing', () {
    for (final c in _cases(v['buildErrors'])) {
      if (_untyped.contains(c['name'])) continue;
      test(c['name'], () {
        expect(
          () => _build(c['builder'] as String, _m(c['args'])!),
          throwsA(
            isA<VarnirError>()
                .having((e) => e.code, 'code', VarnirErrorCode.validation)
                .having((e) => e.message, 'message', c['message']),
          ),
        );
      });
    }
  });

  group('configs', () {
    for (final c in _cases(v['configs'])) {
      test(c['name'], () {
        final config = _m(c['config']);
        final rc = config == null ? null : RecoveryConfig(config);
        final eff = effectiveRecoveryConfig(
          config == null ? null : RecoveryConfig(jsonDecode(jsonEncode(config)) as Map<String, dynamic>),
          c['now'] as int,
        );
        expect(eff?.toJson(), c['effective']);
        expect(isRecoveryConfigured(rc), c['configured']);
        expect(acknowledgedGuardians(rc), c['acknowledged']);
        expect(isRecoveryProtected(rc), c['protected']);
      });
    }
  });

  group('refusals', () {
    for (final c in _cases(v['refusals'])) {
      test(c['name'], () {
        final message = c['message'] as String;
        Object? view(RecoveryRefusal? r) =>
            r == null ? null : {'kind': r.kind, 'reason': r.reason};
        expect(view(recoveryRefusal(message)), c['expected']);
        expect(
          view(recoveryRefusal(VarnirError.rejection(message))),
          c['expected'],
        );
      });
    }
    test('anything else is not a refusal', () {
      expect(recoveryRefusal(null), isNull);
      expect(recoveryRefusal(42), isNull);
    });
  });

  group('flows', () {
    for (final f in _cases(v['flows'])) {
      test(f['name'], () => _flow(ctx, f));
    }
  });

  test('a recovery key is never onboarded by the client: identity must be '
      'left out of startRecovery', () async {
    final newKey = _m(ctx['newKey'])!;
    await expectLater(
      VarnirClient.startRecovery(
        VarnirClientOptions(
          identity: 'a' * 64,
          privateKey: newKey['privateKey'] as String,
          gateways: _strings(ctx['gateways']),
          recoveryContract: ctx['contract'] as String,
          ledgerNodes: _strings(ctx['nodes']),
        ),
        target: (_m(ctx['owner'])!)['identity'] as String,
        payer: (_m(ctx['payer'])!)['identity'] as String,
      ),
      throwsA(isA<VarnirError>()),
    );
  });

  test('no ledger nodes: VALIDATION before anything is signed', () async {
    final owner = _m(ctx['owner'])!;
    final c = VarnirClient(
      VarnirClientOptions(
        identity: owner['identity'] as String,
        privateKey: owner['privateKey'] as String,
        gateways: _strings(ctx['gateways']),
        recoveryContract: ctx['contract'] as String,
        httpClient: MockClient((r) async => fail('nothing may be sent: $r')),
      ),
    );
    await expectLater(
      c.disableRecovery(),
      throwsA(
        isA<VarnirError>().having(
          (e) => e.code,
          'code',
          VarnirErrorCode.validation,
        ),
      ),
    );
  });
}

/// The pure builder a vector names, given its named args.
Object? _build(String builder, Map<String, dynamic> a) {
  ({Json i, Json o}) io(({Json i, Json o}) x) => x;
  Map<String, Object?> pair(({Json i, Json o}) x) => {'i': x.i, 'o': x.o};
  switch (builder) {
    case 'setup':
      return recoverySetupInput(
        a['owner'] as String,
        guardians: _strings(a['guardians']),
        threshold: a['threshold'] as int,
      );
    case 'update':
      return recoveryUpdateInput(
        a['owner'] as String,
        guardians: a['guardians'] == null ? null : _strings(a['guardians']),
        threshold: a['threshold'] as int?,
        revert: a['revert'] == true,
      );
    case 'disable':
      return recoveryDisableInput(a['owner'] as String);
    case 'acknowledge':
      return pair(
        io(
          recoveryAcknowledgeInput(
            a['guardian'] as String,
            a['owner'] as String,
            a['configVersion'] as int,
            a['setupUmid'] as String,
          ),
        ),
      );
    case 'bond':
      return recoveryBondInput(
        a['payer'] as String,
        a['newPublicKey'] as String,
        a['target'] as String,
        a['credits'] as int,
        a['now'] as int,
      );
    case 'releaseBond':
      return recoveryReleaseBondInput(a['payer'] as String);
    case 'start':
      return pair(
        recoveryStartInput(
          a['newPublicKey'] as String,
          a['type'] as String,
          a['target'] as String,
          a['payer'] as String,
          a['carryKeys'] == null ? const [] : _strings(a['carryKeys']),
        ),
      );
    case 'approve':
      final r = recoveryApproveInput(
        guardian: a['guardian'] as String,
        record: a['record'] as String,
        newPublicKey: a['newPublicKey'] as String,
        target: a['target'] as String,
        carryKeys: a['carryKeys'] == null ? const [] : _strings(a['carryKeys']),
        epoch: a['epoch'] as int,
        now: a['now'] as int,
      );
      return {'i': r.i, 'o': r.o, 'body': r.body};
    case 'cancel':
      return pair(
        recoveryCancelInput(a['owner'] as String, a['record'] as String),
      );
    case 'finalize':
      return pair(
        recoveryFinalizeInput(a['record'] as String, a['target'] as String),
      );
    case 'expire':
      return pair(
        recoveryExpireInput(a['record'] as String, a['target'] as String),
      );
    case 'txBody':
      return recoveryTxBody(
        a['contract'] as String,
        a['namespace'] as String,
        a['entry'] as String,
        _m(a['i'])!,
        _m(a['o']),
        a['expire'] as int,
      );
  }
  throw StateError(
    'recovery-guardian.json names builder "$builder", which nothing '
    'here drives',
  );
}

/// One flow over faked ledger nodes (README-recovery.md, `flows[]`): a node
/// read answers `perNode[node]` when named, else `docs` (`"down"` = HTTP 500),
/// every other POST is a transaction, captured and answered `txReply`. A
/// gateway call fails the test.
Future<void> _flow(Map<String, dynamic> ctx, Map<String, dynamic> f) async {
  final perNode = _m(f['perNode'])!;
  final opts = _m(f['options'])!;
  final expected = _m(f['expected'])!;
  final gateways = _strings(ctx['gateways']);
  final posts = <Map<String, String>>[];
  final reads = <String>[];
  final client = MockClient((request) async {
    final url = request.url.toString();
    if (gateways.any(url.startsWith)) {
      fail('gateway call $url: recovery must go to the ledger nodes');
    }
    if (url.endsWith('/a/stream')) {
      final want = _strings(jsonDecode(request.body)[r'$streams']);
      for (final id in want) {
        if (!reads.contains(id)) reads.add(id);
      }
      final node = url.substring(0, url.length - '/a/stream'.length);
      final served = perNode.containsKey(node) ? perNode[node] : f['docs'];
      if (served == 'down') return http.Response('down', 500);
      return http.Response(
        jsonEncode([
          for (final d in served as List)
            if (want.contains((d as Map)['_id'])) d,
        ]),
        200,
      );
    }
    // The reference posts to `<node>/`; a bare node URL is the same request.
    posts.add({
      'node': request.url.path.isEmpty ? '$url/' : url,
      'body': request.body,
    });
    return http.Response(
      jsonEncode(ctx['txReply']),
      200,
      headers: {'content-type': 'application/json'},
    );
  });

  final who = f['client'] as String;
  final me = switch (who) {
    'static' => _m(ctx['newKey'])!,
    'session' => _m(ctx['session'])!,
    _ => _m(ctx[who])!,
  };
  final options = VarnirClientOptions(
    identity: who == 'static' ? null : me['identity'] as String,
    privateKey: me['privateKey'] as String,
    gateways: gateways,
    recoveryContract: opts['noRecoveryContract'] == true
        ? null
        : ctx['contract'] as String,
    namespace: ctx['namespace'] as String,
    ledgerNodes: _strings(opts['nodes'] ?? ctx['nodes']),
    allowSingleNodeRecoveryReads: opts['allowSingleNodeRecoveryReads'] == true,
    httpClient: client,
  );
  final a = _m(f['args'])!;

  final previous = recoveryNowMs;
  recoveryNowMs = () => ctx['now'] as int;
  Object? result;
  Object? error;
  try {
    if (f['method'] == 'startRecovery') {
      final r = await VarnirClient.startRecovery(
        options,
        target: a['target'] as String,
        payer: a['payer'] as String,
        carryKeys: a['carryKeys'] == null ? const [] : _strings(a['carryKeys']),
      );
      result = {
        'recordId': r.recordId,
        'newIdentity': r.newIdentity,
        'umid': r.umid,
        'clientIdentity': r.client.identity,
      };
    } else {
      final c = VarnirClient(options);
      result = switch (f['method']) {
        'setupRecovery' => await c.setupRecovery(
          guardians: _strings(a['guardians']),
          threshold: a['threshold'] as int,
        ),
        'updateRecovery' =>
          a['revert'] == true
              ? await c.updateRecovery(revert: true)
              : await c.updateRecovery(
                  guardians: _strings(a['guardians']),
                  threshold: a['threshold'] as int,
                ),
        'disableRecovery' => await c.disableRecovery(),
        'cancelRecovery' => await c.cancelRecovery(a['recordId'] as String),
        'acknowledgeGuardian' => await c.acknowledgeGuardian(
          a['owner'] as String,
          expected: a['expected'] == null
              ? null
              : (
                  version: (a['expected'] as Map)['version'] as int,
                  setupUmid: (a['expected'] as Map)['setupUmid'] as String,
                ),
        ),
        'getRecoveryBond' => await c.getRecoveryBond(),
        'bondRecovery' => await c.bondRecovery(
          newPublicKey: a['newPublicKey'] as String,
          target: a['target'] as String,
          credits: a['credits'] as int?,
        ),
        'releaseRecoveryBond' => await c.releaseRecoveryBond(),
        'getRecoveryConfig' => (await c.getRecoveryConfig(
          a['identity'] as String?,
        ))?.toJson(),
        'approveRecovery' => await c.approveRecovery(a['recordId'] as String),
        'finalizeRecovery' => await c.finalizeRecovery(),
        'expireRecovery' => await c.expireRecovery(),
        'getRecovery' => (await c.getRecovery(
          a['recordId'] as String?,
        ))?.toJson(),
        _ => throw StateError(
          'recovery-guardian.json flow "${f['method']}", which '
          'nothing here drives',
        ),
      };
    }
  } on VarnirError catch (e) {
    error = e;
  } finally {
    recoveryNowMs = previous;
  }

  expect(posts, [
    for (final s in _cases(expected['posts']))
      {'node': s['node'] as String, 'body': s['body'] as String},
  ], reason: 'the exact request bodies');
  expect(reads, _strings(expected['reads']), reason: 'the streams read');
  final want = _m(expected['error']);
  if (want != null) {
    expect(error, isA<VarnirError>(), reason: 'expected ${want['code']}');
    final e = error! as VarnirError;
    expect(e.code.wire, want['code']);
    expect(e.retryable, want['retryable']);
  } else {
    expect(error, isNull, reason: '$error');
    expect(result, expected['result']);
  }
}
