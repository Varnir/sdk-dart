// Key generation, phrase recovery and onboarding.
//
// The phrase constants come from sdk-python's test_recovery.py, which took
// them from @varnir/chain-client, and the secp256k1 values are the ones
// upstream's Go SDK and the TypeScript reference agree on - so a divergence
// here is a cross-language failure, not a port agreeing with itself.
import 'dart:convert';
import 'dart:typed_data';

import 'package:activeledger/activeledger.dart' as al;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

const phraseM1 =
    'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';

// HKDF-SHA512(bip39Seed, info "activeledger-seed-v1:ml-dsa-65", 32).
const mldsaSeedM1 =
    '7db7d85d62ef7ba64259174ee791626db05d53de7aaed04e4a462a6a0950d0a6';

// Varnir's retired browser-wallet scheme for the same phrase. Here only so a
// test can assert this port does NOT reproduce it.
const legacyMldsaSeedM1 =
    'bd49c16faf003a9bee0b9f7c4dba699f6d95b2d5705c08952d097a5dfee8ccc0';

const secpPrivateM1 =
    '0x1837c1be8e2995ec11cda2b066151be2cfb48adf9e47b151d46adab3a21cdf67';
const secpPublicM1 =
    '0x03d902f35f560e0470c63313c7369168d9d7df2d49bf295fd9fb7cb109ccee0494';
const secpIdentityM1 =
    'e2fdb1930d5d880ba71c26049004762ea4e49856b2e43e50ebb9b4b49640098f';

