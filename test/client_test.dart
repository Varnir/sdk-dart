// What requests.json CANNOT pin: writes that follow a method's first request
// (the recorder stopped there), send routing, payout speed and the guards
// that refuse before anything goes out. Ported from the Go SDK's
// unrecorded, send_routing and send_speed tests, which port the
// reference's own send-routing.test.ts and send-speed.test.ts.
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:varnir/src/client.dart'
    show invoiceWalletRetryDelay, withdrawalSpeedRetryDelay;
import 'package:varnir/varnir.dart';

import 'support.dart';

const _expire = 1800000000000;
final _recipient = 'f' * 64;

final _isValidation = isA<VarnirError>().having(
  (e) => e.code,
  'code',
  VarnirErrorCode.validation,
);

List<Captured> _ledgerPosts(Recorder rec) => [
  for (final r in rec.requests)
    if (r.verb == 'POST' && r.body.contains(r'$tx')) r,
];

Map<String, dynamic> _tx(Captured post) =>
    (jsonDecode(post.body) as Map<String, dynamic>)[r'$tx']
        as Map<String, dynamic>;

Object? _at(Object? value, List<String> keys) {
  for (final k in keys) {
    if (value is! Map) return null;
    value = value[k];
  }
  return value;
}

void main() {
  group('createScannerInvoice with newWallets', () {
    const sepAddress = '0x52908400098527886E0F7030069857D2E4169EE7';
    Recorder walletRecorder() => Recorder({
      '/pregen-pool/claim/sep/':
          '{"id":"WSEP","address":"$sepAddress","key_method":"standard"}',
      '/pregen-pool/claim/niles/':
          '{"id":"WNILE","address":"$vecAddress","key_method":"standard"}',
      '/api/invoices': '{"id":"INV1","url":"/pay/INV1"}',
    });

    test(
      'one new wallet per distinct chain, then newWallets: true last',
      () async {
        final rec = walletRecorder();
        final invoice = await vectorClient(rec).createScannerInvoice(
          // 'SEP' is sep's ledger code: the same chain, so one wallet.
          newWallets: const NewInvoiceWallets(chains: ['sep', 'niles', 'SEP']),
          name: 'Invoice 1',
          amount: '1.5',
          currency: 'USDT',
        );
        final claims = [
          for (final r in rec.requests)
            if (r.path.startsWith('/pregen-pool/claim/')) r.path,
        ];
        expect(claims, hasLength(2));
        expect(claims[0], startsWith('/pregen-pool/claim/sep/'));
        expect(claims[0], endsWith('/standard?identity=$vecIdentity'));
        expect(claims[1], startsWith('/pregen-pool/claim/niles/'));
        // ONE AssignOwner for both wallets, in chain order.
        final assigns = _ledgerPosts(rec);
        expect(assigns, hasLength(1));
        expect(_tx(assigns.single)[r'$o'], {
          'wallet': {r'$stream': 'WSEP'},
          'wallet2': {r'$stream': 'WNILE'},
        });
        expect(_tx(assigns.single)[r'$i'], {
          'owner': {r'$stream': vecIdentity, 'personal': true},
        });
        final post = rec.requests.last;
        expect('$post', 'POST /api/invoices');
        expect(
          post.body,
          '{"owner":"$vecIdentity","walletIds":["WSEP","WNILE"],'
          '"name":"Invoice 1","amount":"1.5","currency":"USDT","newWallets":true}',
        );
        expect([for (final w in invoice.wallets!) w.id], ['WSEP', 'WNILE']);
        expect(invoice.wallets![0].address, sepAddress);
      },
    );

    test(
      'a wallet the API has not indexed yet is retried, re-signed',
      () async {
        final saved = invoiceWalletRetryDelay;
        invoiceWalletRetryDelay = const Duration(milliseconds: 1);
        addTearDown(() => invoiceWalletRetryDelay = saved);
        final rec = walletRecorder();
        var posts = 0;
        rec.intercept = (request) async {
          if (request.url.path != '/api/invoices') return null;
          posts++;
          if (posts > 1) return null;
          return http.Response(
            '{"error":"Every wallet must belong to this identity."}',
            400,
            headers: {'content-type': 'application/json'},
          );
        };
        final invoice = await vectorClient(rec).createScannerInvoice(
          newWallets: const NewInvoiceWallets(chains: ['niles']),
          name: 'Invoice 1',
          amount: '1.5',
        );
        expect(posts, 2);
        expect(invoice.id, 'INV1');
        expect([for (final w in invoice.wallets!) w.id], ['WNILE']);
        final sent = [
          for (final r in rec.requests)
            if (r.path == '/api/invoices') r,
        ];
        // The intercepted refusal is not recorded; the retry is, with the
        // same body.
        expect(sent.single.body, contains('"newWallets":true'));
      },
    );

    // The ledger's answers to each AssignOwner, in turn: a refusal message,
    // or null to commit. Claims hand out a fresh id each time (W1, W2...).
    ({List<Map<String, dynamic>> assigns, List<String> claims}) refuseAssigns(
      Recorder rec,
      List<String?> answers,
    ) {
      final assigns = <Map<String, dynamic>>[];
      final claims = <String>[];
      rec.intercept = (request) async {
        if (request.url.path.startsWith('/pregen-pool/claim/')) {
          final id = 'W${claims.length + 1}';
          claims.add(id);
          return http.Response(
            '{"id":"$id","address":"$vecAddress","key_method":"standard"}',
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        // The ledger is the bare gateway origin: path '' (or '/').
        if (request.method != 'POST' || request.url.path.length > 1) {
          return null;
        }
        assigns.add(
          (jsonDecode(request.body) as Map<String, dynamic>)[r'$tx']
              as Map<String, dynamic>,
        );
        final refusal = assigns.length <= answers.length
            ? answers[assigns.length - 1]
            : null;
        if (refusal == null) return null;
        return http.Response(
          jsonEncode({
            r'$summary': {
              'commit': 0,
              'errors': [refusal],
            },
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      };
      return (assigns: assigns, claims: claims);
    }

    test(
      'a "Key already assigned" refusal is retried with fresh claims',
      () async {
        final rec = walletRecorder();
        final seen = refuseAssigns(rec, ['Key already assigned']);
        final invoice = await vectorClient(rec).createScannerInvoice(
          newWallets: const NewInvoiceWallets(chains: ['sep', 'niles']),
          name: 'Invoice 1',
          amount: '1.5',
          currency: 'USDT',
        );
        expect(seen.claims, ['W1', 'W2', 'W3', 'W4']);
        expect(seen.assigns, hasLength(2));
        expect(seen.assigns[0][r'$o'], {
          'wallet': {r'$stream': 'W1'},
          'wallet2': {r'$stream': 'W2'},
        });
        expect(seen.assigns[1][r'$o'], {
          'wallet': {r'$stream': 'W3'},
          'wallet2': {r'$stream': 'W4'},
        });
        expect([for (final w in invoice.wallets!) w.id], ['W3', 'W4']);
        expect([for (final w in invoice.wallets!) w.chain], ['sep', 'niles']);
      },
    );

    test('three "Key already assigned" refusals give up with it', () async {
      final rec = walletRecorder();
      final seen = refuseAssigns(rec, [
        'Key already assigned',
        'key already assigned',
        'KEY ALREADY ASSIGNED: W5',
      ]);
      await expectLater(
        vectorClient(rec).createScannerInvoice(
          newWallets: const NewInvoiceWallets(chains: ['niles']),
          name: 'Invoice 1',
          amount: '1.5',
        ),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.message,
            'message',
            'KEY ALREADY ASSIGNED: W5',
          ),
        ),
      );
      expect(seen.assigns, hasLength(3));
      expect(rec.requests.where((r) => r.path == '/api/invoices'), isEmpty);
    });

    test('any other AssignOwner refusal is not retried', () async {
      final rec = walletRecorder();
      final seen = refuseAssigns(rec, ['Input Signature Incorrect']);
      await expectLater(
        vectorClient(rec).createScannerInvoice(
          newWallets: const NewInvoiceWallets(chains: ['niles']),
          name: 'Invoice 1',
          amount: '1.5',
        ),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.message,
            'message',
            'Input Signature Incorrect',
          ),
        ),
      );
      expect(seen.assigns, hasLength(1));
      expect(seen.claims, ['W1']);
    });

    test('existing wallets are never retried', () async {
      final rec = walletRecorder();
      var posts = 0;
      rec.intercept = (request) async {
        posts++;
        return http.Response(
          '{"error":"Every wallet must belong to this identity."}',
          400,
          headers: {'content-type': 'application/json'},
        );
      };
      await expectLater(
        vectorClient(rec).createScannerInvoice(
          wallets: ['W1'],
          name: 'Invoice 1',
          amount: '1.5',
        ),
        throwsA(isA<VarnirError>()),
      );
      expect(posts, 1);
    });

    test('the key method reaches the claim', () async {
      final rec = walletRecorder();
      await vectorClient(rec).createScannerInvoice(
        newWallets: const NewInvoiceWallets(
          chains: ['niles'],
          keyMethod: 'mpc-tss',
        ),
        name: 'Invoice 1',
        amount: '1.5',
      );
      expect(
        rec.requests.first.path,
        endsWith('/mpc-tss?identity=$vecIdentity'),
      );
    });

    test('no newWallets key when existing wallets are used', () async {
      final rec = walletRecorder();
      final invoice = await vectorClient(
        rec,
      ).createScannerInvoice(wallets: ['W1'], name: 'Invoice 1', amount: '1.5');
      expect(rec.requests.map((r) => '$r'), ['POST /api/invoices']);
      expect(
        rec.requests.single.body,
        '{"owner":"$vecIdentity","walletIds":["W1"],'
        '"name":"Invoice 1","amount":"1.5","currency":"native"}',
      );
      expect(invoice.wallets, isNull);
    });

    test('native with two chains is refused before any wallet', () async {
      final rec = walletRecorder();
      await expectLater(
        vectorClient(rec).createScannerInvoice(
          newWallets: const NewInvoiceWallets(chains: ['sep', 'niles']),
          name: 'Invoice 1',
          amount: '1.5',
        ),
        throwsA(
          _isValidation.having(
            (e) => e.message,
            'message',
            contains('A native-coin invoice belongs to one network'),
          ),
        ),
      );
      expect(rec.requests, isEmpty);
    });

    test(
      'wallets and newWallets together, or no chains, are refused',
      () async {
        final rec = walletRecorder();
        await expectLater(
          vectorClient(rec).createScannerInvoice(
            wallets: ['W1'],
            newWallets: const NewInvoiceWallets(chains: ['niles']),
            name: 'Invoice 1',
            amount: '1.5',
          ),
          throwsA(_isValidation),
        );
        await expectLater(
          vectorClient(rec).createScannerInvoice(
            newWallets: const NewInvoiceWallets(chains: []),
            name: 'Invoice 1',
            amount: '1.5',
          ),
          throwsA(_isValidation),
        );
        expect(rec.requests, isEmpty);
      },
    );
  });

  group('shapes the recorder could not reach', () {
    test('confirm and void match the reference', () {
      const contract = '$vecTransferContract@1';
      final confirm = al.canonicalJson(
        confirmTransferTx(
          identity: vecIdentity,
          proposalId: 'PROP123',
          network: 'TRX-NILE',
          token: '#native',
          amount: '1500000',
          to: vecAddress,
          contract: contract,
          namespace: 'varnir',
          expire: _expire,
        ),
      );
      expect(
        confirm,
        '{"\$contract":"$contract","\$namespace":"varnir","\$entry":"sign","\$i":{"owner":'
        '{"\$stream":"$vecIdentity","network":"TRX-NILE","token":"#native","amount":"1500000","to":"$vecAddress"}},'
        '"\$o":{"approved":{"\$stream":"PROP123"}},"\$r":{},"\$expire":1800000000000}',
      );
      final voided = al.canonicalJson(
        voidTransferTx(
          identity: vecIdentity,
          proposalId: 'PROP123',
          contract: contract,
          namespace: 'varnir',
          expire: _expire,
        ),
      );
      expect(
        voided,
        '{"\$contract":"$contract","\$namespace":"varnir","\$entry":"void","\$i":{"owner":'
        '{"\$stream":"$vecIdentity"}},"\$o":{"proposal":{"\$stream":"PROP123"}},"\$r":{},"\$expire":1800000000000}',
      );
      expect(voided, isNot(contains('approved')));
    });

    test('createWallet assigns ownership itself after a claim', () async {
      final rec = Recorder({
        '/pregen-pool/claim':
            '{"id":"W1","address":"$vecAddress","key_method":"standard"}',
      });
      final wallet = await vectorClient(rec).createWallet('niles');
      expect(
        [wallet.id, wallet.address, wallet.chain],
        ['W1', vecAddress, 'niles'],
      );
      expect(rec.requests.map((r) => '$r'), [
        'GET /pregen-pool/claim/niles/trx/standard?identity=$vecIdentity',
        'POST /',
      ]);
      final envelope = jsonDecode(rec.requests[1].body) as Map<String, dynamic>;
      expect((envelope[r'$sigs'] as Map).keys, [vecIdentity]);
      final tx = Map<String, dynamic>.of(
        envelope[r'$tx'] as Map<String, dynamic>,
      )..[r'$expire'] = 0;
      expect(
        al.canonicalJson(tx),
        '{"\$contract":"$vecAssignContract@1","\$namespace":"varnir",'
        '"\$i":{"owner":{"\$stream":"$vecIdentity","personal":true}},"\$o":{"wallet":{"\$stream":"W1"}},"\$expire":0}',
      );
    });

    test('createWallet stops at the first gateway on a plan refusal', () async {
      const refusal = 'The Free plan allows 1 Standard wallet on SEP.';
      final rec = Recorder({
        '/pregen-pool/claim':
            '{"code":"plan_limit","over":true,"error":"$refusal"}',
      });
      final c = VarnirClient(
        VarnirClientOptions(
          identity: vecIdentity,
          privateKey: vecPrivateKey,
          gateways: const [vecGateway, 'https://gateway2.test'],
          assignOwnerContract: vecAssignContract,
          httpClient: rec.client,
        ),
      );
      await expectLater(
        c.createWallet('niles'),
        throwsA(
          isA<VarnirError>()
              .having((e) => e.code, 'code', VarnirErrorCode.planLimit)
              .having((e) => e.message, 'message', refusal),
        ),
      );
      expect(rec.requests, hasLength(1));
    });

    test('a per-asset threshold keeps the caller\'s order', () {
      const contract = '$vecKeysContract@1';
      String build(Map<String, String> rules) => al.canonicalJson(
        setApprovalThresholdTx(
          identity: vecIdentity,
          threshold: rules,
          contract: contract,
          namespace: 'varnir',
          expire: _expire,
        ),
      );
      final forward = build({'TRX-NILE': '1000000', 'SEP': '-1'});
      expect(
        forward,
        '{"\$contract":"$contract","\$namespace":"varnir","\$i":{"owner":'
        '{"\$stream":"$vecIdentity","treasury":{"TRX-NILE":"1000000","SEP":"-1"}}},"\$expire":1800000000000}',
      );
      expect(build({'SEP': '-1', 'TRX-NILE': '1000000'}), isNot(forward));
    });
  });

  group('refusals before anything is sent', () {
    test('a :volatile stream is never read', () async {
      final rec = Recorder();
      await expectLater(
        vectorClient(rec).getTransferProposal('$vecIdentity:volatile.minigate'),
        throwsA(
          isA<VarnirError>().having(
            (e) => e.message,
            'message',
            contains('key-share'),
          ),
        ),
      );
      expect(rec.requests, isEmpty);
    });

    test(
      'API methods refuse without an apiBaseUrl, naming the option',
      () async {
        final rec = Recorder();
        await expectLater(
          vectorClient(rec, apiBaseUrl: null).listInvoices(),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.message,
              'message',
              contains('apiBaseUrl'),
            ),
          ),
        );
        expect(rec.requests, isEmpty);
      },
    );

    test('an unsigned swap is refused', () async {
      final rec = Recorder();
      final c = vectorClient(rec);
      const maker = SwapLeg(
        identity: vecIdentity,
        chain: 'niles',
        amount: '1.5',
      );
      const taker = SwapLeg(identity: vecOther, chain: 'niles', amount: '1.5');
      final swap = await c.buildSwap(maker: maker, taker: taker);
      rec.reset();
      await expectLater(c.submitSwap(swap), throwsA(_isValidation));
      expect(rec.requests, isEmpty);
      await c.submitSwap(c.signSwap(swap));
    });

    test(
      'listTokens refuses without a registry stream, naming the option',
      () async {
        final rec = Recorder();
        final c = VarnirClient(
          VarnirClientOptions(
            identity: vecIdentity,
            privateKey: vecPrivateKey,
            gateways: const [vecGateway],
            httpClient: rec.client,
          ),
        );
        await expectLater(
          c.listTokens(),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.message,
              'message',
              contains('tokenRegistryStream'),
            ),
          ),
        );
        expect(rec.requests, isEmpty);
      },
    );
  });

  group('held transfers', () {
    test('a held transfer is not reported as settled', () async {
      const proposal = 'PROPOSAL-STREAM-1';
      final rec = Recorder({
        '/':
            '{"\$summary":{"commit":1,"errors":[]},"\$umid":"UMID-HELD","\$streams":{"new":[{"id":"$proposal"}]}}',
        '/console/stream/$proposal':
            '{"requiresTreasury":true,"umid":"UMID-HELD",'
            '"request":{"network":"TRX-NILE","token":"#native","amount":"1500000","to":"$vecAddress"},'
            '"expiresAt":"2099-01-01T00:00:00Z"}',
        '/wallets/by-address/TRX-NILE/$vecAddress': notFoundFixture,
      });
      final res = await vectorClient(
        rec,
      ).send(chain: 'niles', to: vecAddress, amount: '1.5');
      expect(res.settled, isFalse);
      expect(res.held, isTrue);
      expect(res.proposalId, proposal);
      // A real umid for a transaction that moved nothing - the trap.
      expect(res.umid, 'UMID-HELD');
    });

    test('an ordinary send is settled even though it creates streams', () async {
      final rec = Recorder({
        '/':
            r'{"$summary":{"commit":1,"errors":[]},"$umid":"UMID-SENT","$streams":{"new":[{"id":"ORDINARY-STREAM"}]}}',
        '/console/stream/ORDINARY-STREAM': '{"requiresTreasury":false}',
        '/wallets/by-address/TRX-NILE/$vecAddress': notFoundFixture,
      });
      final res = await vectorClient(
        rec,
      ).send(chain: 'niles', to: vecAddress, amount: '1.5');
      expect(res.settled, isTrue);
      expect(res.held, isFalse);
    });
  });

  group('send routing', () {
    // Answers the wallet lookup; everything else falls through to the
    // recorder's fixtures.
    Recorder routed({
      int status = 404,
      String body = '{"status":404,"error":"not found"}',
      bool fail = false,
    }) {
      final rec = Recorder();
      rec.intercept = (request) async {
        if (!request.url.path.contains('/wallets/by-address/')) return null;
        rec.requests.add(
          Captured('GET', 'gateway', request.url.path, '', const []),
        );
        if (fail) {
          throw http.ClientException(
            'connection closed (simulated)',
            request.url,
          );
        }
        return http.Response(body, status);
      };
      return rec;
    }

    int lookups(Recorder rec) => rec.requests
        .where((r) => r.path.contains('/wallets/by-address/'))
        .length;

    test('1: an identity settles on the ledger with no lookup', () async {
      final rec = routed();
      final res = await vectorClient(
        rec,
      ).send(chain: 'niles', to: _recipient, amount: '1');
      final tx = _tx(_ledgerPosts(rec).single);
      expect(tx[r'$entry'], 'transfer');
      expect(_at(tx, [r'$o', 'to', r'$stream']), _recipient);
      expect(_at(tx, [r'$o', 'to', 'wallet']), isNull);
      expect(lookups(rec), 0);
      expect(res.settledOn, 'ledger');
    });

    test('2: a resolvable address settles on the ledger', () async {
      final rec = routed(status: 200, body: '{"id":"W","owner":"B"}');
      final res = await vectorClient(rec).send(
        chain: 'niles',
        to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
        amount: '1',
      );
      final tx = _tx(_ledgerPosts(rec).single);
      expect(tx[r'$entry'], 'transfer');
      expect(_at(tx, [r'$o', 'to', r'$stream']), 'B');
      expect(_at(tx, [r'$o', 'to', 'wallet']), 'W');
      expect(
        _at(tx, [r'$i', 'owner', 'toAddress']),
        'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
      );
      expect(res.settledOn, 'ledger');
    });

    test('3: a 404 lookup falls back to L1', () async {
      final rec = routed();
      final res = await vectorClient(rec).send(
        chain: 'niles',
        to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
        amount: '1',
      );
      final tx = _tx(_ledgerPosts(rec).single);
      expect(tx[r'$entry'], 'sign');
      expect(
        _at(tx, [r'$i', 'owner', 'to']),
        'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
      );
      expect(res.settledOn, 'l1');
    });

    test('4: an unassigned pool wallet falls back to L1', () async {
      final rec = routed(status: 200, body: '{"owner":null}');
      final res = await vectorClient(rec).send(
        chain: 'niles',
        to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
        amount: '1',
      );
      expect(_tx(_ledgerPosts(rec).single)[r'$entry'], 'sign');
      expect(res.settledOn, 'l1');
    });

    test('5: Settlement.l1 skips the lookup entirely', () async {
      final rec = routed(status: 200, body: '{"id":"W","owner":"B"}');
      final res = await vectorClient(rec).send(
        chain: 'niles',
        to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
        amount: '1',
        settlement: Settlement.l1,
      );
      expect(_tx(_ledgerPosts(rec).single)[r'$entry'], 'sign');
      expect(lookups(rec), 0);
      expect(res.settledOn, 'l1');
    });

    test(
      '6: Settlement.ledger with no route refuses and sends nothing',
      () async {
        final rec = routed();
        await expectLater(
          vectorClient(rec).send(
            chain: 'niles',
            to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
            amount: '1',
            settlement: Settlement.ledger,
          ),
          throwsA(
            _isValidation.having(
              (e) => e.message,
              'message',
              "TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH is not a Varnir identity or wallet on niles, and settlement 'ledger' does not allow L1",
            ),
          ),
        );
        expect(_ledgerPosts(rec), isEmpty);
      },
    );

    test('7: auto falls back to L1 when the lookup itself fails', () async {
      final rec = routed(fail: true);
      final res = await vectorClient(rec).send(
        chain: 'niles',
        to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
        amount: '1',
      );
      expect(_tx(_ledgerPosts(rec).single)[r'$entry'], 'sign');
      expect(res.settledOn, 'l1');
    });

    test('7: Settlement.ledger never downgrades on a lookup outage', () async {
      final rec = routed(fail: true);
      await expectLater(
        vectorClient(rec).send(
          chain: 'niles',
          to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
          amount: '1',
          settlement: Settlement.ledger,
        ),
        throwsA(anything),
      );
      expect(_ledgerPosts(rec), isEmpty);
    });

    Recorder recovered({required bool onlyFirst}) {
      final rec = routed(status: 200, body: '{"id":"W","owner":"B"}');
      final lookup = rec.intercept!;
      var posts = 0;
      rec.intercept = (request) async {
        final answer = await lookup(request);
        if (answer != null) return answer;
        // Node reads (the own-stream read, tag-free fees B7) are not ledger posts.
        if (request.method != 'POST' || request.url.path == '/a/stream') {
          return null;
        }
        posts++;
        rec.requests.add(
          Captured(
            'POST',
            'gateway',
            '/',
            utf8.decode(request.bodyBytes),
            const [],
          ),
        );
        final refuse = !onlyFirst || posts == 1;
        return http.Response(
          jsonEncode({
            r'$umid': 'umid-$posts',
            r'$summary': {
              'commit': refuse ? 0 : 1,
              'errors': refuse
                  ? ['Identity recovered - new identity is ${'c' * 64}']
                  : [],
            },
          }),
          200,
        );
      };
      return rec;
    }

    test('8: auto falls back to L1 when the owner was recovered', () async {
      final rec = recovered(onlyFirst: true);
      final res = await vectorClient(rec).send(
        chain: 'niles',
        to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
        amount: '1',
      );
      final posts = _ledgerPosts(rec);
      expect(posts, hasLength(2));
      expect(_tx(posts[0])[r'$entry'], 'transfer');
      expect(_tx(posts[1])[r'$entry'], 'sign');
      expect(res.settledOn, 'l1');
    });

    test(
      '8: Settlement.ledger rethrows the recovered-identity refusal',
      () async {
        final rec = recovered(onlyFirst: false);
        await expectLater(
          vectorClient(rec).send(
            chain: 'niles',
            to: 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH',
            amount: '1',
            settlement: Settlement.ledger,
          ),
          throwsA(
            isA<VarnirError>().having(
              (e) => e.message,
              'message',
              contains('Identity recovered'),
            ),
          ),
        );
        expect(_ledgerPosts(rec), hasLength(1));
      },
    );

    test('getChecked advances past a 404 to the next gateway', () async {
      final client = MockClient(
        (request) async => request.url.host == 'a.test'
            ? http.Response('{"status":404,"error":"not found"}', 404)
            : http.Response('{"id":"W","owner":"B"}', 200),
      );
      final raw = await Transport([
        'http://a.test',
        'http://b.test',
      ], httpClient: client).getChecked('/wallets/by-address/TRX-NILE/0xdead');
      expect(raw, contains('"owner":"B"'));
    });

    test(
      'getChecked surfaces the LAST status once every gateway has failed',
      () async {
        final client = MockClient(
          (request) async => request.url.host == 'a.test'
              ? http.Response('', 500)
              : http.Response('{"status":404,"error":"not found"}', 404),
        );
        await expectLater(
          Transport(
            ['http://a.test', 'http://b.test'],
            httpClient: client,
          ).getChecked('/wallets/by-address/TRX-NILE/0xdead'),
          throwsA(
            isA<GatewayHttpError>().having((e) => e.status, 'status', 404),
          ),
        );
      },
    );
  });

  group('payout speed', () {
    const speedUmid =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const speedProposal =
        'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    const routeTag = 'POST /api/withdrawals/speed';

    late Duration savedDelay;
    setUp(() {
      savedDelay = withdrawalSpeedRetryDelay;
      withdrawalSpeedRetryDelay = const Duration(milliseconds: 5);
    });
    tearDown(() => withdrawalSpeedRetryDelay = savedDelay);

    // Replies to /api/withdrawals/speed in order (the last one repeats): an
    // HTTP status, or null for a network error.
    Future<({SendResult result, Recorder rec, List<http.Request> calls})>
    sendWithSpeed(
      String to, {
      PayoutSpeed? speed,
      List<int?> replies = const [200],
      Map<String, String> ledger = const {},
      String? apiBaseUrl = vecApiBase,
    }) async {
      final rec = Recorder({
        '/wallets/by-address/TRX-NILE/$vecAddress': notFoundFixture,
        '/':
            '{"\$umid":"$speedUmid","\$summary":{"commit":1},"\$streams":{"new":[],"updated":[]}}',
        ...ledger,
      });
      final calls = <http.Request>[];
      rec.intercept = (request) async {
        if (request.url.path != '/api/withdrawals/speed') return null;
        calls.add(request);
        final reply =
            replies[calls.length - 1 < replies.length
                ? calls.length - 1
                : replies.length - 1];
        if (reply == null) {
          throw http.ClientException('scanner down (simulated)', request.url);
        }
        return http.Response('{"ok":true}', reply);
      };
      // The identity this key actually onboarded, so the "own onboarding
      // key" check is the route's real computeIdentity comparison.
      final own = computeIdentity(publicKeyFor(vecPrivateKey));
      final result = await vectorClient(
        rec,
        identity: own,
        apiBaseUrl: apiBaseUrl,
      ).send(chain: 'niles', to: to, amount: '1', speed: speed);
      return (result: result, rec: rec, calls: calls);
    }

    test('omitted defaults to economy and sends nothing extra', () async {
      final run = await sendWithSpeed(vecAddress);
      expect(run.result.settledOn, 'l1');
      expect(run.result.umid, speedUmid);
      expect(run.result.speed, PayoutSpeed.economy);
      expect(run.result.speedRecorded, isNull);
      expect(run.calls, isEmpty);
    });

    test(
      'an explicit speed is recorded once, signed by the onboarding key',
      () async {
        for (final speed in PayoutSpeed.values) {
          final run = await sendWithSpeed(vecAddress, speed: speed);
          expect(run.result.speed, speed);
          expect(run.result.speedRecorded, isTrue);
          final call = run.calls.single;
          expect(
            '${call.method} ${call.url}',
            'POST $vecApiBase/api/withdrawals/speed',
          );
          final body = utf8.decode(call.bodyBytes);
          expect(body, '{"umid":"$speedUmid","speed":"${speed.name}"}');
          expect(call.headers['content-type'], 'application/json');

          final publicKey = call.headers['X-Varnir-Api-Key']!;
          final timestamp = call.headers['X-Varnir-Timestamp']!;
          final signature = call.headers['X-Varnir-Signature']!;
          expect(publicKey, publicKeyFor(vecPrivateKey));
          final ms = int.parse(timestamp);
          expect(
            (DateTime.now().millisecondsSinceEpoch - ms).abs(),
            lessThan(60000),
          );
          expect(
            verifyPayload('$routeTag\n$timestamp\n$body', signature, publicKey),
            isTrue,
          );
          expect(
            verifyPayload(
              'POST /api/invoices\n$timestamp\n$body',
              signature,
              publicKey,
            ),
            isFalse,
          );

          final posts = _ledgerPosts(run.rec);
          expect(posts, hasLength(1));
          expect(
            posts.single.body,
            isNot(contains('speed')),
            reason: 'the speed is never signed into the \$tx',
          );
        }
      },
    );

    test('retries once on a 503', () async {
      var run = await sendWithSpeed(
        vecAddress,
        speed: PayoutSpeed.instant,
        replies: [503, 200],
      );
      expect(run.calls, hasLength(2));
      expect(run.result.speedRecorded, isTrue);
      expect(
        utf8.decode(run.calls[1].bodyBytes),
        utf8.decode(run.calls[0].bodyBytes),
      );

      run = await sendWithSpeed(
        vecAddress,
        speed: PayoutSpeed.instant,
        replies: [503],
      );
      expect(run.calls, hasLength(2));
      expect(run.result.speedRecorded, isFalse);
      expect(run.result.speed, PayoutSpeed.instant);
    });

    test('gives up at once on other refusals', () async {
      for (final status in [429, 401, 400, 500]) {
        final run = await sendWithSpeed(
          vecAddress,
          speed: PayoutSpeed.standard,
          replies: [status],
        );
        expect(run.result.umid, speedUmid);
        expect(run.calls, hasLength(1), reason: '$status');
        expect(run.result.speedRecorded, isFalse);
      }
    });

    test('a network error never fails the send', () async {
      var run = await sendWithSpeed(
        vecAddress,
        speed: PayoutSpeed.standard,
        replies: [null],
      );
      expect(run.result.settledOn, 'l1');
      expect(run.result.speedRecorded, isFalse);
      expect(run.calls, hasLength(2));
      run = await sendWithSpeed(
        vecAddress,
        speed: PayoutSpeed.standard,
        replies: [null, 200],
      );
      expect(run.result.speedRecorded, isTrue);
    });

    test('without an API base it is false, not an error', () async {
      final run = await sendWithSpeed(
        vecAddress,
        speed: PayoutSpeed.instant,
        apiBaseUrl: null,
      );
      expect(run.result.speedRecorded, isFalse);
      expect(run.result.speed, PayoutSpeed.instant);
    });

    test('a transfer held for a co-signature sends no speed', () async {
      final run = await sendWithSpeed(
        vecAddress,
        speed: PayoutSpeed.instant,
        ledger: {
          '/':
              '{"\$umid":"$speedUmid","\$summary":{"commit":1},"\$streams":{"new":[{"id":"$speedProposal"}],"updated":[]}}',
          '/console/stream/$speedProposal':
              '{"requiresTreasury":true,"umid":"$speedUmid",'
              '"request":{"network":"TRX-NILE","token":"#native","amount":"1000000","to":"$vecAddress"},'
              '"approved":null,"expiresAt":"2099-01-01T00:00:00Z"}',
        },
      );
      expect(run.result.held, isTrue);
      expect(run.result.proposalId, speedProposal);
      expect(run.calls, isEmpty);
      expect(run.result.speed, isNull);
      expect(run.result.speedRecorded, isNull);
    });

    test('ignored on a ledger settlement', () async {
      final run = await sendWithSpeed(_recipient, speed: PayoutSpeed.instant);
      expect(run.result.settledOn, 'ledger');
      expect(run.calls, isEmpty);
      expect(run.result.speed, isNull);
      expect(run.result.speedRecorded, isNull);
    });
  });
}
