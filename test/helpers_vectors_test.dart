// The deterministic helpers' sections of core.json (SDK parity wave 1, G6):
// signed messages, lookalikes, payout status, plan limits, Advanced
// availability, the markets-access text, membership masters, order approval,
// recovery ids and the withdrawal-hold parsers - each generated FROM the
// TypeScript reference.
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

void main() {
  final v = loadVectors('core.json');
  List<Map<String, dynamic>> cases(Object? list, String key) {
    final out = (list as List).cast<Map<String, dynamic>>();
    expect(out, isNotEmpty, reason: '$key has no cases');
    return out;
  }

  group('signedMessages', () {
    final s = v['signedMessages'] as Map<String, dynamic>;
    test('prefix and size limit', () {
      expect(signedMessagePrefix, s['prefix']);
      expect(maxSignedMessageBytes, s['maxBytes']);
    });
    test('sign: byte-identical secp256k1 signatures over the same text', () {
      for (final c in cases(s['sign'], 'signedMessages.sign')) {
        final message = c['message'] as String;
        expect(signedMessageText(message), c['text']);
        expect(
          signMessage(message, s['privateKey'] as String),
          c['signature'],
          reason: message,
        );
        expect(
          verifyMessage(
            message,
            c['signature'] as String,
            s['publicKey'] as String,
          ),
          isTrue,
        );
      }
    });
    test('refuse', () {
      for (final c in cases(s['refuse'], 'signedMessages.refuse')) {
        final message = c['message'] as String;
        expect(signedMessageProblem(message), c['problem']);
        expect(
          () => signMessage(message, s['privateKey'] as String),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.code,
              'code',
              VarnirErrorCode.validation,
            ),
          ),
        );
      }
    });
    test('verify', () {
      for (final c in cases(s['verify'], 'signedMessages.verify')) {
        expect(
          verifyMessage(
            c['message'] as String,
            c['signature'] as String,
            c['publicKey'] as String,
          ),
          c['expected'],
          reason: '$c',
        );
      }
    });
    // Post-quantum signatures are hedged, so they are checked by
    // sign-then-verify, never byte-compared (sdk-maintenance.md).
    test('ML-DSA-65 signs and verifies; another message does not verify', () {
      final key = generateKey(VarnirKeyType.mlDsa65);
      final sig = signMessage('I control this wallet.', key.privateKey);
      expect(
        verifyMessage('I control this wallet.', sig, key.publicKey),
        isTrue,
      );
      expect(
        verifyMessage('I control that wallet.', sig, key.publicKey),
        isFalse,
      );
    });
  });

  test('findLookalike', () {
    for (final c in cases(v['findLookalike'], 'findLookalike')) {
      expect(
        findLookalike(
          c['network'] as String,
          c['candidate'] as String,
          (c['trusted'] as List).cast<String>(),
        )?.toJson(),
        c['expected'],
        reason: c['name'] as String,
      );
    }
  });

  test('payoutStatus', () {
    for (final c in cases(v['payoutStatus'], 'payoutStatus')) {
      final input = c['input'] as Map;
      expect(
        payoutStatus(
          status: input['status'] as String,
          outcome: input['outcome'] as String?,
          kind: input['kind'] as String?,
          hold: input['hold'] as String?,
          refundAt: input['refundAt'] as String?,
        ).toJson(),
        c['expected'],
        reason: '$input',
      );
    }
  });

  test('parsePlanLimit', () {
    for (final c in cases(v['parsePlanLimit'], 'parsePlanLimit')) {
      expect(parsePlanLimit(c['body'])?.toJson(), c['expected'], reason: '$c');
    }
  });

  test('advancedOfferedOn', () {
    for (final c in cases(v['advancedOfferedOn'], 'advancedOfferedOn')) {
      expect(
        advancedOfferedOn(c['network'] as String, c['environment'] as String),
        c['expected'],
        reason: '$c',
      );
    }
  });

  test('marketsAccessMessage', () {
    for (final c in cases(v['marketsAccessMessage'], 'marketsAccessMessage')) {
      final f = c['fields'] as Map;
      expect(
        marketsAccessMessage(
          operator: f['operator'] as String,
          tenant: f['tenant'] as String,
          identity: f['identity'] as String,
          nonce: f['nonce'] as String,
          at: f['at'] as int,
          leave: c['action'] == 'leave',
        ),
        c['expected'],
      );
    }
  });

  test('membershipMasterOf', () {
    for (final c in cases(v['membershipMasterOf'], 'membershipMasterOf')) {
      expect(membershipMasterOf(c['tm']), c['expected'], reason: '$c');
    }
  });

  test('orderNeedsApproval', () {
    for (final c in cases(v['orderNeedsApproval'], 'orderNeedsApproval')) {
      final key = c['key'] as Map;
      expect(
        orderNeedsApproval(
          c['state'] as Map?,
          key['stake'] as int,
          key['policy'] as Map?,
          c['give'] as Map,
        ),
        c['expected'],
        reason: c['name'] as String,
      );
    }
  });

  test('recoveryIds', () {
    for (final c in cases(v['recoveryIds'], 'recoveryIds')) {
      final ids = VarnirClient.recoveryIds(c['publicKey'] as String);
      expect(ids.recordId, c['recordId'], reason: c['publicKey'] as String);
      expect(ids.newIdentity, c['newIdentity']);
    }
  });

  group('withdrawalHold', () {
    final w = v['withdrawalHold'] as Map<String, dynamic>;
    final now = DateTime.parse(w['now'] as String);
    test('constants', () {
      final k = w['constants'] as Map;
      expect(holdMs, k['holdMs']);
      expect(holdDisableDelayMs, k['disableDelayMs']);
      expect(holdMaxAttempts, k['maxAttempts']);
      expect(holdCodePattern.pattern, k['codePattern']);
    });
    test('keys and networks', () {
      for (final c in cases(w['withdrawalHoldKey'], 'withdrawalHoldKey')) {
        expect(
          withdrawalHoldKey(c['network'] as String, c['address'] as String),
          c['expected'],
        );
      }
      for (final c in cases(w['ledgerHoldKey'], 'ledgerHoldKey')) {
        expect(ledgerHoldKey(c['identity'] as String), c['expected']);
      }
      for (final c in cases(w['holdKeyNetwork'], 'holdKeyNetwork')) {
        expect(holdKeyNetwork(c['network'] as String), c['expected']);
      }
    });
    test('codes', () {
      for (final c in cases(w['code'], 'code')) {
        expect(normaliseHoldCode(c['code'] as String), c['normalised']);
        expect(isPlausibleHoldCode(c['code'] as String), c['plausible']);
      }
    });
    test('holdKindOfDoc', () {
      for (final c in cases(w['holdKindOfDoc'], 'holdKindOfDoc')) {
        expect(holdKindOfDoc(c['doc'] as Map), c['expected']);
      }
    });
    test('parseTransferHold', () {
      for (final c in cases(w['parseTransferHold'], 'parseTransferHold')) {
        final fallback = c['fallback'] as Map;
        expect(
          parseTransferHold(
            c['raw'],
            id: fallback['id'] as String?,
            kind: fallback['kind'] as String?,
            now: now,
          )?.toJson(),
          c['expected'],
          reason: c['name'] as String,
        );
      }
    });
    test('holdFromResponses', () {
      for (final c in cases(w['holdFromResponses'], 'holdFromResponses')) {
        expect(
          holdFromResponses(
            c['responses'],
            c['kind'] as String,
            now: now,
          )?.toJson(),
          c['expected'],
          reason: c['name'] as String,
        );
      }
    });
    test('readWithdrawalHoldSetting', () {
      for (final c in cases(
        w['readWithdrawalHoldSetting'],
        'readWithdrawalHoldSetting',
      )) {
        expect(
          readWithdrawalHoldSetting(c['stream'], now: now).toJson(),
          c['expected'],
          reason: c['name'] as String,
        );
      }
    });
  });
}
