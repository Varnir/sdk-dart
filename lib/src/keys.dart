import 'dart:convert';
import 'dart:typed_data';

import 'package:activeledger/activeledger.dart' as al;
import 'package:crypto/crypto.dart' show sha256;

import 'errors.dart';

/// The key types Varnir uses, by their ledger wire strings.
abstract final class VarnirKeyType {
  static const String secp256k1 = 'secp256k1';
  static const String falcon512 = 'falcon-512';
  static const String mlDsa65 = 'ml-dsa-65';

  static const List<String> all = [mlDsa65, falcon512, secp256k1];
}

/// The suffix hashed with a public key to name an identity stream.
const String _identityStreamName = 'identity';

/// The primitive a Varnir key string encodes.
///
/// Post-quantum keys are tagged `<type>:...`; anything untagged is secp256k1
/// by definition, which is what keeps every existing 0x-hex key resolving.
/// Works on a private or a public key string.
String keyTypeOf(String key) {
  for (final type in [VarnirKeyType.falcon512, VarnirKeyType.mlDsa65]) {
    if (key.startsWith('$type:')) return type;
  }
  return VarnirKeyType.secp256k1;
}

/// Strips Varnir's type tag, returning the untagged value the ledger stores
/// in `meta.authorities[].public`, plus the type for the sibling field. A
/// secp256k1 key comes back unchanged.
///
/// Throws a VALIDATION [VarnirError] for a tagged key missing its public half.
({String type, String publicKey}) onWirePublicKey(String key) {
  final type = keyTypeOf(key);
  if (type == VarnirKeyType.secp256k1) return (type: type, publicKey: key);
  final parts = key.substring(type.length + 1).split(':');
  // Private key: "<type>:<sk>:<pk>" -> pk is parts[1].
  // Public key:  "<type>:<pk>"      -> pk is parts[0].
  final publicKey = parts.length >= 2 ? parts[1] : parts[0];
  if (publicKey.isEmpty) {
    throw validationError(
      'A $type key string is missing its public half: expected '
      '"$type:<base64 publicKey>" or "$type:<base64 secretKey>:<base64 publicKey>"',
    );
  }
  return (type: type, publicKey: publicKey);
}

/// Derives an identity stream id from a public key, offline.
///
/// A VARNIR contract, not an Activeledger default, and that is why it lives
/// here rather than being delegated: Activeledger deliberately fixes no
/// public-key-to-identity map. Varnir picks sha256(onWirePublicKey +
/// "identity") and owns it. The preimage is the UNTAGGED on-wire key, not the
/// tagged string a caller holds.
String computeIdentity(String publicKey) {
  final onWire = onWirePublicKey(publicKey).publicKey;
  return sha256.convert(utf8.encode(onWire + _identityStreamName)).toString();
}

/// The public half of a Varnir private key string, in Varnir's own encoding:
/// tagged `<type>:<base64>` for a post-quantum key, compressed "0x" hex for
/// secp256k1.
///
/// A post-quantum public key is READ OUT of the private string rather than
/// derived from the secret, which is exactly why Varnir's encoding carries
/// both halves. A secp256k1 one is upstream's point multiply.
String publicKeyFor(String privateKey) {
  final type = keyTypeOf(privateKey);
  if (type != VarnirKeyType.secp256k1) {
    return '$type:${_pqHalves(privateKey, type).publicKey}';
  }
  final scalar = _secpScalar(privateKey);
  try {
    return al.Secp256k1.toHex(
      al.Secp256k1.fromScalar(scalar, compressed: true).publicKey,
    );
  } on ArgumentError catch (e) {
    throw validationError('Not a usable secp256k1 private key: ${e.message}');
  }
}

/// Signs [payload] the way the ledger verifies it, returning base64.
///
/// The message is the string itself, or the canonical JSON of anything else
/// (upstream's `canonicalJson`, which reproduces JavaScript's
/// `JSON.stringify` byte for byte, key order included). This SDK implements
/// no signing: it dispatches on the key's own tag and hands the work to
/// Activeledger's Dart SDK, whose signatures the nodes verify.
///
/// secp256k1 is RFC 6979 deterministic, so its signatures are byte-identical
/// to every other Varnir SDK's. Post-quantum signing is hedged: two
/// signatures over one message differ, and both verify.
String signPayload(Object? payload, String privateKey) {
  final message = payload is String ? payload : al.canonicalJson(payload);
  final type = keyTypeOf(privateKey);
  try {
    if (type == VarnirKeyType.secp256k1) {
      return const al.DefaultCryptoProvider().sign(
        message,
        al.Secp256k1.toHex(_secpScalar(privateKey)),
      );
    }
    final keyType = _pqKeyType(type, 'signing');
    return const al.DefaultCryptoProvider().sign(
      message,
      _pqHalves(privateKey, type).secret,
      type: keyType,
    );
  } on ArgumentError catch (e) {
    throw validationError('Could not sign: ${e.message}');
  }
}

