// The REQUEST vectors, generated FROM the TypeScript reference client.
//
// core.json pins what this SDK COMPUTES; this pins what it SENDS - verb,
// base URL, path, body bytes (field order included) and header names. The
// responses are fixtures chosen only to get each method as far as issuing
// it.
//
// Every recorded method must be driven here. A vector with no case is a
// FAILURE, not a gap someone might notice.
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:test/test.dart';
import 'package:varnir/varnir.dart';

import 'support.dart';

/// Recorded methods this port does not drive, each with its reason. A
/// method recorded later goes here, with its reason, until it is ported.
const Map<String, String> unportedMethods = {};

/// Everything wrong between what requests.json records, what the cases
/// drive and what [unportedMethods] excuses - empty when they agree. A
/// stale excuse (for a method no longer recorded, or one a case now drives)
/// is a problem too: it would silently excuse a later regression.
List<String> guardProblems(
  Set<String> recorded,
  Set<String> driven,
  Map<String, String> unported,
) => [
  for (final m in recorded)
    if (!driven.contains(m) && !unported.containsKey(m))
      'requests.json records "$m" but nothing here drives it',
  for (final m in driven)
    if (!recorded.contains(m))
      'a case drives "$m", which requests.json does not record',
  for (final m in unported.keys)
    if (!recorded.contains(m))
      'unportedMethods excuses "$m", which requests.json does not record'
    else if (driven.contains(m))
      'unportedMethods excuses "$m", which a case drives - remove the entry',
];

class MethodCase {
  const MethodCase(this.run, {this.responses = const {}});
  final Map<String, String> responses;
  final Future<void> Function(VarnirClient c, Recorder rec) run;
}

const _leg = OrderLeg(chain: 'niles', amount: '1.5');

/// Signs an order and forgets the requests that took.
Future<SignedOrder> _order(VarnirClient c, Recorder rec) async {
  final signed = await c.createOrder(
    give: _leg,
    want: _leg,
    expireMs: vecOrderExpire,
  );
  rec.reset();
  return signed;
}

SignedOrder _theirs(SignedOrder mine) => SignedOrder(
  order: mine.order.copyWith(maker: vecOther),
  sig: mine.sig,
  orderHash: mine.orderHash,
);

const _makerSide = SwapLeg(
  identity: vecIdentity,
  chain: 'niles',
  amount: '1.5',
);
const _takerSide = SwapLeg(identity: vecOther, chain: 'niles', amount: '1.5');

const _externalLookup = {
  '/wallets/by-address/TRX-NILE/$vecAddress': notFoundFixture,
};

final String _heldProposal =
    '{"requiresTreasury":true,"umid":"UMIDRAISE","entry":"transfer",'
    '"request":{"\$stream":"$vecIdentity","network":"TRX-NILE","token":"#native","amount":"1500000"},'
    '"recipient":{"stream":"$vecOther","wallet":"WALLETSTREAM1","toAddress":"$vecVarnirAddress"},'
    '"proposedBy":"${'f' * 64}","expiresAt":"2099-01-01T00:00:00.000Z"}';

