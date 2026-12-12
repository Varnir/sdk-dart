// The shared golden vectors, generated FROM the TypeScript client and copied
// in by ./copy-vectors.sh from test/vectors/core.json.
//
// A port that agrees with itself proves nothing. These bytes are what make
// this a port rather than a second implementation with the same intentions.
import 'dart:convert';
import 'dart:io';

import 'package:activeledger/activeledger.dart' as al;
import 'package:test/test.dart';
import 'package:varnir/src/networks_json.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

const _identity = vecIdentity;
const _expire = 1800000000000;

void main() {
  final v = loadVectors('core.json');
  List<Map<String, dynamic>> cases(String key) {
    final list = (v[key] as List).cast<Map<String, dynamic>>();
    expect(list, isNotEmpty, reason: '$key has no cases');
    return list;
  }

  test('amounts match the reference', () {
    for (final c in cases('toRawAmount')) {
      final expected = c['expected'] as String?;
      final decimals = c['decimals'] as int;
      if (expected == null || expected.isEmpty) {
        expect(
          () => toRawAmount(c['amount'] as String, decimals),
          throwsFormatException,
          reason: 'toRawAmount(${c['amount']}, $decimals) should refuse',
        );
      } else {
        expect(
          toRawAmount(c['amount'] as String, decimals),
          expected,
          reason: '$c',
        );
      }
    }
    for (final c in cases('fromRawAmount')) {
      expect(
        fromRawAmount(c['raw'] as String, c['decimals'] as int),
        c['expected'],
        reason: '$c',
      );
    }
  });

  test('chains and ledger codes match the reference', () {
    for (final c in cases('chains')) {
      final got = chainConfig(c['alias'] as String);
      expect(got, isNotNull, reason: '${c['alias']} not found');
      expect(got!.ledgerCode, c['ledgerCode']);
      expect(got.nativeDecimals, c['nativeDecimals']);
      expect(got.nativeSymbol, c['nativeSymbol']);
      expect(got.nativeSendGasReserve, c['nativeSendGasReserve']);
    }
    expect(chains.length, cases('chains').length);
    for (final c in cases('toLedgerCode')) {
      expect(toLedgerCode(c['input'] as String), c['expected'], reason: '$c');
    }
  });

  test('identity matches the reference', () {
    for (final c in cases('keyTypeAndIdentity')) {
      final key = c['publicKey'] as String;
      expect(onWirePublicKey(key).publicKey, c['onWire'], reason: key);
      expect(computeIdentity(key), c['identity'], reason: key);
    }
  });

  test(
    'secp256k1 signatures are byte-identical to the reference (RFC 6979)',
    () {
      final signing = v['signing'] as Map<String, dynamic>;
      final privateKey = signing['privateKey'] as String;
      expect(publicKeyFor(privateKey), signing['publicKey']);
      final list = (signing['cases'] as List).cast<Map<String, dynamic>>();
      expect(list, isNotEmpty);
      for (final c in list) {
        final message = c['message'] as String;
        expect(
          signPayload(message, privateKey),
          c['signature'],
          reason: message,
        );
        expect(
          verifyPayload(
            message,
            c['signature'] as String,
            signing['publicKey'] as String,
          ),
          isTrue,
        );
      }
    },
  );

  test('transaction shapes are byte-identical to the reference', () {
    final want = {
      for (final s in cases('txShapes'))
        s['name'] as String: s['canonical'] as String,
    };
    final built = <String, Json>{
      'onboard': onboardTx(
        publicKey: '0xabc',
        keyType: 'secp256k1',
        contract: 'onboardcontract',
        namespace: 'varnir',
        expire: _expire,
      ),
      'send-with-to': sendTx(
        identity: _identity,
        network: 'TRX-NILE',
        token: '#native',
        amount: '1000000',
        to: 'TSC9KBw',
        contract: 'transfercontract',
        namespace: 'varnir',
        expire: _expire,
      ),
      'send-without-to': sendTx(
        identity: _identity,
        network: 'TRX-NILE',
        token: '#native',
        amount: '1000000',
        contract: 'transfercontract',
        namespace: 'varnir',
        expire: _expire,
      ),
      'transfer-on-ledger': transferOnLedgerTx(
        identity: _identity,
        to: 'deadbeef',
        network: 'TRX-NILE',
        token: '#native',
        amount: '1000000',
        contract: 'transfercontract',
        namespace: 'varnir',
        expire: _expire,
      ),
      'transfer-on-ledger-with-wallet': transferOnLedgerTx(
        identity: _identity,
        to: 'deadbeef',
        network: 'TRX-NILE',
        token: '#native',
        amount: '1000000',
        wallet: 'W',
        toAddress: '0xresolvable',
        contract: 'transfercontract',
        namespace: 'varnir',
        expire: _expire,
      ),
      'key-change': addKeyTx(
        identity: _identity,
        publicKey: '0xabc',
        keyType: 'secp256k1',
        contract: 'keyscontract',
        namespace: 'varnir',
        expire: _expire,
      ),
    };
    expect(
      built.keys.toSet(),
      want.keys.toSet(),
      reason: 'every shape in the vectors is built',
    );
    for (final entry in built.entries) {
      expect(al.canonicalJson(entry.value), want[entry.key], reason: entry.key);
    }
  });

  test('rejections classify like the reference', () {
    for (final c in cases('classifyRejectionMessage')) {
      expect(
        classifyRejectionMessage(c['message'] as String).wire,
        c['expected'],
        reason: c['message'] as String,
      );
    }
  });

  test('repeat refusals parse like the reference', () {
    for (final c in cases('repeatRefusals')) {
      final message = c['message'] as String;
      final prior = c['prior'] as Map<String, dynamic>?;
      final parsed = parseRepeatRefusal(message);
      if (prior == null) {
        expect(parsed, isNull, reason: message);
        continue;
      }
      expect(parsed?.priorUmid, prior['priorUmid']);
      expect(parsed?.priorAt, prior['priorAt']);
      final error = VarnirError.rejection(message);
      expect(error.code, VarnirErrorCode.repeatPayment);
      expect(error.priorUmid, prior['priorUmid']);
      expect(error.priorAt, prior['priorAt']);
    }
  });

  test('the chain table is networks.json, byte for byte', () {
    expect(
      networksJson,
      File('test/vectors/networks.json').readAsStringSync(),
      reason: 'embedded networks.json differs - run ./copy-vectors.sh',
    );
    expect(chains, chainsFromRegistry(networksJson));
    // The hand table this replaced, verbatim.
    const old = {
      'sep': Chain(
        alias: 'sep',
        ledgerCode: 'SEP',
        nativeDecimals: 18,
        nativeSymbol: 'ETH',
        poolSymbol: 'eth',
        nativeSendGasReserve: '100000000000000',
      ),
      'niles': Chain(
        alias: 'niles',
        ledgerCode: 'TRX-NILE',
        nativeDecimals: 6,
        nativeSymbol: 'TRX',
        poolSymbol: 'trx',
        nativeSendGasReserve: '1100000',
      ),
      'tbnb': Chain(
        alias: 'tbnb',
        ledgerCode: 'tBNB',
        nativeDecimals: 18,
        nativeSymbol: 'BNB',
        poolSymbol: 'eth',
        nativeSendGasReserve: '500000000000000',
      ),
      'base-sepolia': Chain(
        alias: 'base-sepolia',
        ledgerCode: 'base-sepolia',
        nativeDecimals: 18,
        nativeSymbol: 'ETH',
        poolSymbol: 'eth',
        nativeSendGasReserve: '720000000000000',
      ),
      'arb-sepolia': Chain(
        alias: 'arb-sepolia',
        ledgerCode: 'arb-sepolia',
        nativeDecimals: 18,
        nativeSymbol: 'ETH',
        poolSymbol: 'eth',
        nativeSendGasReserve: '1800000000000000',
      ),
      'polygon-amoy': Chain(
        alias: 'polygon-amoy',
        ledgerCode: 'polygon-amoy',
        nativeDecimals: 18,
        nativeSymbol: 'POL',
        poolSymbol: 'eth',
        nativeSendGasReserve: '24000000000000000',
      ),
      // Bitcoin Signet. Testnet4 is on hold (disabled) since 2026-10-02, so it is not a chain.
      'btc-signet': Chain(
        alias: 'btc-signet',
        ledgerCode: 'btc-signet',
        nativeDecimals: 8,
        nativeSymbol: 'BTC',
        poolSymbol: 'btc',
        nativeSendGasReserve: '0',
      ),
    };
    expect(chains, old);
  });

  test('an enabled production entry is not a chain', () {
    final doc = jsonDecode(networksJson) as Map<String, dynamic>;
    for (final n in (doc['networks'] as List).cast<Map<String, dynamic>>()) {
      if (n['canonical'] == 'eth') n['enabled'] = true;
    }
    expect(chainsFromRegistry(jsonEncode(doc)).containsKey('eth'), isFalse);
  });
}