final RegExp _hexOnly = RegExp(r'^[0-9a-fA-F]+$');

/// Whether two public keys are the same key, as the reference's
/// `samePublicKey` decides it.
///
/// Exact first, which is always right. Only when BOTH sides are
/// unambiguously hex (after an optional 0x) is the compare case-insensitive:
/// a post-quantum key is base64, which is CASE-SENSITIVE, and folding its
/// case would match two different keys.
bool samePublicKey(String a, String b) {
  final x = a.trim();
  final y = b.trim();
  if (x.isEmpty || y.isEmpty) return false;
  if (x == y) return true;
  String strip(String v) =>
      v.startsWith('0x') || v.startsWith('0X') ? v.substring(2) : v;
  final hx = strip(x);
  final hy = strip(y);
  if (!_hexOnly.hasMatch(hx) || !_hexOnly.hasMatch(hy)) return false;
  return hx.toLowerCase() == hy.toLowerCase();
}

/// Checks a base64 signature against a public key.
///
/// PERMISSIVE ABOUT HIGH-S, deliberately. The ledger verifies through
/// OpenSSL, which accepts either form, and it produces high-S signatures
/// freely - so a stricter check would refuse signatures the chain itself
/// honours, for about half of a caller's requests.
///
/// Returns false, never throws: an exception is never a valid auth result.
bool verifyPayload(Object? payload, String signature, String publicKey) {
  try {
    final message = payload is String ? payload : al.canonicalJson(payload);
    final wire = onWirePublicKey(publicKey);
    final type = wire.type == VarnirKeyType.secp256k1
        ? al.KeyType.secp256k1
        : _pqKeyType(wire.type, 'verifying');
    return const al.DefaultCryptoProvider().verify(
      message,
      signature,
      wire.publicKey,
      type: type,
    );
  } catch (_) {
    return false;
  }
}

/// A Varnir key in Varnir's own string encoding - the strings
/// `VarnirClientOptions.privateKey` takes and the ledger stores.
///
/// A post-quantum [privateKey] carries BOTH halves,
/// `<type>:<base64 secret>:<base64 public>`, because a post-quantum public
/// key is not cheaply re-derivable from its secret. That is what lets a
/// client be rebuilt from the private string alone. A secp256k1 private key is plain "0x" hex.
class KeyPair {
  const KeyPair({
    required this.type,
    required this.privateKey,
    required this.publicKey,
  });

  /// "ml-dsa-65", "falcon-512" or "secp256k1".
  final String type;

  /// What you keep, and the only thing that can ever sign for the identity
  /// it mints. Nothing can hand it back later.
  final String privateKey;

  /// Tagged `<type>:<base64>` for a post-quantum key, compressed "0x" hex
  /// for secp256k1.
  final String publicKey;

  /// The identity this key mints when onboarded.
  String get identity => computeIdentity(publicKey);

  @override
  String toString() => 'KeyPair($type, $publicKey)';
}

/// Mints a fresh key pair.
///
/// DEFAULTS TO ML-DSA-65, which differs from the TypeScript and Kotlin SDKs'
/// Falcon-512. ML-DSA-65 is always available here (pure Dart); Falcon-512
/// needs the `activeledger_falcon` add-on and its native library, and a
/// default that works only on some platforms is not a default. Pass
/// [VarnirKeyType.falcon512] once `ActiveledgerFalcon.enable()` has run, or
/// [VarnirKeyType.secp256k1] for a classical key.
KeyPair generateKey([String type = VarnirKeyType.mlDsa65]) {
  final keyType = _keyTypeFor(type, 'generateKey');
  final material = const al.DefaultCryptoProvider().generate(
    type: keyType,
    compressed: true,
  );
  return _keyPair(type, material);
}

