// verifyWebhookSignature / verifyWebhookRequest - the receiver's half of the
// X-Varnir-Signature scheme (the scanner's webhook-security.ts).
//
// The expected signatures were computed with Python's hmac module (and
// cross-checked with openssl), then hard-coded - the same vectors the Go SDK
// checks. A verifier that agreed only with itself would prove nothing.
import 'dart:convert';

import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

const whSecret = 'whsec_3f9a1c2e7b4d6a8f0e1d2c3b4a5f6e7d';
const whStamp = '1767225600'; // 2026-01-01T00:00:00Z
// Non-ASCII on purpose: the message is BYTES, and a UTF-8 slip shows here.
const whBody =
    '{"event":"invoice.paid","invoiceId":"inv_42","amount":"1.5","memo":"café ☕"}';
final whNow = DateTime.fromMillisecondsSinceEpoch(
  1767225600 * 1000,
  isUtc: true,
);

const whVectors = {
  0: 'f829d9ba9182c3277dcab44d9f2fefe9ce3e6d56e7fa8e3b61b355d289e3c065',
  -300: '942346097358a77ce11f958d7bbefac4b2f64507e676c5d7f3563ceb83988f9a',
  300: '5513fa0b680bb4dda05c26335e1cdfd64462cff9567cd47c4667ff93764f2d66',
  -301: '030072f64df07c8fe4454744c06ca7efcf503c8a865943e95850c031997dbafa',
  301: '0a9b25c5576886a300b559c112d839acb9a5ff889e87f0fd50a2c03024a4a13f',
  -600: '0975d5da5fbf197cd29b00a892c22a065d5861ef535b7799801d6afbf94d0d2e',
  -10: '701c90bc3643cef94b5f29e7b872b8598bf6b96a9b9d891846260f2c0acdba96',
};

// Over "1767225600." + bytes [0x7b,0xff,0xfe,0x00,0x7d] - not valid UTF-8.
const whRawBytesSig =
    '5f2694c19543b21bc9de52fae563d0bcf8bc1a6bb2202b7544599a7f681aa2ce';

final whGood = 'v1=${whVectors[0]}';

(String, String) whAt(int offset) =>
    ('${1767225600 + offset}', 'v1=${whVectors[offset]}');

bool whVerify(Object body, String stamp, String sig, {int? tolerance}) =>
    verifyWebhookSignature(
      whSecret,
      body,
      stamp,
      sig,
      now: whNow,
      toleranceSeconds: tolerance ?? webhookToleranceSeconds,
    );