String _hex(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

final _isValidation = isA<VarnirError>().having(
  (e) => e.code,
  'code',
  VarnirErrorCode.validation,
);

void main() {
  group('generateKey', () {
    test('defaults to ml-dsa-65 and round-trips', () {
      final pair = generateKey();
      expect(pair.type, VarnirKeyType.mlDsa65);
      expect(pair.privateKey, startsWith('ml-dsa-65:'));
      expect(pair.publicKey, startsWith('ml-dsa-65:'));
      // The public half is recoverable from the private string alone.
      expect(publicKeyFor(pair.privateKey), pair.publicKey);
      final sig = signPayload('a message', pair.privateKey);
      expect(verifyPayload('a message', sig, pair.publicKey), isTrue);
      expect(verifyPayload('another message', sig, pair.publicKey), isFalse);
      expect(pair.identity, computeIdentity(pair.publicKey));
    });

    test('secp256k1 keys are compressed 0x hex', () {
      final pair = generateKey(VarnirKeyType.secp256k1);
      expect(pair.publicKey, matches(RegExp(r'^0x0[23][0-9a-f]{64}$')));
      expect(publicKeyFor(pair.privateKey), pair.publicKey);
      expect(
        verifyPayload('m', signPayload('m', pair.privateKey), pair.publicKey),
        isTrue,
      );
    });

    test('falcon-512 is refused by name until its add-on is enabled', () {
      expect(
        () => generateKey(VarnirKeyType.falcon512),
        throwsA(
          _isValidation.having(
            (e) => e.message,
            'message',
            contains('activeledger_falcon'),
          ),
        ),
      );
    });
  });

  group('phrase recovery', () {
    test('ml-dsa-65 uses the shared activeledger-seed-v1 scheme', () {
      final seed = al.Recovery.deriveSeed(
        al.KeyType.mlDsa65,
        al.Recovery.toSeed(phraseM1),
      );
      expect(_hex(seed), mldsaSeedM1);
      expect(_hex(seed), isNot(legacyMldsaSeedM1));

      final fromSeed = al.MlDsa65Scheme().fromSeed(seed);
      final derived = deriveKeyFromPhrase(phraseM1);
      expect(
        derived.publicKey,
        'ml-dsa-65:${base64.encode(fromSeed.publicKey)}',
      );
      // Deterministic, which is the whole point of a recovery phrase.
      expect(deriveKeyFromPhrase(phraseM1).privateKey, derived.privateKey);
    });

    test('secp256k1 matches every SDK', () {
      final pair = deriveKeyFromPhrase(phraseM1, type: VarnirKeyType.secp256k1);
      expect(pair.type, VarnirKeyType.secp256k1);
      expect(pair.privateKey, secpPrivateM1);
      expect(pair.publicKey, secpPublicM1);
      expect(computeIdentity(pair.publicKey), secpIdentityM1);
      expect(
        verifyPayload(
          'a message',
          signPayload('a message', pair.privateKey),
          pair.publicKey,
        ),
        isTrue,
      );
    });

    test('a bad checksum is refused for every key type', () {
      final typo = List.filled(12, 'abandon').join(' ');
      for (final type in [VarnirKeyType.mlDsa65, VarnirKeyType.secp256k1]) {
        expect(
          () => deriveKeyFromPhrase(typo, type: type),
          throwsA(_isValidation),
          reason: type,
        );
      }
    });

    test('falcon-512 recovery is refused without its add-on', () {
      expect(
        () => deriveKeyFromPhrase(phraseM1, type: VarnirKeyType.falcon512),
        throwsA(_isValidation),
      );
    });
  });

  group('onboard', () {
    test('submits one self-signed transaction keyed "otk"', () async {
      final pair = generateKey();
      final paths = <String>[];
      var body = '';
      final client = MockClient((request) async {
        paths.add(
          '${request.method} ${request.url.path.isEmpty ? '/' : request.url.path}',
        );
        if (request.method == 'POST') {
          body = utf8.decode(request.bodyBytes);
          return http.Response(
            r'{"$summary":{"commit":1,"errors":[]},"$umid":"UMID-ONBOARD"}',
            200,
          );
        }
        return http.Response('{"exists":false}', 200);
      });

      final varnir = await VarnirClient.onboard(
        VarnirClientOptions(
          privateKey: pair.privateKey,
          gateways: const ['http://node.test'],
          onboardContract: 'onboardcontract',
          httpClient: client,
        ),
      );
      expect(varnir.identity, computeIdentity(pair.publicKey));
      expect(paths, hasLength(2));
      expect(paths[0], startsWith('GET /identity/'));
      expect(paths[1], 'POST /');

      final envelope = jsonDecode(body) as Map<String, dynamic>;
      // Nothing on the ledger vouches for this key yet.
      expect(envelope[r'$selfsign'], isTrue);
      final sigs = envelope[r'$sigs'] as Map<String, dynamic>;
      expect(sigs.keys, ['otk']);
      final tx = envelope[r'$tx'] as Map<String, dynamic>;
      expect(tx.containsKey(r'$entry'), isFalse);
      final otk = (tx[r'$i'] as Map)['otk'] as Map;
      expect(otk['type'], VarnirKeyType.mlDsa65);
      expect(otk['publicKey'], onWirePublicKey(pair.publicKey).publicKey);
      // The signature covers the transaction's exact bytes, not the envelope.
      expect(
        verifyPayload(
          al.canonicalJson(tx),
          sigs['otk'] as String,
          pair.publicKey,
        ),
        isTrue,
      );
    });

    test('submits nothing for an identity that already exists', () async {
      final pair = generateKey(VarnirKeyType.secp256k1);
      var posts = 0;
      final client = MockClient((request) async {
        if (request.method == 'POST') posts++;
        return http.Response('{"exists":true}', 200);
      });
      final varnir = await VarnirClient.onboard(
        VarnirClientOptions(
          privateKey: pair.privateKey,
          gateways: const ['http://node.test'],
          onboardContract: 'onboardcontract',
          httpClient: client,
        ),
      );
      expect(posts, 0);
      expect(varnir.identity, computeIdentity(pair.publicKey));
    });

    test('refuses a supplied identity', () async {
      await expectLater(
        VarnirClient.onboard(
          VarnirClientOptions(
            identity: vecIdentity,
            privateKey: generateKey().privateKey,
            gateways: const ['http://example.invalid'],
            onboardContract: 'onboardcontract',
          ),
        ),
        throwsA(
          _isValidation.having(
            (e) => e.message,
            'message',
            contains('VarnirClientOptions.identity'),
          ),
        ),
      );
    });

    test('a falcon key is refused up front without its add-on', () {
      expect(
        () => VarnirClient(
          const VarnirClientOptions(
            identity: vecIdentity,
            privateKey: 'falcon-512:c2VjcmV0:cHVibGlj',
            gateways: ['http://example.invalid'],
          ),
        ),
        throwsA(
          _isValidation.having(
            (e) => e.message,
            'message',
            contains('activeledger_falcon'),
          ),
        ),
      );
    });
  });
}