/// Recovers a key pair from a BIP-39 recovery phrase.
///
/// ENTIRELY VIA UPSTREAM: the phrase becomes a BIP-39 seed, and that seed
/// becomes the algorithm's own seed - HKDF-SHA512 with a per-type info
/// string for the post-quantum keys, and the BIP-32 master scalar for
/// secp256k1 - exactly as in every other Activeledger SDK, so the same words
/// open the same identity in every language.
///
/// The checksum is verified, not just the wordlist. A mistyped phrase that is
/// not checked derives a perfectly valid key for an identity nobody owns.
KeyPair deriveKeyFromPhrase(
  String phrase, {
  String type = VarnirKeyType.mlDsa65,
  String passphrase = '',
}) {
  final keyType = _keyTypeFor(type, 'deriveKeyFromPhrase');
  try {
    final key = al.KeyHandler().restoreBip39Key(
      'varnir',
      phrase,
      type: keyType,
      passphrase: passphrase,
      // Compressed, matching generateKey and what the ledger stores. The
      // public half is part of the identity hash, so the two forms are two
      // identities - not a display choice.
      compressed: true,
    );
    return _keyPair(type, key.key);
  } on ArgumentError catch (e) {
    throw validationError(
      'Could not recover a key from that phrase: ${e.message}',
    );
  } on FormatException catch (e) {
    throw validationError(
      'Could not recover a key from that phrase: ${e.message}',
    );
  }
}

KeyPair _keyPair(String type, al.KeyMaterial material) {
  if (type == VarnirKeyType.secp256k1) {
    return KeyPair(
      type: type,
      privateKey: material.privateKey,
      publicKey: material.publicKey,
    );
  }
  return KeyPair(
    type: type,
    privateKey: '$type:${material.privateKey}:${material.publicKey}',
    publicKey: '$type:${material.publicKey}',
  );
}

al.KeyType _keyTypeFor(String type, String where) {
  switch (type) {
    case VarnirKeyType.secp256k1:
      return al.KeyType.secp256k1;
    case VarnirKeyType.mlDsa65:
    case VarnirKeyType.falcon512:
      return _pqKeyType(type, where);
    default:
      throw validationError(
        '$where: unknown key type "$type" - expected one of '
        '${VarnirKeyType.all.join(', ')}',
      );
  }
}

/// The upstream post-quantum type, refusing Falcon-512 by name when its
/// add-on is not enabled rather than quietly using something else: a caller
/// who asked for Falcon and silently got ML-DSA would hold a different
/// identity from the one they meant.
al.KeyType _pqKeyType(String type, String where) {
  final keyType = al.KeyType.fromWire(type);
  if (!al.PostQuantum.isAvailable(keyType)) {
    throw falconUnavailable(where);
  }
  return keyType;
}

/// Explains the one key type that needs setting up first.
VarnirError falconUnavailable(String where) => validationError(
  '$where: falcon-512 is not enabled in this process. Add the '
  'activeledger_falcon package and call ActiveledgerFalcon.enable() at '
  'startup - it loads liboqs, which ships prebuilt for Android, iOS, macOS, '
  'Linux and Windows. ml-dsa-65 and secp256k1 need nothing extra.',
);

({String secret, String publicKey}) _pqHalves(String privateKey, String type) {
  final parts = privateKey.substring(type.length + 1).split(':');
  if (parts.length < 2 || parts[0].isEmpty || parts[1].isEmpty) {
    throw validationError(
      'A $type private key must be encoded "$type:<base64 secretKey>:<base64 publicKey>" '
      '- got a value carrying only one half, which may be a public key or an '
      'older encoding',
    );
  }
  return (secret: parts[0], publicKey: parts[1]);
}

/// A secp256k1 private scalar from "0x" hex, or bare hex as older Varnir keys
/// were sometimes written.
Uint8List _secpScalar(String privateKey) {
  final trimmed = privateKey.trim();
  final hex = trimmed.startsWith('0x') ? trimmed : '0x$trimmed';
  try {
    final scalar = al.Secp256k1.fromHex(hex, 'private');
    if (scalar.length != al.Secp256k1.privateBytes) {
      throw ArgumentError('expected 32 bytes, got ${scalar.length}');
    }
    return scalar;
  } on ArgumentError catch (e) {
    throw validationError(
      'A secp256k1 private key must be 32 bytes of hex: ${e.message}',
    );
  }
}
