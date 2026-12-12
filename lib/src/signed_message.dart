// Signed messages: a person signs a short text with one of their identity's
// keys, off-ledger, to prove they hold it. Ported from the reference's
// signed-message.ts.
//
// Modelled on EIP-191's `personal_sign` ("\x19Ethereum Signed Message:\n" +
// length + message), with Varnir's name in the prefix. Nothing signed as a
// message can also parse as a ledger transaction (canonical JSON starts with
// '{') or an API request (it starts with an HTTP verb), so a signature
// collected here cannot be replayed as either. Signing and verifying are
// upstream's, through signPayload / verifyPayload.
import 'dart:convert';

import 'errors.dart';
import 'keys.dart';

/// The prefix every Varnir signed message carries.
const String signedMessagePrefix = '\x19Varnir Signed Message:\n';

/// A message is something a person reads before signing; this keeps it
/// readable, and bounded. UTF-8 bytes, not characters.
const int maxSignedMessageBytes = 2048;

/// The exact text a signed message's signature covers: the prefix, the
/// message's UTF-8 BYTE length, then the message.
String signedMessageText(String message) =>
    '$signedMessagePrefix${utf8.encode(message).length}$message';

/// Why [message] cannot be signed, or null when it can.
String? signedMessageProblem(Object? message) {
  if (message is! String || message.trim().isEmpty) {
    return 'Enter a message to sign.';
  }
  if (utf8.encode(message).length > maxSignedMessageBytes) {
    return 'A signed message can be at most $maxSignedMessageBytes bytes.';
  }
  return null;
}

/// Signs [message] as a Varnir signed message and returns the base64
/// signature. Refuses (VALIDATION) a message [signedMessageProblem] rejects.
String signMessage(String message, String privateKey) {
  final problem = signedMessageProblem(message);
  if (problem != null) throw validationError(problem);
  return signPayload(signedMessageText(message), privateKey);
}

/// True when [signature] is a Varnir signed-message signature over [message]
/// by [publicKey] (0x-hex for secp256k1, `<type>:<base64>` for post-quantum).
/// Never throws: anything malformed is false.
///
/// It says the key signed the message, nothing more. Which identity the key
/// belongs to is a ledger question.
bool verifyMessage(String message, String signature, String publicKey) {
  if (signedMessageProblem(message) != null) return false;
  return verifyPayload(
    signedMessageText(message),
    signature.trim(),
    publicKey.trim(),
  );
}
