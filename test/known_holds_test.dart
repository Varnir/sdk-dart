// The known-holds memory stays bounded: a released hold is forgotten, a
// cancelled one kept (a repeat wait still rejects at once), entries a hold
// lifetime old are evicted on insert, and there is a hard cap, oldest first.
// Ported from the reference's withdrawal-hold.test.ts.
import 'dart:convert';

import 'package:test/test.dart';
import 'package:varnir/src/client.dart'
    show KnownHolds, knownHoldsCap, knownHoldsOf;
import 'package:varnir/varnir.dart';

import 'support.dart';

const _umid =
    'aa00000000000000000000000000000000000000000000000000000000000001';
const _presign =
    'bb00000000000000000000000000000000000000000000000000000000000002';

String _hex(int n) => n.toRadixString(16).padLeft(64, '0');

TransferHold _holdOf(String id) => TransferHold(
  id: id,
  until: '2099-01-01T00:00:00.000Z',
  state: TransferHoldState.held,
  kind: 'l1',
  attemptsLeft: 5,
);

void _setHoldState(Recorder rec, String state) {
  rec.responses['/console/stream/$_presign'] = jsonEncode({
    'toAddress': '0x1111111111111111111111111111111111111111',
    'hold': {
      'until': '2099-01-01T00:00:00.000Z',
      'state': state,
      'reason': 'new-address',
    },
  });
}

Future<Map<String, dynamic>> _wait(VarnirClient client) =>
    client.waitForTransfer(
      _umid,
      timeout: const Duration(milliseconds: 500),
      interval: const Duration(milliseconds: 5),
    );

final _isRejected = isA<VarnirError>().having(
  (e) => e.code,
  'code',
  VarnirErrorCode.contractRejected,
);

void main() {
  group('waitForTransfer and the known holds', () {
    test(
      'a cancelled entry is kept and still rejects; a released one is removed',
      () async {
        final rec = Recorder({'/receipt/$_umid': '{"success":true}'});
        final client = vectorClient(rec);
        final known = knownHoldsOf(client);
        known.remember(_umid, _holdOf(_presign));

        _setHoldState(rec, 'cancelled');
        await expectLater(_wait(client), throwsA(_isRejected));
        expect(
          rec.requests.any((r) => r.path.startsWith('/receipt/')),
          isFalse,
          reason: 'a cancelled hold is not polled',
        );
        expect(known.containsUmid(_umid), isTrue);
        await expectLater(_wait(client), throwsA(_isRejected));

        _setHoldState(rec, 'released');
        final receipt = await _wait(client);
        expect(receipt['success'], isTrue);
        expect(known.containsUmid(_umid), isFalse);
        expect(known.containsHold(_presign), isFalse);
      },
    );

    test('a released-early entry is removed', () async {
      final rec = Recorder({'/receipt/$_umid': '{"success":true}'});
      final client = vectorClient(rec);
      final known = knownHoldsOf(client)..remember(_umid, _holdOf(_presign));
      _setHoldState(rec, 'released-early');
      expect((await _wait(client))['success'], isTrue);
      expect(known.length, 0);
    });
  });

  group('KnownHolds', () {
    test('entries a hold lifetime old are evicted on insert', () {
      final known = KnownHolds();
      const t0 = 1000000000000;
      known.remember(_hex(1), _holdOf(_hex(101)), now: t0);
      known.remember(_hex(2), _holdOf(_hex(102)), now: t0 + 60000);
      // Exactly 24 h after the first.
      known.remember(_hex(3), _holdOf(_hex(103)), now: t0 + holdMs);
      expect(known.containsUmid(_hex(1)), isFalse);
      expect(known.containsHold(_hex(101)), isFalse);
      expect(known.containsUmid(_hex(2)), isTrue);
      expect(known.containsUmid(_hex(3)), isTrue);
      expect(known.length, 2);
    });

    test('capped oldest first; re-remembering moves to newest', () {
      final known = KnownHolds();
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 0; i < 1005; i++) {
        known.remember(_hex(i), _holdOf(_hex(10000 + i)), now: now + i);
      }
      expect(knownHoldsCap, 1000);
      expect(known.length, 1000);
      expect(known.holdIdCount, 1000);
      for (var i = 0; i < 5; i++) {
        expect(known.containsUmid(_hex(i)), isFalse);
      }
      expect(known.containsUmid(_hex(5)), isTrue);
      expect(known.containsUmid(_hex(1004)), isTrue);

      known.remember(_hex(5), _holdOf(_hex(10005)), now: now + 2000);
      known.remember(_hex(2000), _holdOf(_hex(12000)), now: now + 2001);
      expect(known.containsUmid(_hex(5)), isTrue);
      expect(known.containsUmid(_hex(6)), isFalse);
      expect(known.length, 1000);
    });

    test('forgetHold removes exactly that hold', () {
      final known = KnownHolds();
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 0; i < 1000; i++) {
        known.remember(_hex(i), _holdOf(_hex(10000 + i)), now: now);
      }
      known.forgetHold(_hex(10500));
      expect(known.containsUmid(_hex(500)), isFalse);
      expect(known.containsHold(_hex(10500)), isFalse);
      expect(known.length, 999);
      expect(known.holdIdCount, 999);
      known.forgetHold('${'0' * 63}z');
      expect(known.length, 999, reason: 'an unknown hold is a no-op');
    });
  });
}