Map<String, MethodCase> requestCases() => {
  'getIdentityStream': MethodCase((c, _) => c.getIdentityStream()),
  'identityExists': MethodCase((c, _) => c.identityExists()),
  'listTokens': MethodCase((c, _) => c.listTokens()),
  'getToken': MethodCase((c, _) => c.getToken('TRX-NILE', '0xabc')),
  // The defaults are IN the recorded path - from=0&limit=25 is part of the
  // contract.
  'listTransactions': MethodCase((c, _) => c.listTransactions()),
  'getTransfer': MethodCase((c, _) => c.getTransfer('UMID123')),
  'getTransferProposal': MethodCase((c, _) => c.getTransferProposal('PROP123')),
  'listPendingApprovals': MethodCase((c, _) => c.listPendingApprovals()),
  'listLedgerKeys': MethodCase((c, _) => tolerate(c.listLedgerKeys)),
  'getOrderBook': MethodCase((c, _) => c.getOrderBook()),
  'getDeposit': MethodCase(
    (c, _) => tolerate(() => c.getDeposit('niles', 'TXHASH123')),
  ),
  // The recorder refused the stream read, so getBalances stops there.
  'getBalances': MethodCase(
    (c, _) => tolerate(c.getBalances),
    responses: {'/console/stream/$vecIdentity': deadFixture},
  ),
  'listWallets': MethodCase((c, _) => c.listWallets()),
  // One wallet already assigned, so this stops at the read.
  'getWallet': MethodCase(
    (c, _) => c.getWallet('niles'),
    responses: {
      '/users/$vecIdentity/wallets':
          '[{"id":"W1","network":"niles","symbol":"TRX","address":"$vecAddress","key_method":"standard"}]',
    },
  ),
  // No wallets on the chain, so there is nothing to ask the gateway about.
  'getWalletL1Balances': MethodCase((c, _) => c.getWalletL1Balances('niles')),
  'listInvoices': MethodCase((c, _) => c.listInvoices()),
  'getInvoice': MethodCase((c, _) => c.getInvoice('INV123')),
  'getWebhookSettings': MethodCase((c, _) => c.getWebhookSettings()),

  // send() in the shapes the reference records: which path it takes is the
  // contract, so each is pinned separately.
  'send.toIdentity': MethodCase(
    (c, _) => c.send(chain: 'niles', to: vecOther, amount: '1.5'),
  ),
  'send.toExternalAddress': MethodCase(
    (c, _) => c.send(chain: 'niles', to: vecAddress, amount: '1.5'),
    responses: _externalLookup,
  ),
  'send.toVarnirAddress': MethodCase(
    (c, _) => c.send(chain: 'niles', to: vecVarnirAddress, amount: '1.5'),
    responses: {
      '/wallets/by-address/TRX-NILE/$vecVarnirAddress':
          '{"id":"WALLETSTREAM1","owner":"$vecOther"}',
    },
  ),
  'send.settlementL1': MethodCase(
    (c, _) => c.send(
      chain: 'niles',
      to: vecVarnirAddress,
      amount: '1.5',
      settlement: Settlement.l1,
    ),
  ),
  'transferOnLedger': MethodCase(
    (c, _) => c.transferOnLedger(chain: 'niles', to: vecOther, amount: '1.5'),
  ),
  'send.toIdentity.ref': MethodCase(
    (c, _) =>
        c.send(chain: 'niles', to: vecOther, amount: '1.5', ref: 'inv-42'),
  ),
  'send.toIdentity.repeat': MethodCase(
    (c, _) => c.send(
      chain: 'niles',
      to: vecOther,
      amount: '1.5',
      ref: 'inv-42',
      repeat: true,
    ),
  ),
  'send.toExternalAddress.ref': MethodCase(
    (c, _) =>
        c.send(chain: 'niles', to: vecAddress, amount: '1.5', ref: 'inv-42'),
    responses: _externalLookup,
  ),
  // The generator answers THIS case's withdrawal with a committed umid, so
  // the signed POST /api/withdrawals/speed that follows it is reached.
  'send.toExternalAddress.speed': MethodCase(
    (c, _) async {
      final res = await c.send(
        chain: 'niles',
        to: vecAddress,
        amount: '1.5',
        speed: PayoutSpeed.instant,
      );
      expect(res.speed, PayoutSpeed.instant);
      expect(res.speedRecorded, isTrue);
    },
    responses: {
      ..._externalLookup,
      '/':
          '{"\$umid":"$vecSpeedUmid","\$summary":{"commit":1},"\$streams":{"new":[],"updated":[]}}',
    },
  ),
  'transferOnLedger.ref': MethodCase(
    (c, _) => c.transferOnLedger(
      chain: 'niles',
      to: vecOther,
      amount: '1.5',
      ref: 'inv-42',
    ),
  ),
  'addKey': MethodCase((c, _) => c.addKey(vecPublicKey)),
  'removeKey': MethodCase((c, _) => c.removeKey(vecPublicKey)),
  'setApprovalThreshold': MethodCase(
    (c, _) => c.setApprovalThreshold('1000000'),
  ),
  // Stops at the proposal read, because that stream is not a proposal.
  'confirmTransfer': MethodCase(
    (c, _) => tolerate(() => c.confirmTransfer('PROP123')),
  ),
  // A held ON-LEDGER transfer, and this key at stake 80: the confirm must
  // name the stored recipient on $o.to.
  'confirmTransfer.heldTransfer': MethodCase(
    (c, _) => c.confirmTransfer('PROPXFER'),
    responses: {
      '/console/stream/PROPXFER': _heldProposal,
      '/console/stream/$vecIdentity%3Astream':
          '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":80,"label":"treasury"}]}',
      '/console/stream/$vecIdentity': '{"restrictions":{}}',
    },
  ),
  'voidTransfer': MethodCase(
    (c, _) => tolerate(() => c.voidTransfer('PROP123')),
  ),
  // The pool answers empty, so this stops at the claim.
  'createWallet': MethodCase(
    (c, _) => tolerate(() => c.createWallet('niles')),
    responses: {'/pregen-pool/claim': '{"error":"no wallet available"}'},
  ),

  'createOrder': MethodCase(
    (c, _) => c.createOrder(give: _leg, want: _leg, expireMs: vecOrderExpire),
  ),
  'postOrder': MethodCase((c, rec) async => c.postOrder(await _order(c, rec))),
  // A maker cannot fill its own order, so the fill is of someone else's.
  'fillOrder': MethodCase(
    (c, rec) async => c.fillOrder(_theirs(await _order(c, rec))),
  ),
  'matchOrders': MethodCase((c, rec) async {
    final mine = await _order(c, rec);
    await c.matchOrders(mine, _theirs(mine));
  }),
  // The book is empty, so this reads it and refuses.
  'marketOrder': MethodCase(
    (c, _) => tolerate(() => c.marketOrder(give: _leg, wantChain: 'TRX-NILE')),
  ),
  // The ledger refuses, so the prune fan-out after a successful cancel does
  // not run.
  'cancelOrder': MethodCase(
    (c, _) => tolerate(() => c.cancelOrder('HASH1')),
    responses: {
      '/': r'{"$summary":{"commit":0,"errors":["Order Already Consumed"]}}',
    },
  ),
  'pruneOrder': MethodCase((c, _) => c.pruneOrder('HASH1')),
  'buildSwap': MethodCase(
    (c, _) => c.buildSwap(maker: _makerSide, taker: _takerSide),
  ),
  'submitSwap': MethodCase((c, rec) async {
    final swap = await c.buildSwap(maker: _makerSide, taker: _takerSide);
    rec.reset();
    // Signing issues no request of its own - but without it the body
    // carries an EMPTY $sigs, which submitSwap refuses.
    await c.submitSwap(c.signSwap(swap));
  }),

  'createInvoice': MethodCase(
    (c, _) => tolerate(
      () => c.createScannerInvoice(
        wallets: [vecAddress],
        name: 'Invoice 1',
        amount: '1.5',
      ),
    ),
  ),
  'setWebhookUrl': MethodCase(
    (c, _) => c.setWebhookUrl('https://example.test/hook'),
  ),
  'deleteWebhookUrl': MethodCase((c, _) => c.deleteWebhookUrl()),

  // ---- G1: order proposals ------------------------------------------------
  'getOrderProposal': MethodCase((c, _) => c.getOrderProposal('PROPORDER')),
  'listPendingOrderApprovals': MethodCase(
    (c, _) => c.listPendingOrderApprovals(),
  ),
  // The ledger names no proposal stream, so this ends OUTCOME_UNKNOWN after
  // the write the vector pins.
  'proposeOrder': MethodCase(
    (c, _) => tolerate(
      () => c.proposeOrder(give: _leg, want: _leg, expireMs: vecOrderExpire),
    ),
  ),
  'approveOrder': MethodCase(
    (c, _) => c.approveOrder('PROPORDER'),
    responses: _orderProposalReads,
  ),
  'voidOrderProposal': MethodCase(
    (c, _) => c.voidOrderProposal('PROPORDER'),
    responses: _orderProposalReads,
  ),
  'releaseOrderHold': MethodCase((c, _) => c.releaseOrderHold('HASH1')),
  // The recorder refused the state read, so placeOrder stops there.
  'placeOrder': MethodCase(
    (c, _) => tolerate(
      () => c.placeOrder(give: _leg, want: _leg, expireMs: vecOrderExpire),
    ),
    responses: {
      '/console/stream/$vecIdentity%3Astream': '{}',
      '/console/stream/$vecIdentity': deadFixture,
    },
  ),

  // ---- G2: withdrawal holds -----------------------------------------------
  'getTransferHold': MethodCase((c, _) => c.getTransferHold('HOLDL1')),
  'getWithdrawalHoldSetting': MethodCase(
    (c, _) => c.getWithdrawalHoldSetting(),
  ),
  'speedUpTransfer.l1': MethodCase(
    (c, _) => c.speedUpTransfer('HOLDL1', _holdCode),
    responses: {..._ownerReads, '/console/stream/HOLDL1': _holdL1Doc},
  ),
  'speedUpTransfer.l2': MethodCase(
    (c, _) => c.speedUpTransfer('HOLDL2', _holdCode),
    responses: {..._ownerReads, '/console/stream/HOLDL2': _holdL2Doc},
  ),
  'cancelHeldTransfer': MethodCase(
    (c, _) => c.cancelHeldTransfer('HOLDL1'),
    responses: {'/console/stream/HOLDL1': _holdL1Doc},
  ),
  'setWithdrawalHold.on': MethodCase((c, _) => c.setWithdrawalHold(true)),
  'setWithdrawalHold.off': MethodCase(
    (c, _) => c.setWithdrawalHold(false),
    responses: _ownerReads,
  ),
  // Upper-case and duplicate ids pin the lower-casing and the dedupe.
  'learnKnownAddresses': MethodCase(
    (c, _) => c.learnKnownAddresses(
      ['AA' * 32, 'bb' * 32, 'aa' * 32],
      ledgerTransferUmids: ['cc' * 32],
    ),
  ),
  'learnKnownAddresses.signOnly': MethodCase(
    (c, _) => c.learnKnownAddresses(['bb' * 32]),
  ),

  // ---- G3: wallet check ---------------------------------------------------
  // The recorder answers nothing usable, so each ends at its first request.
  'quoteWalletCheck': MethodCase((c, _) => tolerate(c.quoteWalletCheck)),
  'quoteWalletCheck.deep': MethodCase(
    (c, _) => tolerate(
      () => c.quoteWalletCheck(
        depth: 'deep',
        size: 'medium',
        multisig: true,
        premium: true,
      ),
    ),
  ),
  'listWalletChecks': MethodCase((c, _) => tolerate(c.listWalletChecks)),
  'listWalletChecks.cursor': MethodCase(
    (c, _) => tolerate(
      () => c.listWalletChecks(limit: 5, cursor: '1700000000000.$_checkId'),
    ),
  ),
  'getWalletCheck': MethodCase(
    (c, _) => tolerate(() => c.getWalletCheck(_checkId)),
  ),
  'shareWalletCheck': MethodCase(
    (c, _) => tolerate(() => c.shareWalletCheck(_checkId)),
  ),
  'revokeWalletCheckShare': MethodCase(
    (c, _) => tolerate(() => c.revokeWalletCheckShare(_checkId)),
  ),
  'checkWallet': MethodCase(
    (c, _) =>
        tolerate(() => c.checkWallet(CheckWalletOptions(address: vecAddress))),
  ),

  // ---- G5: leaveTenant ----------------------------------------------------
  'leaveTenant': MethodCase((c, _) => c.leaveTenant()),
  'leaveTenant.tenantId': MethodCase(
    (c, _) => c.leaveTenant(tenantId: 'e' * 64),
  ),

  // ---- addKey: every role, scopes and spend policy -------------------------
  'addKey.offledger': MethodCase(
    (c, _) => c.addKey(
      vecPublicKey,
      role: KeyRole.offledger,
      scopes: ['invoices:create', 'webhooks:manage'],
    ),
  ),
  'addKey.offledger.noScopes': MethodCase(
    (c, _) => c.addKey(vecPublicKey, role: KeyRole.offledger),
  ),
  'addKey.proposer.policy': MethodCase(
    (c, _) => c.addKey(
      vecPublicKey,
      role: KeyRole.proposer,
      policy: SpendPolicy(
        coSignOver: '5000000',
        rules: {
          'TRX-NILE:#native': const AssetRule(
            perTxMax: '1000000',
            periodCap: '9000000',
            windowMs: 86400000,
          ),
        },
        recipients: [vecOther],
        assetsAllowlisted: true,
      ),
    ),
  ),
  'addKey.verifier': MethodCase(
    (c, _) => c.addKey(vecPublicKey, role: KeyRole.verifier),
  ),
  'addKey.dual.perAsset': MethodCase(
    (c, _) => c.addKey(
      vecPublicKey,
      role: KeyRole.dual,
      approvalThresholdPerAsset: {'TRX-NILE.#native': '0'},
    ),
  ),
  'addKey.readonly.scopes': MethodCase(
    (c, _) => c.addKey(
      vecPublicKey,
      role: KeyRole.readonly,
      scopes: ['webhooks:manage'],
      keyType: 'secp256k1',
    ),
  ),

  // ---- useApiKey / useOwnKey ----------------------------------------------
  // Which key signs an API request: apiKeyHeader is checked below. Wallet
  // checks are owner-only and ignore the attached key.
  'useApiKey.setWebhookUrl': MethodCase((c, _) {
    c.useApiKey(_apiKeyPair());
    return c.setWebhookUrl('https://example.test/hook');
  }),
  'useApiKey.quoteWalletCheck': MethodCase((c, _) {
    c.useApiKey(_apiKeyPair());
    return tolerate(c.quoteWalletCheck);
  }),
  'useOwnKey.setWebhookUrl': MethodCase((c, _) {
    c
      ..useApiKey(_apiKeyPair())
      ..useOwnKey();
    return c.setWebhookUrl('https://example.test/hook');
  }),
};