void main() {
  test('constants match the sender', () {
    expect(webhookTimestampHeader, 'x-varnir-timestamp');
    expect(webhookSignatureHeader, 'x-varnir-signature');
    expect(webhookToleranceSeconds, 300);
  });

  test('an independent vector verifies, in either hex case', () {
    expect(whVerify(whBody, whStamp, whGood), isTrue);
    expect(
      whVerify(whBody, whStamp, 'v1=${whVectors[0]!.toUpperCase()}'),
      isTrue,
    );
  });

  test('tampering is refused', () {
    final reserialised = const JsonEncoder.withIndent(
      '  ',
    ).convert(jsonDecode(whBody));
    final lastFlipped =
        whGood.substring(0, whGood.length - 1) +
        (whGood.endsWith('0') ? '1' : '0');
    final cases = {
      'tampered body': whVerify(
        whBody.replaceFirst('1.5', '15'),
        whStamp,
        whGood,
      ),
      'body with a trailing newline': whVerify('$whBody\n', whStamp, whGood),
      're-serialised JSON': whVerify(reserialised, whStamp, whGood),
      'tampered timestamp (in tolerance)': whVerify(
        whBody,
        '1767225601',
        whGood,
      ),
      'one hex digit changed': whVerify(whBody, whStamp, lastFlipped),
      'wrong secret': verifyWebhookSignature(
        '${whSecret}x',
        whBody,
        whStamp,
        whGood,
        now: whNow,
      ),
      'empty secret': verifyWebhookSignature(
        '',
        whBody,
        whStamp,
        whGood,
        now: whNow,
      ),
    };
    cases.forEach((name, got) => expect(got, isFalse, reason: name));
  });

  test('tolerance applies in both directions, boundary inclusive', () {
    for (final MapEntry(key: offset, value: want) in {
      -300: true,
      300: true,
      -301: false,
      301: false,
    }.entries) {
      final (stamp, sig) = whAt(offset);
      expect(whVerify(whBody, stamp, sig), want, reason: 'offset $offset');
    }
    expect(whVerify(whBody, '${1767225600 - 86400}', whGood), isFalse);

    var (stamp, sig) = whAt(-600);
    expect(whVerify(whBody, stamp, sig, tolerance: 900), isTrue);
    expect(whVerify(whBody, stamp, sig), isFalse);
    (stamp, sig) = whAt(-10);
    expect(whVerify(whBody, stamp, sig), isTrue);
    expect(whVerify(whBody, stamp, sig, tolerance: 5), isFalse);
  });

  test(
    'the default clock is the real clock',
    () {
      // Stamped 2026-01-01: against the real clock it is far outside
      // tolerance. A default of "no check" would accept it.
      expect(
        verifyWebhookSignature(whSecret, whBody, whStamp, whGood),
        isFalse,
      );
    },
    skip: DateTime.now().difference(whNow).inHours < 1
        ? 'the fixed vector is not stale yet'
        : null,
  );

  test('malformed headers are false', () {
    final bare = whVectors[0]!;
    expect(
      whVerify(whBody, whStamp, bare),
      isFalse,
      reason: 'bare hex (the old scheme)',
    );
    expect(whVerify(whBody, whStamp, 'v2=$bare'), isFalse);
    expect(whVerify(whBody, whStamp, ''), isFalse);
    expect(whVerify(whBody, '', whGood), isFalse);
    for (final ts in [
      '',
      'abc',
      '1767225600.5',
      '-1767225600',
      '1.7672256e9',
      ' ',
      '0x69559b00',
      '+1767225600',
    ]) {
      expect(whVerify(whBody, ts, whGood), isFalse, reason: 'timestamp "$ts"');
    }
    expect(whVerify(whBody, whStamp, whGood.substring(0, 20)), isFalse);
    expect(whVerify(whBody, whStamp, 'v1=${'z' * 64}'), isFalse);
    expect(
      verifyWebhookSignature(whSecret, 42, whStamp, whGood, now: whNow),
      isFalse,
      reason: 'not a body',
    );
  });

  test('byte bodies are used as-is', () {
    expect(whVerify(utf8.encode(whBody), whStamp, whGood), isTrue);
    const sig = 'v1=$whRawBytesSig';
    expect(
      whVerify(const [0x7b, 0xff, 0xfe, 0x00, 0x7d], whStamp, sig),
      isTrue,
    );
    expect(
      whVerify(const [0x7b, 0xff, 0xfe, 0x01, 0x7d], whStamp, sig),
      isFalse,
    );
  });

  test('verifyWebhookRequest reads headers case-insensitively', () {
    bool verify(Map<String, Object?> headers, {DateTime? now}) =>
        verifyWebhookRequest(whSecret, whBody, headers, now: now ?? whNow);

    expect(
      verify({'X-Varnir-Timestamp': whStamp, 'X-Varnir-Signature': whGood}),
      isTrue,
    );
    expect(
      verify({
        'x-varnir-timestamp': whStamp,
        'x-varnir-signature': whGood,
        'host': 'example.test',
      }),
      isTrue,
    );
    // dart:io's HttpHeaders hand back lists.
    expect(
      verify({
        'X-VARNIR-TIMESTAMP': [whStamp],
        'x-varnir-signature': [whGood],
      }),
      isTrue,
    );

    expect(
      verify({
        'x-varnir-timestamp': whStamp,
        'x-varnir-signature': [whGood, whGood],
      }),
      isFalse,
      reason: 'a header sent twice is treated as missing',
    );
    expect(
      verify({
        'X-Varnir-Timestamp': whStamp,
        'X-Varnir-Signature': whGood,
        'x-varnir-signature': whGood,
      }),
      isFalse,
      reason: 'two spellings of one header',
    );
    expect(verify({'x-varnir-signature': whGood}), isFalse);
    expect(verify({}), isFalse);
    expect(
      verify({
        'x-varnir-timestamp': whStamp,
        'x-varnir-signature': whGood,
      }, now: whNow.add(const Duration(seconds: 301))),
      isFalse,
    );
  });
}
