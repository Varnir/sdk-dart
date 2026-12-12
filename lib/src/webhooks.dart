import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

// Verifying a Varnir webhook delivery - for the RECEIVER, which holds only
// the webhook signing secret (getWebhookSettings), not a client or a key.
//
// The scheme (the sender is the scanner's webhook-security.ts):
//
//   X-Varnir-Timestamp: <unix seconds>
//   X-Varnir-Signature: v1=<lowercase hex HMAC-SHA256>
//
// The HMAC is over the bytes of "<timestamp>." followed by the raw body,
// keyed with the secret's UTF-8 bytes. Signing the timestamp stops replay.
// "v1=" versions the scheme; the older bare-hex, unstamped form is refused.
//
// HMAC-SHA256 comes from package:crypto; Varnir implements no cryptography
// of its own here.

/// The delivery's unix-seconds timestamp header (lowercase).
const String webhookTimestampHeader = 'x-varnir-timestamp';

/// The delivery's `v1=<hex>` signature header (lowercase).
const String webhookSignatureHeader = 'x-varnir-signature';

/// How far, in seconds, a delivery's timestamp may be from the receiver's
/// clock, either way.
const int webhookToleranceSeconds = 300;

const String _prefix = 'v1=';
final RegExp _sigHex = RegExp(r'^[0-9a-f]{64}$');
final RegExp _stamp = RegExp(r'^[0-9]{1,15}$');

/// Whether a webhook delivery really came from Varnir, recently.
///
/// Verify against the RAW body exactly as received - a [String] or the
/// request's bytes as a [List<int>] - BEFORE parsing JSON, and reject the
/// delivery when this returns false. Bytes are used as-is, never decoded.
///
/// Returns false, never throws, for: an empty secret, a missing timestamp or
/// signature, a signature without "v1=", a non-integer timestamp, a
/// timestamp more than [toleranceSeconds] in the past or future (the
/// boundary is accepted), and a signature that does not match. The
/// comparison is constant-time; uppercase hex is accepted.
bool verifyWebhookSignature(
  String secret,
  Object body,
  String? timestamp,
  String? signature, {
  int toleranceSeconds = webhookToleranceSeconds,
  DateTime? now,
}) {
  if (secret.isEmpty) return false;
  final List<int> bodyBytes;
  if (body is String) {
    bodyBytes = utf8.encode(body);
  } else if (body is List<int>) {
    bodyBytes = body;
  } else {
    return false;
  }

  final stamp = (timestamp ?? '').trim();
  if (!_stamp.hasMatch(stamp)) return false;
  final seconds = int.tryParse(stamp);
  if (seconds == null) return false;
  final nowSeconds = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
  if ((nowSeconds - seconds).abs() > toleranceSeconds) return false;

  final presented = (signature ?? '').trim();
  if (!presented.startsWith(_prefix)) return false;
  final presentedHex = presented.substring(_prefix.length).toLowerCase();
  if (!_sigHex.hasMatch(presentedHex)) return false;

  final message = BytesBuilder(copy: false)
    ..add(utf8.encode('$stamp.'))
    ..add(bodyBytes);
  final expectedHex = Hmac(
    sha256,
    utf8.encode(secret),
  ).convert(message.takeBytes()).toString();

  // Constant-time: both are 64 ASCII characters at this point.
  var diff = 0;
  for (var i = 0; i < 64; i++) {
    diff |= expectedHex.codeUnitAt(i) ^ presentedHex.codeUnitAt(i);
  }
  return diff == 0;
}

/// [verifyWebhookSignature], reading the two headers out of [headers]
/// case-insensitively. Pass package:http's or dart:io's header map; a list
/// value with anything other than exactly one entry counts as missing.
bool verifyWebhookRequest(
  String secret,
  Object rawBody,
  Map<String, Object?> headers, {
  int toleranceSeconds = webhookToleranceSeconds,
  DateTime? now,
}) => verifyWebhookSignature(
  secret,
  rawBody,
  _header(headers, webhookTimestampHeader),
  _header(headers, webhookSignatureHeader),
  toleranceSeconds: toleranceSeconds,
  now: now,
);

String? _header(Map<String, Object?> headers, String name) {
  final values = <String>[];
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() != name) continue;
    final v = entry.value;
    if (v is String) {
      values.add(v);
    } else if (v is List) {
      values.addAll(v.map((e) => '$e'));
    }
  }
  return values.length == 1 ? values.single : null;
}