const _holdCode = 'abcd-efgh-jkmn-pqrs';
const _checkId = '0123456789abcdef0123456789abcdef';

/// This client's key listed at stake 100, so the owner-key gate passes. The
/// identity is not the hash of this key, so the gate reads the authorities.
const _ownerReads = {
  '/console/stream/$vecIdentity%3Astream':
      '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":100,"label":"owner"}]}',
  '/console/stream/$vecIdentity': '{"restrictions":{}}',
};

const _holdL1Doc =
    '{"toAddress":"$vecAddress","wallet":"WALLETSTREAM1","hold":{"id":"HOLDL1","kind":"l1",'
    '"reason":"new-address","state":"held","until":"2099-01-01T00:00:00.000Z","failedAttempts":1}}';
const _holdL2Doc =
    '{"to":"$vecOther","hold":{"id":"HOLDL2","kind":"l2","reason":"new-address",'
    '"state":"held","until":"2099-01-01T00:00:00.000Z","failedAttempts":0}}';

final Map<String, String> _orderProposalReads = {
  '/console/stream/PROPORDER':
      '{"kind":"swap-order","umid":"UMIDPROPOSE","identity":"$vecIdentity",'
      '"order":{"maker":"$vecIdentity","give":{"network":"TRX-NILE","token":"#native","amount":"1500000"},'
      '"want":{"network":"TRX-NILE","token":"#native","amount":"1500000"},"expire":1800000000000,"salt":"aa"},'
      '"sig":"SIG","orderHash":"ORDERHASH","proposedBy":"${'f' * 64}","at":"2026-10-02T12:00:00.000Z",'
      '"expiresAt":"2099-01-01T00:00:00.000Z","confirmations":{}}',
  '/console/stream/$vecIdentity%3Astream':
      '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":80,"label":"treasury"}]}',
  '/console/stream/$vecIdentity': '{"restrictions":{}}',
};

KeyPair _apiKeyPair() => KeyPair(
  type: 'secp256k1',
  privateKey: vecApiPrivateKey,
  publicKey: publicKeyFor(vecApiPrivateKey),
);

void main() {
  final vectors = loadVectors('requests.json');
  final identityPlaceholder = vectors['identityPlaceholder'] as String;
  final otherPlaceholder = vectors['otherIdentityPlaceholder'] as String;
  final recorded = (vectors['requests'] as List).cast<Map<String, dynamic>>();
  if (recorded.isEmpty) {
    throw StateError(
      'request vectors loaded but empty - a suite checking zero requests is worse than none',
    );
  }

  String substitute(String s) => s
      .replaceAll(vecIdentity, identityPlaceholder)
      .replaceAll(vecOther, otherPlaceholder);

  // The values that change every run are replaced, exactly as
  // generate-requests.ts does; everything else - names, ORDER, presence - is
  // the contract.
  Object? normaliseValue(Object? value, String key) {
    if (key == r'$sigs' && value is Map) {
      return {for (final name in value.keys) name: '{sig}'};
    }
    switch (key) {
      case r'$expire' || 'expire' || 'expireMs':
        return '{expire}';
      case 'salt':
        return '{salt}';
      case 'sig':
        return '{sig}';
      case 'orderHash':
        return '{orderHash}';
    }
    if (value is List) {
      return [for (final item in value) normaliseValue(item, '')];
    }
    if (value is Map) {
      return {
        for (final entry in value.entries)
          entry.key as String: normaliseValue(entry.value, entry.key as String),
      };
    }
    return value;
  }

  String normaliseBody(String body) {
    final Object? parsed;
    try {
      // jsonDecode builds LinkedHashMaps, so key ORDER survives the parse.
      parsed = jsonDecode(substitute(body));
    } on FormatException {
      return body;
    }
    return al.canonicalJson(normaliseValue(parsed, ''));
  }

  final byMethod = <String, List<Map<String, dynamic>>>{};
  for (final r in recorded) {
    byMethod.putIfAbsent(r['method'] as String, () => []).add(r);
  }
  final cases = requestCases();

  test(
    'every recorded method is driven, nothing unrecorded is, and no unported entry is stale',
    () {
      expect(
        guardProblems(
          byMethod.keys.toSet(),
          cases.keys.toSet(),
          unportedMethods,
        ),
        isEmpty,
      );
    },
  );

  test('the guard fails on each kind of drift', () {
    const recorded = {'a', 'b', 'c'};
    // In step: a and b driven, c listed as unported.
    expect(guardProblems(recorded, {'a', 'b'}, {'c': 'why'}), isEmpty);
    // A recorded method neither driven nor listed.
    expect(guardProblems(recorded, {'a', 'b'}, const {}), hasLength(1));
    // A case for a method requests.json does not record.
    expect(
      guardProblems(recorded, {'a', 'b', 'x'}, {'c': 'why'}),
      hasLength(1),
    );
    // A stale unported entry: no longer recorded.
    expect(
      guardProblems(recorded, {'a', 'b'}, {'c': 'why', 'gone': 'why'}),
      hasLength(1),
    );
    // A stale unported entry: ported and driven after all.
    expect(
      guardProblems(recorded, {'a', 'b', 'c'}, {'c': 'why'}),
      hasLength(1),
    );
  });

  for (final entry in byMethod.entries) {
    final tc = cases[entry.key];
    if (tc == null) continue;
    test(entry.key, () async {
      final rec = Recorder(tc.responses);
      await tc.run(vectorClient(rec), rec);
      // Deduplicated exactly as generate-requests.ts deduplicates: a
      // repeated identical request (an l2 speed-up's second hold read, a
      // read-back after a write) is recorded once there.
      final seen = <String>{};
      rec.requests.retainWhere(
        (r) => seen.add(
          // The signing key's value too: two requests that differ only in
          // which key signed them must not collapse.
          '${r.verb} ${r.base} ${r.path} ${r.body.isEmpty ? '' : normaliseBody(r.body)} ${r.headers} ${r.headerValues['x-varnir-api-key'] ?? ''}',
        ),
      );
      final want = entry.value;
      expect(
        [for (final r in rec.requests) '${r.verb} ${substitute(r.path)}'],
        [for (final w in want) '${w['verb']} ${w['path']}'],
        reason: 'the requests issued differ from the vector',
      );
      for (var i = 0; i < want.length; i++) {
        final got = rec.requests[i];
        final w = want[i];
        expect(
          '${got.verb} ${substitute(got.path)} (${got.base})',
          '${w['verb']} ${w['path']} (${w['base']})',
          reason: 'request $i',
        );
        final wantBody = w['body'] == null
            ? ''
            : normaliseBody(al.canonicalJson(w['body']));
        final gotBody = got.body.isEmpty ? '' : normaliseBody(got.body);
        expect(
          gotBody,
          wantBody,
          reason:
              'request $i (${w['verb']} ${w['path']}) body - field order is the signed message',
        );
        final wantHeaders = [
          for (final h in (w['headers'] as List? ?? const []))
            (h as String).toLowerCase(),
        ]..sort();
        final apiKeyHeader = w['apiKeyHeader'];
        if (apiKeyHeader != null) {
          final sent = got.headerValues['x-varnir-api-key'];
          expect(
            sent == vectorClient(rec).publicKey
                ? '{ownKey}'
                : sent == publicKeyFor(vecApiPrivateKey)
                ? '{apiKey}'
                : sent,
            apiKeyHeader,
            reason: 'request $i signs with the wrong key',
          );
        }
        // A node read names its own User-Agent on purpose (Cloudflare refuses
        // a default agent); the reference's fetch adds its agent itself.
        final gotHeaders = w['path'] == '/a/stream'
            ? [
                for (final h in got.headers)
                  if (h != 'user-agent') h,
              ]
            : got.headers;
        expect(
          gotHeaders,
          wantHeaders,
          reason:
              'request $i headers - a missing signature is a 401, an added header on a GET is a CORS preflight',
        );
      }
    });
  }

  test(
    'a ref outside 1-256 characters is refused before any request',
    () async {
      final rec = Recorder();
      final c = vectorClient(rec);
      await expectLater(
        c.send(chain: 'niles', to: vecOther, amount: '1.5', ref: 'x' * 257),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.code,
            'code',
            VarnirErrorCode.validation,
          ),
        ),
      );
      await expectLater(
        c.transferOnLedger(
          chain: 'niles',
          to: vecOther,
          amount: '1.5',
          ref: 'x' * 257,
        ),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.code,
            'code',
            VarnirErrorCode.validation,
          ),
        ),
      );
      expect(rec.requests, isEmpty);
    },
  );

  test(
    'a transfer proposal without a stored recipient is refused before sending',
    () async {
      final rec = Recorder({
        '/console/stream/PROPXFER':
            '{"requiresTreasury":true,"umid":"UMIDRAISE","entry":"transfer",'
            '"request":{"\$stream":"$vecIdentity","network":"TRX-NILE","token":"#native","amount":"1500000"},'
            '"proposedBy":"${'f' * 64}","expiresAt":"2099-01-01T00:00:00.000Z"}',
      });
      await expectLater(
        vectorClient(rec).confirmTransfer('PROPXFER'),
        throwsA(
          isA<VarnirError>()
              .having((e) => e.code, 'code', VarnirErrorCode.validation)
              .having(
                (e) => e.message,
                'message',
                contains(
                  'proposal predates recipient storage; void and resubmit',
                ),
              ),
        ),
      );
      expect(rec.requests.where((r) => r.verb == 'POST'), isEmpty);
    },
  );

  test(
    'R2: a confirm names the escrowed tenancy fee shard on \$o.tenant (held only)',
    () async {
      final shard = '5' * 64;
      for (final (state, named) in [('held', true), ('paid', false)]) {
        final rec = Recorder({
          '/console/stream/PROPXFER':
              '{"requiresTreasury":true,"umid":"UMIDRAISE","entry":"transfer",'
              '"request":{"\$stream":"$vecIdentity","network":"TRX-NILE","token":"#native","amount":"1500000"},'
              '"recipient":{"stream":"${'c' * 64}"},"tenantFee":{"state":"$state","shard":"$shard","fee":"12"},'
              '"proposedBy":"${'f' * 64}","expiresAt":"2099-01-01T00:00:00.000Z"}',
          '/console/stream/$vecIdentity%3Astream':
              '{"authorities":[{"public":"$vecOwnWireKey","type":"secp256k1","stake":80,"label":"treasury"}]}',
          '/console/stream/$vecIdentity': '{"restrictions":{}}',
        });
        await vectorClient(rec).confirmTransfer('PROPXFER');
        final body = rec.requests.lastWhere((r) => r.verb == 'POST').body;
        final o = (jsonDecode(body) as Map)[r'$tx'][r'$o'] as Map;
        expect(
          o.keys.toList(),
          named ? ['approved', 'to', 'tenant'] : ['approved', 'to'],
          reason: state,
        );
        if (named) expect(o['tenant'], {r'$stream': shard});
      }
    },
  );
}
