// Invoices on the ledger: createInvoice / cancelInvoice / registerInvoice.
//
// Ported from the Python reference (tests/test_ledger_invoices.py) and the Go
// port's hardening tests, against a FAITHFUL fake ledger (invoice_world.dart):
// a new wallet id per claim, a wallet list that can lag, the contract's own
// INVOICE_AMOUNT_TAKEN / INVOICE_WALLET_FULL enforced on commit, a fresh copy
// per read, the owner enforced, state changed only when the world commits.
// Signing, serialisation, node reads and gateway walking are the SDK's own.
import 'package:test/test.dart';
import 'package:varnir/src/client.dart'
    show claimedWalletReadDelays, invoiceNowMs;
import 'package:varnir/varnir.dart';

import 'invoice_world.dart';
import 'support.dart';

const _clash =
    'Invoices - INVOICE_AMOUNT_TAKEN 1000001: an open invoice on this wallet '
    'already asks for 1000000';
const _full =
    'Invoices - INVOICE_WALLET_FULL: this wallet already has 20 open '
    'invoices; use another wallet, or cancel one';
const _twoGateways = ['https://gw1.test', 'https://gw2.test'];

late InvoiceWorld env;
late void Function() restore;

int _now() => DateTime.now().millisecondsSinceEpoch;

VarnirClient _client({bool twoGateways = false}) => env.clientFor(
  gateways: twoGateways ? _twoGateways : const ['https://gw1.test'],
);

Future<VarnirError> _err(Future<Object?> f) async {
  try {
    await f;
  } on VarnirError catch (e) {
    return e;
  }
  fail('expected a VarnirError, but the call returned');
}

List<String> _amounts() => [
  for (final t in env.creates) '${t.invoice['amount']}',
];
List<String> _wallets() => [for (final t in env.creates) t.wallet];

/// A token (the retry token) a couple of minutes ahead, one wallet listed and
/// readable.
int _retryEnv() {
  env.addWallet(w1);
  return _now() + 120000;
}

Future<CreatedInvoice> _create(
  VarnirClient c, {
  String name = 'x',
  String amount = '1',
  String? chain = 'niles',
  String? walletId,
  String currency = 'native',
  bool newWallet = false,
  int? fixed,
  int? expiresAt,
  Duration? expiresIn,
  AmountTakenMode mode = AmountTakenMode.refuse,
  String? reference,
  String? description,
  String? callbackUrl,
}) => c.createInvoice(
  name: name,
  amount: amount,
  chain: chain,
  walletId: walletId,
  currency: currency,
  newWallet: newWallet,
  fixedExpireAt: fixed,
  expiresAt: expiresAt,
  expiresIn: expiresIn,
  onAmountTaken: mode,
  reference: reference,
  description: description,
  callbackUrl: callbackUrl,
);

/// The wallet read before signing was stale: by the time of the refusal the
/// amounts are open, and ONE node's refusal names [named] as the next free
/// amount (true or not).
void _nodeSaysTaken(String named, {List<String> taken = const ['1000000']}) {
  env.onSubmit = (n, tx) {
    if (n != 1) return;
    for (final a in taken) {
      env.addForeignOpen(w1, a);
    }
    env.script.insert(
      0,
      Act.refuse(
        'Invoices - INVOICE_AMOUNT_TAKEN $named: an open invoice on this '
        'wallet already asks for 1000000',
      ),
    );
  };
}

void main() {
  setUp(() {
    env = InvoiceWorld();
    restore = fastInvoiceTiming();
  });
  tearDown(() => restore());

  group('the happy path', () {
    test('reuses the accounts wallet and signs the ledger create', () async {
      env.addWallet(w1);
      env.apiResponse = {'id': 'x', 'url': '/pay/abc'};
      final before = _now();
      final inv = await _create(
        _client(),
        name: 'Order 1042',
        amount: '25.5',
        reference: 'order-1042',
        description: 'Two coffees',
        callbackUrl: 'https://shop.example/hook',
      );

      expect(
        env.claimedChains,
        isEmpty,
        reason: 'an existing wallet is reused',
      );
      expect(env.creates, hasLength(1));
      final sent = env.creates.single;
      expect(sent.tx.keys.toList(), [
        r'$namespace',
        r'$contract',
        r'$entry',
        r'$i',
        r'$o',
        r'$expire',
      ]);
      expect(sent.tx[r'$contract'], '$testnetInvoicesContract@1');
      expect(sent.tx[r'$entry'], 'create');
      final owner = (sent.tx[r'$i'] as Map)['owner'] as Map;
      expect(owner[r'$stream'], vecIdentity);
      expect(sent.invoice.keys.toList(), [
        'network',
        'token',
        'amount',
        'expires',
      ]);
      expect(
        [
          sent.invoice['network'],
          sent.invoice['token'],
          sent.invoice['amount'],
        ],
        ['TRX-NILE', '#native', '25500000'],
      );
      final expires = sent.invoice['expires'] as int;
      expect(expires, greaterThan(before + 29 * 86400000));
      expect(expires, lessThanOrEqualTo(_now() + 30 * 86400000));
      expect(sent.tx[r'$o'], {
        'wallet': {r'$stream': w1},
      });
      expect(sent.sigs.keys.toList(), [
        vecIdentity,
      ], reason: r'$sigs is keyed by the stream id');
      expect(
        sent.signatureOk,
        isTrue,
        reason: 'the bytes the SDK signed verify',
      );

      // The display copy: only what the ledger does not hold, signed under the
      // route tag.
      expect(env.api, hasLength(1));
      final reg = env.api.single;
      expect(reg['path'], '/api/invoices');
      expect(reg['body'], {
        'owner': vecIdentity,
        'ledgerInvoiceId': invoiceIdOf(env.umids.first),
        'name': 'Order 1042',
        'description': 'Two coffees',
        'reference': 'order-1042',
        'callbackUrl': 'https://shop.example/hook',
      });
      final headers = reg['headers'] as Map<String, String>;
      expect(
        verifyPayload(
          'POST /api/invoices\n${headers['X-Varnir-Timestamp']}\n${reg['raw']}',
          headers['X-Varnir-Signature']!,
          publicKeyFor(vecPrivateKey),
        ),
        isTrue,
      );

      expect(inv.id, invoiceIdOf(env.umids.first));
      expect(inv.url, 'https://api.test/pay/abc');
      expect(inv.path, '/pay/abc');
      expect(
        [inv.address, inv.chain, inv.token],
        ['addr-a1', 'niles', '#native'],
      );
      expect(
        [inv.amount, inv.rawAmount, inv.amountAdjusted],
        ['25.5', '25500000', false],
      );
      expect(inv.walletId, w1);
      expect(inv.umid, env.umids.first);
      expect(inv.registered, isTrue);
      expect([for (final w in inv.wallets!) w.id], [w1]);
      expect(inv.expiresAt, expires);
    });

    test('a token is found by symbol and scaled at its decimals', () async {
      env.addWallet(w1);
      env.registry = {
        'TRX-NILE': {
          usdt: {'symbol': 'USDT', 'decimals': 6},
        },
        'SEP': {
          '1c7d': {'symbol': 'USDT', 'decimals': 6},
        },
      };
      final inv = await _create(_client(), amount: '2.5', currency: 'usdt');
      expect(env.creates.single.invoice['token'], usdt);
      expect(env.creates.single.invoice['amount'], '2500000');
      expect(inv.token, usdt);
    });

    test('a token is found by address (0x and case folded)', () async {
      env.addWallet(w1);
      env.registry = {
        'TRX-NILE': {
          usdt: {'symbol': 'USDT', 'decimals': 6},
        },
      };
      final inv = await _create(
        _client(),
        amount: '2.5',
        currency: '0x${usdt.toUpperCase()}',
      );
      expect(inv.token, usdt);
      expect(inv.rawAmount, '2500000');
    });

    // The testnet registry stream as the nodes served it on 2026-11-27,
    // trimmed to three networks, with one wallet of this account (w2) on
    // [chain].
    const liveTbnbUsdt = '4ea636f3ba863577dcced852b749f618951f2cca';
    const liveAmoyUsdc = '41e94eb019c0762f9bfcf9fb1e58725bfb0e7582';
    void liveWorld(String chain) {
      env = InvoiceWorld();
      env.streams[w2] = InvoiceWorld.walletDoc(w2, {'network': chain});
      env.registry = {
        'POLYGON-AMOY': {
          liveAmoyUsdc: {
            'addedAt': '2026-09-29T06:18:27.161Z',
            'addedBy': '0e39a69a',
            'chargeable': true,
            'decimals': 6,
            'enabled': true,
            'symbol': 'USDC',
          },
        },
        'TBNB': {
          liveTbnbUsdt: {
            'addedAt': '2026-09-26T22:58:59.611Z',
            'addedBy': '9f215ed7',
            'chargeable': true,
            'decimals': 18,
            'enabled': true,
            'symbol': 'USDT',
          },
        },
        'TRX-NILE': {
          usdt: {
            'addedAt': '2026-09-05T10:48:46.998Z',
            'addedBy': '7dc2c534',
            'chargeable': true,
            'decimals': 6,
            'enabled': true,
            'symbol': 'USDT',
          },
        },
      };
    }

    test(
      'the live registry shape resolves a Tron token by symbol, hex and base58',
      () async {
        final currencies = [
          'USDT',
          usdt,
          '0x${usdt.toUpperCase()}',
          '41$usdt',
          'TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsL',
        ];
        for (var i = 0; i < currencies.length; i++) {
          liveWorld('niles');
          final inv = await _create(
            _client(),
            amount: '${i + 1}',
            chain: 'niles',
            walletId: w2,
            currency: currencies[i],
          );
          expect(inv.token, usdt, reason: currencies[i]);
          expect(inv.rawAmount, '${i + 1}000000', reason: currencies[i]);
        }
        liveWorld('tbnb');
        final tbnb = await _create(
          _client(),
          chain: 'tbnb',
          walletId: w2,
          currency: 'USDT',
        );
        expect(tbnb.token, liveTbnbUsdt);
        expect(tbnb.rawAmount, '1000000000000000000');
      },
    );

    test('an EVM address starting 41 is not stripped', () async {
      for (final currency in ['0x$liveAmoyUsdc', liveAmoyUsdc]) {
        liveWorld('polygon-amoy');
        final inv = await _create(
          _client(),
          chain: 'polygon-amoy',
          walletId: w2,
          currency: currency,
        );
        expect(inv.token, liveAmoyUsdc, reason: currency);
        expect(inv.rawAmount, '1000000', reason: currency);
      }
    });

    test(
      'a bad or misplaced Tron address is refused before the registry is read',
      () async {
        const cases = [
          // bad checksum
          (
            'niles',
            'TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsM',
            'not a valid Tron address',
          ),
          // version 0x42
          (
            'niles',
            'ToTCnt8jV3hLHoJ8A3JREuqFo6bbvvn4sF',
            'not a valid Tron address',
          ),
          // 0x41 + TBNB USDT
          (
            'tbnb',
            'TH94ppRvVP2PobHDUrxB3xiLMMptKCbCd8',
            'a Tron address is not a token on tbnb',
          ),
        ];
        for (final (chain, currency, why) in cases) {
          liveWorld(chain);
          env.unreadable.add(vecRegistryStream);
          final e = await _err(
            _create(_client(), chain: chain, walletId: w2, currency: currency),
          );
          expect(e.code, VarnirErrorCode.validation, reason: currency);
          expect(e.message, contains(why));
          expect(env.sent, isEmpty, reason: currency);
        }
      },
    );

    test(
      'an ambiguous or unknown symbol is refused before anything is signed',
      () async {
        env.addWallet(w1);
        env.registry = {};
        final e = await _err(_create(_client(), currency: 'USDT'));
        expect(e.code, VarnirErrorCode.validation);
        expect(env.sent, isEmpty);
        env.registry = {
          'TRX-NILE': {
            usdt: {'symbol': 'USDT', 'decimals': 6},
            'aa' * 20: {'symbol': 'usdt', 'decimals': 18},
          },
        };
        final amb = await _err(_create(_client(), currency: 'USDT'));
        expect(amb.code, VarnirErrorCode.validation);
        expect(amb.message, contains('ambiguous'));
        expect(env.sent, isEmpty);
      },
    );

    test(
      'a registry token with no decimals is refused, by symbol and by address',
      () async {
        env.addWallet(w1);
        env.registry = {
          'TRX-NILE': {
            usdt: {'symbol': 'USDT'},
          },
        };
        for (final currency in ['USDT', usdt]) {
          final e = await _err(_create(_client(), currency: currency));
          expect(e.code, VarnirErrorCode.validation, reason: currency);
        }
        expect(env.sent, isEmpty);
      },
    );

    test(
      'an explicit wallet is read from the ledger and must be the accounts',
      () async {
        env.streams[w2] = {...InvoiceWorld.walletDoc(w2), 'owner': 'f' * 64};
        final e = await _err(_create(_client(), chain: null, walletId: w2));
        expect(e.code, VarnirErrorCode.notOwner);
        expect(env.sent, isEmpty);

        env.streams[w2] = InvoiceWorld.walletDoc(w2);
        final inv = await _create(_client(), chain: null, walletId: w2);
        expect(inv.chain, 'niles');
        expect(env.creates.single.wallet, w2);
      },
    );

    test('with no wallet one is claimed once and then reused', () async {
      await _create(_client());
      expect(env.claimedChains, ['niles']);
      expect(env.creates.single.wallet, w3);
      final again = await _create(_client(), amount: '2');
      expect(env.claimedChains, [
        'niles',
      ], reason: 'the claimed wallet is listed now');
      expect(again.walletId, w3);
    });

    test('newWallet always claims', () async {
      env.addWallet(w1);
      await _create(_client(), newWallet: true);
      expect(env.claimedChains, ['niles']);
    });

    test('expiresIn sets the invoices expiry', () async {
      env.addWallet(w1);
      final now = _now();
      final inv = await _create(_client(), expiresIn: const Duration(hours: 1));
      expect((inv.expiresAt! - (now + 3600000)).abs(), lessThan(5000));
      expect(env.creates.single.invoice['expires'], inv.expiresAt);
    });
  });

  group('the same amount twice', () {
    Future<void> open(String wid, List<String> amounts, {int? expires}) async {
      final exp = expires ?? _now() + 3600000;
      env.addWallet(wid);
      for (final a in amounts) {
        env.addOwnOpen(
          wid,
          a,
          exp,
          id:
              'cd' * 30 +
              a.padLeft(4, '0').substring(a.length > 4 ? a.length - 4 : 0),
        );
      }
    }

    test('a taken amount moves to the next free one and says so', () async {
      await open(w1, ['1000000', '1000001']);
      final inv = await _create(_client(), mode: AmountTakenMode.nextFree);
      expect(env.creates.single.invoice['amount'], '1000002');
      expect(
        [inv.amount, inv.rawAmount, inv.amountAdjusted],
        ['1.000002', '1000002', true],
      );
    });

    test('a taken amount is declined by default', () async {
      await open(w1, ['1000000']);
      final e = await _err(_create(_client()));
      expect(e.nextFreeAmount, '1000001');
      expect(env.sent, isEmpty);
    });

    test('an expired entry does not clash', () async {
      await open(w1, ['1000000'], expires: _now() - 1);
      final inv = await _create(_client());
      expect(inv.rawAmount, '1000000');
      expect(inv.amountAdjusted, isFalse);
    });

    test('refuse mode throws with the free amount and signs nothing', () async {
      await open(w1, ['1000000']);
      final e = await _err(_create(_client(), mode: AmountTakenMode.refuse));
      expect(e.nextFreeAmount, '1000001');
      expect(e.code, VarnirErrorCode.contractRejected);
      expect(env.sent, isEmpty);
    });

    test('a clash the ledger names is followed by a LOCAL recompute', () async {
      env.addWallet(w1);
      _nodeSaysTaken('1000001');
      final inv = await _create(_client(), mode: AmountTakenMode.nextFree);
      expect(_amounts(), ['1000000', '1000001']);
      expect(inv.amountAdjusted, isTrue);
      expect(inv.rawAmount, '1000001');
    });

    test('a node naming an inflated amount is not followed', () async {
      env.addWallet(w1);
      _nodeSaysTaken('1001000');
      final inv = await _create(_client(), mode: AmountTakenMode.nextFree);
      expect(
        inv.rawAmount,
        '1000001',
        reason: "the locally computed amount, not the node's figure",
      );
      expect(_amounts(), ['1000000', '1000001']);
    });

    test(
      'a node naming a wildly inflated amount in refuse mode gets the local one back',
      () async {
        env.addWallet(w1);
        _nodeSaysTaken('2000000');
        final e = await _err(_create(_client()));
        expect(
          e.nextFreeAmount,
          '1000001',
          reason: "computed locally, not parsed from the node's message",
        );
        expect(e.message, isNot(contains('2000000')));
        expect(env.signs, 1);
      },
    );

    test('a node naming a lower amount is not followed', () async {
      env.addWallet(w1);
      _nodeSaysTaken('500', taken: ['1000000', '1000001']);
      final inv = await _create(_client(), mode: AmountTakenMode.nextFree);
      expect(inv.rawAmount, '1000002');
      expect(env.signs, 2);
    });

    test('a run beyond the bound follows nothing', () async {
      env.addWallet(w1);
      _nodeSaysTaken(
        '1000001',
        taken: [for (var n = 0; n < 52; n++) '${1000000 + n}'],
      );
      final e = await _err(_create(_client(), mode: AmountTakenMode.nextFree));
      expect(e.code, VarnirErrorCode.contractRejected);
      expect(e.nextFreeAmount, isNull);
      expect(env.signs, 1);
    });

    for (final (taken, ok) in [(50, true), (51, false)]) {
      test(
        'the next-free bound is fifty above the asked amount ($taken taken)',
        () async {
          env.openMax = 60;
          env.addWallet(w1);
          _nodeSaysTaken(
            '1000001',
            taken: [for (var n = 0; n < taken; n++) '${1000000 + n}'],
          );
          final f = _create(_client(), mode: AmountTakenMode.nextFree);
          if (ok) {
            expect((await f).rawAmount, '1000050');
          } else {
            final e = await _err(f);
            expect(e.nextFreeAmount, isNull);
            expect(env.signs, 1);
          }
        },
      );
    }

    test(
      'a state already showing a run beyond the bound is not adjusted into, pre-sign',
      () async {
        await open(w1, [for (var n = 0; n < 52; n++) '${1000000 + n}']);
        final e = await _err(
          _create(_client(), mode: AmountTakenMode.nextFree),
        );
        expect(e.code, VarnirErrorCode.contractRejected);
        expect(env.sent, isEmpty);
        final r = await _err(_create(_client()));
        expect(
          r.nextFreeAmount,
          '1000052',
          reason: 'refuse mode reports the local value',
        );
      },
    );

    test('the refusal kind is anchored: a stray mention is no clash', () async {
      env.addWallet(w1);
      env.script.add(
        Act.refuse('something mentioning INVOICE_AMOUNT_TAKEN 7 in passing'),
      );
      final e = await _err(_create(_client(), mode: AmountTakenMode.nextFree));
      expect(e.nextFreeAmount, isNull);
      expect(env.signs, 1);
    });

    test(
      'a node saying taken while the agreed read says free is not followed',
      () async {
        env.addWallet(w1);
        env.script.add(Act.refuse(_clash));
        final e = await _err(
          _create(_client(), mode: AmountTakenMode.nextFree),
        );
        expect(e.nextFreeAmount, isNull);
        expect(e.code, VarnirErrorCode.contractRejected);
        expect(env.signs, 1);
      },
    );

    test(
      'a stale wallet read: the ledger clash is followed after a fresh agreed read',
      () async {
        env.addWallet(w1);
        env.addForeignOpen(w1, '1000000');
        // The first read of the wallet (pre-sign) was before the foreign invoice.
        env.streams[w1]!.remove('openInvoices');
        env.onSubmit = (n, tx) {
          if (n == 1) env.addForeignOpen(w1, '1000000');
        };
        final inv = await _create(_client(), mode: AmountTakenMode.nextFree);
        expect(_amounts(), ['1000000', '1000001']);
        expect(inv.amountAdjusted, isTrue);
      },
    );

    test('the amount limit is 30 digits', () async {
      env.addWallet(w1);
      await _create(_client(), amount: '9' * 24);
      final e = await _err(_create(_client(), amount: '1${'0' * 24}'));
      expect(e.code, VarnirErrorCode.validation);
      expect(env.signs, 1);
    });

    test(
      'a next free amount past 30 digits is refused locally before signing',
      () async {
        env.addWallet(w1);
        env.addOwnOpen(w1, '9' * 30, _now() + 3600000);
        for (final mode in AmountTakenMode.values) {
          final e = await _err(
            _create(_client(), amount: '${'9' * 24}.999999', mode: mode),
          );
          expect(e.code, VarnirErrorCode.validation, reason: '$mode');
          expect(e.nextFreeAmount, isNull);
        }
        expect(env.sent, isEmpty);
      },
    );

    test(
      'a 31-digit local recompute after a refusal is refused (no next amount)',
      () async {
        env.addWallet(w1);
        env.onSubmit = (n, tx) {
          if (n == 1) env.addOwnOpen(w1, '9' * 30, _now() + 3600000);
        };
        env.script.add(Act.refuse(_clash));
        final e = await _err(
          _create(
            _client(),
            amount: '${'9' * 24}.999999',
            mode: AmountTakenMode.nextFree,
          ),
        );
        expect(e.code, VarnirErrorCode.validation);
        expect(e.nextFreeAmount, isNull);
        expect(env.signs, 1);
        expect(
          e.message,
          isNot(contains('Nothing was signed')),
          reason: 'a create WAS signed',
        );
      },
    );
  });

  group('other refusals', () {
    test('a full wallet moves to the next, then claims one', () async {
      env.addWallet(w1);
      env.addWallet(w2);
      env.script.addAll([Act.refuse(_full), Act.refuse(_full)]);
      final inv = await _create(_client());
      expect(_wallets(), [w1, w2, w3]);
      expect(env.claimedChains, ['niles']);
      expect(inv.walletId, w3);
    });

    test('a full explicit wallet is an error, not a new wallet', () async {
      env.addWallet(w1);
      env.script.add(Act.refuse(_full));
      final e = await _err(_create(_client(), chain: null, walletId: w1));
      expect(e.message, contains('INVOICE_WALLET_FULL'));
      expect(env.claimedChains, isEmpty);
    });

    test(
      'a wallet that cannot take invoices is skipped without a request',
      () async {
        env.addWallet(w1, extra: {'retired': true});
        env.addWallet(
          w2,
          extra: {
            'depositFeeRule': {'tenantId': 't'},
          },
        );
        await _create(_client());
        expect(_wallets(), [w3]);
      },
    );

    test(
      'a tenancy member refused by the ledger is never sent to a gateway',
      () async {
        env.addWallet(w1);
        env.script.add(
          Act.refuse(
            "Invoices - this identity belongs to a tenancy: its invoices belong to that tenancy and carry its fees, so create them through the tenancy's gateway.",
          ),
        );
        final e = await _err(_create(_client()));
        expect(e.code, VarnirErrorCode.contractRejected);
        expect(
          e.message,
          startsWith('The ledger counts this identity as a tenancy member'),
        );
        expect(e.message, isNot(contains('prepare-invoice')));
        expect(env.api, isEmpty);
      },
    );

    test('a refusal for want of a live tenancy key says member-signed invoices '
        'are not allowed', () async {
      env.addWallet(w1);
      env.script.add(
        Act.refuse(
          "Invoices - a tenancy invoice needs a live tenancy key's signature on the shard (\$i.tenant): create it through the tenancy's gateway, or, if the tenancy allows member-signed invoices, name the shard in \$o.tenant",
        ),
      );
      final e = await _err(_create(_client()));
      expect(e.code, VarnirErrorCode.contractRejected);
      expect(
        e.message,
        startsWith(
          'This identity belongs to a tenancy that does not allow member-signed invoices',
        ),
      );
    });

    test('a non-owner key is NOT_OWNER', () async {
      env.addWallet(w1);
      env.script.add(
        Act.refuse(
          "Invoices - only the identity's own owner key may create an invoice",
        ),
      );
      final e = await _err(_create(_client()));
      expect(e.code, VarnirErrorCode.notOwner);
    });

    test('no invoices contract points at the scanner fallback', () async {
      final c = env.clientFor(invoicesContract: null);
      final e = await _err(_create(c));
      expect(e.code, VarnirErrorCode.validation);
      expect(e.message, contains('createScannerInvoice'));
      expect(env.sent, isEmpty);
    });

    for (final (label, kwargs)
        in <(String, Future<Object?> Function(VarnirClient))>[
          ('an empty name', (c) => _create(c, name: '')),
          ('a blank name', (c) => _create(c, name: '   ')),
          ('neither chain nor wallet', (c) => _create(c, chain: null)),
          ('a zero amount', (c) => _create(c, amount: '0')),
          ('too many decimals', (c) => _create(c, amount: '1.0000001')),
          ('not a number', (c) => _create(c, amount: 'abc')),
          ('an unknown chain', (c) => _create(c, chain: 'nowhere')),
          (
            'a negative expiry',
            (c) => _create(c, expiresIn: const Duration(seconds: -5)),
          ),
          (
            'over 90 days',
            (c) => _create(c, expiresIn: const Duration(days: 91)),
          ),
          (
            'both expiries',
            (c) =>
                _create(c, expiresIn: const Duration(seconds: 5), expiresAt: 1),
          ),
          ('an expiry in the past', (c) => _create(c, expiresAt: 1)),
          (
            'walletId and newWallet',
            (c) => _create(c, chain: null, walletId: w1, newWallet: true),
          ),
          (
            'a wallet id that is not 64 hex',
            (c) => _create(c, chain: null, walletId: 'W1'),
          ),
        ]) {
      test('bad input is refused before any request: $label', () async {
        final e = await _err(kwargs(_client()));
        expect(e.code, VarnirErrorCode.validation);
        expect(env.sent, isEmpty);
        expect(env.api, isEmpty);
        expect(env.claimedChains, isEmpty);
        expect(env.reads, isEmpty, reason: 'no wallet was read for it');
      });
    }

    test(
      'empty ledger nodes are VALIDATION first, before the contract',
      () async {
        final c = env.clientFor(nodes: const [], invoicesContract: null);
        final e = await _err(_create(c));
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('ledgerNodes'));
        expect(
          (await _err(c.cancelInvoice(invInvoice))).message,
          contains('ledgerNodes'),
        );
      },
    );

    test('no API origin is refused before anything is signed', () async {
      env.addWallet(w1);
      final e = await _err(_create(env.clientFor(apiBaseUrl: null)));
      expect(e.code, VarnirErrorCode.validation);
      expect(env.sent, isEmpty);
    });
  });

  group('the display copy', () {
    test(
      'a refused registration still returns the invoice that exists',
      () async {
        env.addWallet(w1);
        env.apiRefusals.add(
          'This reference id is already in use by another invoice.',
        );
        final inv = await _create(_client(), reference: 'dup');
        expect(env.signs, 1);
        expect(inv.registered, isFalse);
        expect(inv.registrationError, contains('already in use'));
        expect(inv.id, invoiceIdOf(env.umids.first));
        // Fix the reference and register again: the ledger invoice is not
        // created twice.
        final shown = await _client().registerInvoice(
          inv.id,
          name: 'x',
          reference: 'other',
        );
        expect(env.signs, 1);
        expect((env.api.last['body'] as Map)['ledgerInvoiceId'], inv.id);
        expect(shown.path, '/pay/x');
      },
    );

    test('registration waits for the scanner to see the invoice', () async {
      env.addWallet(w1);
      env.apiRefusals.addAll([
        'No such invoice on the ledger. If you have just created it, it may not have reached every node yet; try again.',
        'The ledger could not be read just now; try again.',
      ]);
      final inv = await _create(_client());
      expect(inv.registered, isTrue);
      expect(env.api, hasLength(1));
      expect(env.signs, 1);
    });

    for (final lag in [
      "The invoice's wallet is not one of this identity's wallets here.",
      'The transaction that created that stream is not on the ledger.',
    ]) {
      test(
        'registration waits for a new wallet and the creating transaction: $lag',
        () async {
          env.apiRefusals.addAll([lag, lag]);
          final inv = await _create(_client());
          expect(inv.registered, isTrue);
          expect(env.signs, 1);
        },
      );
    }

    test(
      'a wrong id waits the whole bounded retry, then is registered=false',
      () async {
        env.addWallet(w1);
        env.apiRefusals.addAll([
          for (var i = 0; i < 20; i++) 'No such invoice on the ledger.',
        ]);
        final inv = await _create(_client());
        expect(inv.registered, isFalse);
        expect(env.apiRefusals, hasLength(20 - 9), reason: '1 try + 8 retries');
      },
    );

    test(
      'a 200 with a non-JSON body is a VarnirError, and the invoice is still returned',
      () async {
        env.apiRawBody = '<html>oops</html>';
        final e = await _err(_client().registerInvoice('a' * 64, name: 'x'));
        expect(e, isA<VarnirError>());
        env.addWallet(w1);
        final inv = await _create(_client());
        expect(inv.registered, isFalse);
        expect(inv.registrationError, isNotEmpty);
      },
    );
  });

  group('cancel', () {
    Map<String, dynamic> invDoc([Map<String, dynamic>? extra]) => {
      'kind': 'varnir.invoice',
      'state': 'open',
      'creator': vecIdentity,
      'wallet': w1,
      ...?extra,
    };

    test('builds and signs the ledger cancel', () async {
      env.streams[invInvoice] = invDoc();
      final result = await _client().cancelInvoice(invInvoice);
      final s = env.sent.single;
      expect(s.tx.keys.toList(), [
        r'$namespace',
        r'$contract',
        r'$entry',
        r'$i',
        r'$o',
        r'$expire',
      ]);
      expect(s.tx[r'$entry'], 'cancel');
      expect(s.tx[r'$contract'], '$testnetInvoicesContract@1');
      expect(s.tx[r'$i'], {
        'owner': {r'$stream': vecIdentity},
      });
      expect(s.tx[r'$o'], {
        'invoice': {r'$stream': invInvoice},
        'wallet': {r'$stream': w1},
      });
      expect(s.sigs.keys.toList(), [vecIdentity]);
      expect(s.signatureOk, isTrue);
      expect([result.id, result.umid], [invInvoice, env.umids.first]);
      expect(env.api, isEmpty, reason: 'nothing goes to the scanner');
    });

    for (final (label, doc, code)
        in <(String, Map<String, dynamic>?, VarnirErrorCode)>[
          ('absent', null, VarnirErrorCode.notFound),
          (
            'not an invoice',
            {'kind': 'varnir.wallet'},
            VarnirErrorCode.notFound,
          ),
          (
            'another creator',
            {
              'kind': 'varnir.invoice',
              'state': 'open',
              'creator': 'f' * 64,
              'wallet': w1,
            },
            VarnirErrorCode.notOwner,
          ),
          (
            'paid',
            {
              'kind': 'varnir.invoice',
              'state': 'paid',
              'creator': vecIdentity,
              'wallet': w1,
            },
            VarnirErrorCode.alreadySettled,
          ),
          (
            'cancelled',
            {
              'kind': 'varnir.invoice',
              'state': 'cancelled',
              'creator': vecIdentity,
              'wallet': w1,
            },
            VarnirErrorCode.alreadySettled,
          ),
          (
            'no wallet',
            {'kind': 'varnir.invoice', 'state': 'open', 'creator': vecIdentity},
            VarnirErrorCode.notFound,
          ),
        ]) {
      test('refuses before signing: $label', () async {
        if (doc != null) env.streams[invInvoice] = doc;
        final e = await _err(_client().cancelInvoice(invInvoice));
        expect(e.code, code);
        expect(env.sent, isEmpty);
      });
    }

    test('wants a 64 hex id', () async {
      final e = await _err(_client().cancelInvoice('INV123'));
      expect(e.code, VarnirErrorCode.validation);
    });

    test('after a transport failure it is done or unknown', () async {
      env.streams[invInvoice] = invDoc();
      env.script.addAll([
        Act.dead,
        Act.refuse('Invoices - this invoice is cancelled, not open'),
      ]);
      final e = await _err(
        _client(twoGateways: true).cancelInvoice(invInvoice),
      );
      expect(e.code, VarnirErrorCode.outcomeUnknown);

      // The first node did commit the cancel: the fresh read says so.
      env.script.addAll([
        Act.lose,
        Act.refuse('Invoices - this invoice is cancelled, not open'),
      ]);
      final done = await _client(twoGateways: true).cancelInvoice(invInvoice);
      expect([done.id, done.umid], [invInvoice, env.umids.first]);
    });

    test(
      'refused after a transport failure on a paid invoice is already settled',
      () async {
        env.streams[invInvoice] = invDoc();
        env.onSubmit = (n, tx) =>
            env.streams[invInvoice] = invDoc({'state': 'paid'});
        env.script.addAll([
          Act.dead,
          Act.refuse('Invoices - this invoice is paid, not open'),
        ]);
        final e = await _err(
          _client(twoGateways: true).cancelInvoice(invInvoice),
        );
        expect(e.code, VarnirErrorCode.alreadySettled);
      },
    );

    test('with a failed read is a retryable error, never not-found', () async {
      env.streams[invInvoice] = invDoc();
      env.unreadable.add(invInvoice);
      final e = await _err(_client().cancelInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(e.retryable, isTrue);
      expect(env.sent, isEmpty);
    });

    test('of an invoice the nodes agree is absent is not found', () async {
      final e = await _err(_client().cancelInvoice(invInvoice));
      expect(e.code, VarnirErrorCode.notFound);
      expect(env.sent, isEmpty);
    });

    test('a fixed expiry is the transactions expiry', () async {
      env.streams[invInvoice] = invDoc();
      await _client().cancelInvoice(invInvoice, fixedExpireAt: 1800000000000);
      expect(env.sent.single.tx[r'$expire'], 1800000000000);
    });
  });

  group('retry safety', () {
    for (final mode in AmountTakenMode.values) {
      test(
        'a retry after a lost reply returns the committed invoice ($mode)',
        () async {
          final fixed = _retryEnv();
          env.script.add(Act.lose);
          final first = await _err(
            _create(_client(), fixed: fixed, mode: mode),
          );
          expect(first.code, VarnirErrorCode.nodeUnreachable);
          expect(env.signs, 1);
          expect(
            env.openOf(w1),
            hasLength(1),
            reason: 'the world recorded the commit',
          );

          final inv = await _create(_client(), fixed: fixed, mode: mode);
          expect(env.signs, 1, reason: 'no second create was signed');
          expect(inv.id, invoiceIdOf(env.umids.first));
          expect(inv.rawAmount, '1000000');
          expect(inv.amountAdjusted, isFalse);
          expect(
            (env.api.last['body'] as Map)['ledgerInvoiceId'],
            inv.id,
            reason: 'registered on the retry',
          );
          expect(env.creates.single.tx[r'$expire'], fixed);
        },
      );
    }

    test(
      'without a fixed expiry a same-amount call is a clash, not a match',
      () async {
        _retryEnv();
        await _create(_client());
        final e = await _err(_create(_client()));
        expect(e.nextFreeAmount, '1000001');
        expect(env.signs, 1);
      },
    );

    test(
      'a different invoice at the amount is never taken for the retry',
      () async {
        final fixed = _retryEnv();
        await _create(_client(), expiresIn: const Duration(hours: 1));
        final e = await _err(_create(_client(), fixed: fixed));
        expect(e.nextFreeAmount, '1000001');
      },
    );

    for (final message in [
      'Invoices - INVOICE_AMOUNT_TAKEN 1000001: x',
      'Invoices - INVOICE_WALLET_FULL: x',
      'Invoices - the wallet cannot take an invoice: the wallet is retired',
      'Transaction Exists',
      'Stream position stale',
      'Invoices - something else entirely',
    ]) {
      for (final mode in AmountTakenMode.values) {
        test(
          'a refusal after a transport failure is an unknown outcome, not a re-sign: $message ($mode)',
          () async {
            env.addWallet(w1);
            env.addWallet(w2);
            env.script.addAll([Act.dead, Act.refuse(message)]);
            final e = await _err(
              _create(_client(twoGateways: true), mode: mode),
            );
            expect(e.code, VarnirErrorCode.outcomeUnknown);
            expect(
              env.signs,
              1,
              reason: 'nothing was signed again, no other wallet was tried',
            );
            expect(e.nextFreeAmount, isNull);
          },
        );
      }
    }

    test(
      'the same refusals with the token and no commit are unknown too (never nothing signed)',
      () async {
        final fixed = _retryEnv();
        env.script.addAll([Act.dead, Act.refuse('Transaction Exists')]);
        final e = await _err(_create(_client(twoGateways: true), fixed: fixed));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
        expect(e.message, contains('same fixedExpireAt'));
        expect(env.signs, 1);
      },
    );

    test(
      'a refusal after a transport failure finds our own commit (the clash)',
      () async {
        final fixed = _retryEnv();
        env.script.addAll([
          Act.lose,
          Act.refuse('Invoices - INVOICE_AMOUNT_TAKEN 1000001: x'),
        ]);
        final inv = await _create(
          _client(twoGateways: true),
          fixed: fixed,
          mode: AmountTakenMode.nextFree,
        );
        expect(inv.id, invoiceIdOf(env.umids.first));
        expect(inv.amountAdjusted, isFalse);
        expect(env.signs, 1);
      },
    );

    test(
      'any refusal after a transport failure returns our commit when it is there',
      () async {
        final fixed = _retryEnv();
        env.script.addAll([Act.lose, Act.refuse('Transaction Exists')]);
        final inv = await _create(_client(twoGateways: true), fixed: fixed);
        expect(inv.id, invoiceIdOf(env.umids.first));
        expect(env.signs, 1);
      },
    );

    test('without the token there is no lookup: only unknown', () async {
      _retryEnv();
      env.script.addAll([Act.lose, Act.refuse('Transaction Exists')]);
      final e = await _err(_create(_client(twoGateways: true)));
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(env.signs, 1);
    });

    for (final mode in AmountTakenMode.values) {
      test(
        'a clean clash on a retry is checked against a fresh read ($mode)',
        () async {
          final fixed = _retryEnv();
          env.script.add(
            Act.commitThenRefuse('Invoices - INVOICE_AMOUNT_TAKEN 1000001: x'),
          );
          final inv = await _create(_client(), fixed: fixed, mode: mode);
          expect(env.signs, 1);
          expect(inv.id, invoiceIdOf(env.umids.first));
          expect(inv.amountAdjusted, isFalse);
        },
      );
    }

    test(
      'a clean clash on a retry with an unreadable wallet is unknown',
      () async {
        final fixed = _retryEnv();
        env.onSubmit = (n, tx) => env.unreadable.add(w1);
        env.script.add(
          Act.refuse('Invoices - INVOICE_AMOUNT_TAKEN 1000001: x'),
        );
        final e = await _err(
          _create(_client(), fixed: fixed, mode: AmountTakenMode.nextFree),
        );
        expect(e.code, VarnirErrorCode.outcomeUnknown);
      },
    );

    test('a retry that cannot read the wallet signs nothing', () async {
      final fixed = _retryEnv();
      env.unreadable.add(w1);
      final e = await _err(_create(_client(), fixed: fixed));
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(env.sent, isEmpty);
    });

    test(
      'a retry whose listed wallet the nodes agree is absent is unknown, not a claim',
      () async {
        env.wallets.add(InvoiceWorld.wallet(w1));
        final e = await _err(_create(_client(), fixed: _now() + 120000));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
        expect(env.claimedChains, isEmpty);
        expect(env.sent, isEmpty);
      },
    );

    test('a committed create with no umid is an unknown outcome', () async {
      env.addWallet(w1);
      env.script.add(Act.noUmid);
      final e = await _err(_create(_client()));
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(env.api, isEmpty);
    });

    test('a retry is refused together with newWallet', () async {
      final e = await _err(
        _create(_client(), newWallet: true, fixed: _now() + 60000),
      );
      expect(e.code, VarnirErrorCode.validation);
      expect(env.sent, isEmpty);
      expect(env.claimedChains, isEmpty);
    });

    test(
      'a retry whose first wallet is now full still finds its invoice',
      () async {
        final fixed = _retryEnv();
        env.addWallet(w2);
        env.script.add(Act.lose);
        await _err(_create(_client(), fixed: fixed));
        final far = _now() + 3600000;
        for (var n = 0; n < 19; n++) {
          env.addOwnOpen(
            w1,
            '${5000000 + n}',
            far,
            id: 'e1' * 30 + '$n'.padLeft(4, '0'),
          );
        }
        expect(
          env.openOf(w1),
          hasLength(20),
          reason: 'a create at w1 would now be refused clean',
        );
        final inv = await _create(_client(), fixed: fixed);
        expect(env.signs, 1);
        expect(inv.id, invoiceIdOf(env.umids.first));
      },
    );

    test(
      'a retry finds the invoice on a later wallet (scanning stops at the first hit)',
      () async {
        final fixed = _retryEnv();
        env.addWallet(w2);
        env.addWallet(w3);
        env.script.addAll([Act.refuse(_full), Act.lose]);
        await _err(_create(_client(), fixed: fixed));
        expect(_wallets(), [w1, w2]);
        env.reads.clear();
        final inv = await _create(_client(), fixed: fixed);
        expect(env.signs, 2);
        expect(inv.walletId, w2);
        final readIds = [for (final r in env.reads) ...r.$2];
        expect(
          readIds,
          isNot(contains(w3)),
          reason: 'lazy: nothing past the hit is read',
        );
      },
    );

    test(
      'wallet state is read one wallet at a time (untouched wallets are not read)',
      () async {
        env.addWallet(w1);
        env.addWallet(w2);
        env.addWallet(w3);
        await _create(_client());
        final readIds = [for (final r in env.reads) ...r.$2];
        expect(readIds, isNot(contains(w2)));
        expect(readIds, isNot(contains(w3)));
      },
    );

    for (final state in ['paid', 'cancelled', 'expired']) {
      test(
        'a retry after our invoice was $state is ALREADY_SETTLED with its id: '
        'the identical create is a Transaction Exists',
        () async {
          final fixed = _retryEnv();
          await _create(_client(), fixed: fixed);
          final first = invoiceIdOf(env.umids.first);
          env.streams[first]!['state'] = state;
          env.removeOpen(w1, '1000000');
          final e = await _err(_create(_client(), fixed: fixed));
          expect(e.code, VarnirErrorCode.alreadySettled);
          expect(e.invoiceId, first);
          expect(e.message, contains('new fixedExpireAt'));
          expect(
            env.signs,
            2,
            reason:
                'the rebuilt create was sent and refused (Transaction Exists)',
          );
          expect(env.umids, hasLength(1), reason: 'never a second invoice');
        },
      );
    }

    group('the token is the expiry', () {
      test(
        'an explicit expiry and the retry token are refused together',
        () async {
          _retryEnv();
          final e = await _err(
            _create(
              _client(),
              expiresAt: _now() + 3600000,
              fixed: _now() + 60000,
            ),
          );
          expect(e.code, VarnirErrorCode.validation);
          expect(env.sent, isEmpty);
        },
      );

      test('a retry token too far ahead is refused', () async {
        _retryEnv();
        final e = await _err(_create(_client(), fixed: _now() + 31 * 60000));
        expect(e.code, VarnirErrorCode.validation);
        expect(env.sent, isEmpty);
      });

      test('a token exactly at the ceiling is allowed', () async {
        _retryEnv();
        final fixed = _now() + 30 * 60000;
        invoiceNowMs = () => fixed - 30 * 60000;
        final inv = await _create(_client(), fixed: fixed);
        expect(inv.registered, isTrue);
      });

      test(
        'the invoice expiry is derived from the token, not from now',
        () async {
          final fixed = _retryEnv();
          await _create(_client(), fixed: fixed);
          expect(
            env.creates.single.invoice['expires'],
            fixed - 180000 + invoiceDefaultTtlMs,
          );
          expect(env.creates.single.tx[r'$expire'], fixed);
          final other = _now() + 90000;
          await _create(
            _client(),
            amount: '2',
            fixed: other,
            expiresIn: const Duration(hours: 2),
          );
          expect(
            env.creates.last.invoice['expires'],
            other - 180000 + 2 * 3600000,
          );
        },
      );

      test('newWallet with a token is VALIDATION and claims nothing', () async {
        final e = await _err(
          _create(_client(), newWallet: true, fixed: _now() + 60000),
        );
        expect(e.code, VarnirErrorCode.validation);
        expect(env.claimedChains, isEmpty);
      });
    });

    group('a token in the past is lookup only', () {
      test(
        'a miss just after the token is unknown and names the time to wait',
        () async {
          final fixed = _retryEnv();
          invoiceNowMs = () => fixed + 5000;
          final e = await _err(_create(_client(), fixed: fixed));
          expect(e.code, VarnirErrorCode.outcomeUnknown);
          expect(env.sent, isEmpty);
          expect(e.message, contains('${fixed + 25 * 60000 + 60000}'));
        },
      );

      for (final (after, code) in [
        (25 * 60000 + 59999, VarnirErrorCode.outcomeUnknown),
        (25 * 60000 + 60000, VarnirErrorCode.notFound),
      ]) {
        test(
          'a miss is definite only 25 minutes plus a skew margin after the token ($after)',
          () async {
            final fixed = _retryEnv();
            invoiceNowMs = () => fixed + after;
            final e = await _err(_create(_client(), fixed: fixed));
            expect(e.code, code);
            expect(env.sent, isEmpty);
          },
        );
      }

      test(
        'a miss never claims nothing was committed or that a new token is safe',
        () async {
          final fixed = _retryEnv();
          for (final after in [5000, 25 * 60000 + 60000]) {
            invoiceNowMs = () => fixed + after;
            final e = await _err(_create(_client(), fixed: fixed));
            expect(e.message, isNot(contains('is safe')));
            expect(e.message, isNot(contains('Nothing was committed')));
            expect(e.message.toLowerCase(), contains('open invoice'));
          }
          final definite = await _err(_create(_client(), fixed: fixed));
          expect(definite.code, VarnirErrorCode.notFound);
          expect(
            definite.message,
            contains(
              'No OPEN invoice exists under this retry token. The invoice may never have been created, or it may have been created and since paid, cancelled or expired',
            ),
          );
          expect(definite.message, contains('Check listInvoices'));
        },
      );

      for (final how in ['paid', 'expired']) {
        test(
          'an invoice created then $how inside the window is not found, and the miss says so',
          () async {
            final fixed = _retryEnv();
            env.script.add(Act.lose);
            await _err(_create(_client(), fixed: fixed));
            final iid = invoiceIdOf(env.umids.first);
            // Closed inside the window: it leaves the open index.
            env.streams[iid]!['state'] = how;
            env.removeOpen(w1, '1000000');
            invoiceNowMs = () => fixed + 25 * 60000 + 60000;
            final e = await _err(_create(_client(), fixed: fixed));
            expect(e.code, VarnirErrorCode.notFound);
            expect(e.message, contains('since paid, cancelled or expired'));
            expect(e.message, isNot(contains('is safe')));
            expect(env.signs, 1, reason: 'a lookup never signs');
          },
        );
      }

      test(
        'a token in the past returns the invoice a late commit made',
        () async {
          final fixed = _retryEnv();
          env.script.add(Act.lose);
          await _err(_create(_client(), fixed: fixed));
          invoiceNowMs = () => fixed + 5000;
          final inv = await _create(_client(), fixed: fixed);
          expect(inv.id, invoiceIdOf(env.umids.first));
          expect(env.signs, 1);
        },
      );

      test(
        'with walletId and an unreadable wallet it is unknown, never not-found',
        () async {
          final fixed = _now() + 120000;
          env.addWallet(w1);
          env.unreadable.add(w1);
          invoiceNowMs = () => fixed + 30 * 60000;
          final e = await _err(
            _create(_client(), chain: null, walletId: w1, fixed: fixed),
          );
          expect(e.code, VarnirErrorCode.outcomeUnknown);
          expect(env.sent, isEmpty);
        },
      );

      test('a past token never signs, even with a usable wallet', () async {
        final fixed = _retryEnv();
        invoiceNowMs = () => fixed + 1;
        await _err(_create(_client(), fixed: fixed));
        expect(env.sent, isEmpty);
      });
    });

    group('token reuse', () {
      test(
        'two different requests sharing a token are not taken for each other',
        () async {
          final fixed = _retryEnv();
          final alice = await _create(
            _client(),
            name: 'alice',
            reference: 'a',
            fixed: fixed,
          );
          for (final mode in AmountTakenMode.values) {
            final e = await _err(
              _create(
                _client(),
                name: 'bob',
                amount: '2',
                reference: 'b',
                fixed: fixed,
                mode: mode,
              ),
            );
            expect(e.code, VarnirErrorCode.validation);
            expect(e.message, contains('unique per logical request'));
          }
          expect(env.signs, 1);
          expect(
            [for (final a in env.api) (a['body'] as Map)['name']],
            ['alice'],
            reason: "alice's display copy is never overwritten",
          );
          expect(alice.id, (env.api.single['body'] as Map)['ledgerInvoiceId']);
        },
      );

      test(
        'a lower asked amount is another request in refuse mode too',
        () async {
          final fixed = _retryEnv();
          await _create(_client(), name: 'alice', amount: '2', fixed: fixed);
          final e = await _err(_create(_client(), name: 'bob', fixed: fixed));
          expect(e.code, VarnirErrorCode.validation);
          expect(env.signs, 1);
        },
      );

      test(
        'a timeout without a token does not advise a retry that cannot match',
        () async {
          env.addWallet(w1);
          env.script.addAll([Act.dead, Act.refuse('Invoices - something')]);
          final e = await _err(_create(_client(twoGateways: true)));
          expect(e.code, VarnirErrorCode.outcomeUnknown);
          expect(e.message, contains('listInvoices'));
          expect(e.message, isNot(contains('same fixedExpireAt')));
        },
      );

      test(
        'two orders with equal amounts and expiry are two calls without a shared token',
        () async {
          _retryEnv();
          final at = _now() + 3600000;
          await _create(
            _client(),
            name: 'alice',
            expiresAt: at,
            reference: 'a',
          );
          await _err(
            _create(_client(), name: 'bob', expiresAt: at, reference: 'b'),
          );
          expect(
            [for (final a in env.api) (a['body'] as Map)['name']],
            ['alice'],
          );
        },
      );

      test(
        'two unrelated calls with the same expiry never share an invoice',
        () async {
          _retryEnv();
          final at = _now() + 3600000;
          final alice = await _create(_client(), name: 'alice', expiresAt: at);
          final e = await _err(_create(_client(), name: 'bob', expiresAt: at));
          expect(e.nextFreeAmount, '1000001');
          final bob = await _create(
            _client(),
            name: 'bob',
            expiresAt: at,
            mode: AmountTakenMode.nextFree,
          );
          expect(bob.id, isNot(alice.id));
          expect(bob.rawAmount, '1000001');
        },
      );

      test(
        'in refuse mode a taken amount that is ours is returned, not refused',
        () async {
          final fixed = _retryEnv();
          env.script.add(Act.lose);
          await _err(_create(_client(), fixed: fixed));
          final inv = await _create(
            _client(),
            fixed: fixed,
            mode: AmountTakenMode.refuse,
          );
          expect(inv.id, invoiceIdOf(env.umids.first));
          expect(env.signs, 1);
        },
      );
    });

    group(
      'the lookup matches on creator, state, wallet, network, token and expiry',
      () {
        for (final change in <Map<String, dynamic>>[
          {'creator': 'e' * 64},
          {'state': 'paid'},
          {'state': 'cancelled'},
          {'state': null},
          {'kind': 'varnir.wallet'},
          {'wallet': w2},
          {'expires': 5},
          {'network': 'SEP'},
          {'token': usdt},
        ]) {
          test(
            'a matching-looking invoice with other terms is not ours: $change',
            () async {
              final fixed = _retryEnv();
              await _create(_client(), fixed: fixed);
              final iid = invoiceIdOf(env.umids.first);
              env.streams[iid] = {...env.streams[iid]!, ...change};
              final e = await _err(_create(_client(), fixed: fixed));
              expect(e.nextFreeAmount, '1000001');
              expect(env.signs, 1);
            },
          );
        }

        test('an entry with another expiry is not read at all', () async {
          final fixed = _retryEnv();
          env.streams[w1]!['openInvoices'] = <String, dynamic>{
            invoiceIndexKey('TRX-NILE', '#native', '7000000'): {
              'invoiceId': 'q3',
              'expires': _now() + 3600000,
            },
          };
          // q3 is no readable stream: a scan that touched it would be unknown.
          final inv = await _create(_client(), fixed: fixed);
          expect(inv.registered, isTrue);
          expect(env.signs, 1);
        });

        test(
          'a wallet of another key method is not listed for this call',
          () async {
            env.addWallet(w1);
            env.wallets
              ..clear()
              ..add(InvoiceWorld.wallet(w1, keyMethod: 'mpc-tss'));
            final inv = await _create(_client());
            expect(
              inv.walletId,
              w3,
              reason: 'a standard wallet was claimed instead',
            );
          },
        );

        test(
          'an index entry of another network or token is not scanned',
          () async {
            final fixed = _retryEnv();
            final exp = fixed - 180000 + invoiceDefaultTtlMs;
            (env.streams[w1]!['openInvoices'] = <String, dynamic>{
              invoiceIndexKey('SEP', '#native', '1000000'): {
                'invoiceId': 'q1',
                'expires': exp,
              },
              invoiceIndexKey('TRX-NILE', usdt, '1000000'): {
                'invoiceId': 'q2',
                'expires': exp,
              },
            });
            // q1 and q2 are not even readable streams: a scan that touched them
            // would be OUTCOME_UNKNOWN.
            final inv = await _create(_client(), fixed: fixed);
            expect(inv.registered, isTrue);
            expect(env.signs, 1);
          },
        );

        test(
          'a mismatching entry earlier in the scan does not hide our own invoice',
          () async {
            final fixed = _retryEnv();
            env.script.add(Act.lose);
            await _err(
              _create(
                _client(),
                amount: '2',
                fixed: fixed,
                mode: AmountTakenMode.nextFree,
              ),
            );
            final ours = env.streams[invoiceIdOf(env.umids.first)]!;
            // Another request that reused the token, at a LOWER amount: sorts
            // BEFORE ours in the scan.
            env.addOwnOpen(w1, '1000000', ours['expires'] as int);
            final inv = await _create(
              _client(),
              amount: '2',
              fixed: fixed,
              mode: AmountTakenMode.nextFree,
            );
            expect(inv.id, invoiceIdOf(env.umids.first));
            expect(env.signs, 1);
          },
        );

        test(
          'a mismatch on the first wallet does not hide our invoice on the next',
          () async {
            final fixed = _retryEnv();
            env.addWallet(w2);
            env.script.addAll([Act.refuse(_full), Act.lose]);
            await _err(_create(_client(), amount: '2', fixed: fixed));
            final ours = env.streams[invoiceIdOf(env.umids.first)]!;
            env.addOwnOpen(w1, '1000000', ours['expires'] as int);
            final inv = await _create(_client(), amount: '2', fixed: fixed);
            expect(inv.walletId, w2);
            expect(env.signs, 2);
          },
        );

        test(
          'token reuse is reported only when nothing acceptable was found, before signing',
          () async {
            final fixed = _retryEnv();
            env.addOwnOpen(w1, '1000000', fixed - 180000 + invoiceDefaultTtlMs);
            final e = await _err(_create(_client(), amount: '2', fixed: fixed));
            expect(e.code, VarnirErrorCode.validation);
            expect(env.sent, isEmpty);
            expect(e.message, contains('Nothing was signed'));
          },
        );

        test(
          'after a submit a mismatching entry is not ours: unknown, never "nothing was signed"',
          () async {
            final fixed = _retryEnv();
            env.onSubmit = (n, tx) => env.addOwnOpen(
              w1,
              '3000000',
              fixed - 180000 + invoiceDefaultTtlMs,
            );
            env.script.addAll([
              Act.dead,
              Act.refuse('Invoices - something else entirely'),
            ]);
            final e = await _err(
              _create(_client(twoGateways: true), amount: '2', fixed: fixed),
            );
            expect(e.code, VarnirErrorCode.outcomeUnknown);
            expect(e.message, isNot(contains('already used by another')));
            expect(env.signs, 1);
          },
        );

        test(
          'an unreadable invoice after a submit does not say nothing was signed',
          () async {
            final fixed = _retryEnv();
            env.onSubmit = (n, tx) {
              final iid = env.addOwnOpen(
                w1,
                '3000000',
                fixed - 180000 + invoiceDefaultTtlMs,
              );
              env.unreadable.add(iid);
            };
            env.script.addAll([
              Act.dead,
              Act.refuse('Invoices - something else entirely'),
            ]);
            final e = await _err(
              _create(_client(twoGateways: true), amount: '2', fixed: fixed),
            );
            expect(e.code, VarnirErrorCode.outcomeUnknown);
            expect(e.message, isNot(contains('Nothing was signed.')));
            expect(e.message, contains('Do not create it again'));
          },
        );

        for (final (delta, accepted) in [
          (-1, false),
          (0, true),
          (1, true),
          (5, true),
        ]) {
          test(
            'the next-free hit boundary is asked and above ($delta)',
            () async {
              final fixed = _retryEnv();
              final iid = env.addOwnOpen(
                w1,
                '${2000000 + delta}',
                fixed - 180000 + invoiceDefaultTtlMs,
              );
              final f = _create(
                _client(),
                amount: '2',
                fixed: fixed,
                mode: AmountTakenMode.nextFree,
              );
              if (accepted) {
                expect((await f).id, iid);
                expect(env.sent, isEmpty);
              } else {
                expect((await _err(f)).code, VarnirErrorCode.validation);
                expect(env.sent, isEmpty);
              }
            },
          );
        }

        test('a retry finds our invoice at an adjusted amount', () async {
          final fixed = _retryEnv();
          env.addForeignOpen(w1, '1000000');
          env.script.add(Act.lose);
          await _err(
            _create(_client(), fixed: fixed, mode: AmountTakenMode.nextFree),
          );
          expect(_amounts(), ['1000001']);
          final inv = await _create(
            _client(),
            fixed: fixed,
            mode: AmountTakenMode.nextFree,
          );
          expect(env.signs, 1, reason: 'no second invoice at 1000002');
          expect(
            [inv.rawAmount, inv.amountAdjusted, inv.id],
            ['1000001', true, invoiceIdOf(env.umids.first)],
          );
        });

        test(
          'a neighbour freed before the retry does not hide our invoice',
          () async {
            final fixed = _retryEnv();
            env.addForeignOpen(w1, '1000000');
            env.script.add(Act.lose);
            await _err(
              _create(_client(), fixed: fixed, mode: AmountTakenMode.nextFree),
            );
            env.removeOpen(w1, '1000000');
            final inv = await _create(
              _client(),
              fixed: fixed,
              mode: AmountTakenMode.nextFree,
            );
            expect(env.signs, 1, reason: 'no second invoice at 1000000');
            expect(
              [inv.id, inv.rawAmount, inv.amountAdjusted],
              [invoiceIdOf(env.umids.first), '1000001', true],
            );
          },
        );

        test('our invoice is found whatever amount it was signed at', () async {
          final fixed = _retryEnv();
          for (final a in ['1000000', '1000001', '1000002']) {
            env.addForeignOpen(w1, a);
          }
          env.script.add(Act.lose);
          await _err(
            _create(_client(), fixed: fixed, mode: AmountTakenMode.nextFree),
          );
          expect(_amounts(), ['1000003']);
          for (final gone in ['1000000', '1000001', '1000002']) {
            env.removeOpen(w1, gone);
          }
          final inv = await _create(
            _client(),
            fixed: fixed,
            mode: AmountTakenMode.nextFree,
          );
          expect(env.signs, 1);
          expect(inv.rawAmount, '1000003');
        });

        test(
          'an unreadable invoice stream is an unknown outcome, not "not ours"',
          () async {
            final fixed = _retryEnv();
            env.script.add(Act.lose);
            await _err(
              _create(_client(), fixed: fixed, mode: AmountTakenMode.nextFree),
            );
            env.unreadable.add(invoiceIdOf(env.umids.first));
            final e = await _err(
              _create(_client(), fixed: fixed, mode: AmountTakenMode.nextFree),
            );
            expect(e.code, VarnirErrorCode.outcomeUnknown);
            expect(env.signs, 1);
          },
        );

        test(
          'an entry whose invoice id is no stream id is unknown, never a crash',
          () async {
            final fixed = _retryEnv();
            env.streams[w1]!['openInvoices'] = {
              invoiceIndexKey('TRX-NILE', '#native', '7000000'): {
                'invoiceId': 'a:b',
                'expires': fixed - 180000 + invoiceDefaultTtlMs,
              },
            };
            final e = await _err(_create(_client(), fixed: fixed));
            expect(e.code, VarnirErrorCode.outcomeUnknown);
            expect(env.sent, isEmpty);
          },
        );
      },
    );
  });

  group('no token, every node fails', () {
    test(
      'is an unknown outcome with the no-blind-retry advice, not retryable',
      () async {
        env.addWallet(w1);
        env.script.add(Act.lose);
        final e = await _err(_create(_client()));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
        expect(e.retryable, isFalse);
        expect(e.message, contains('listInvoices'));
        expect(e.message, contains('fixedExpireAt from the start'));
        expect(e.message, contains('open invoices'));
        expect(e.message, isNot(contains('same fixedExpireAt')));
        expect(env.signs, 1);
      },
    );

    test('with a token it stays a retryable NODE_UNREACHABLE', () async {
      final fixed = _retryEnv();
      env.script.add(Act.dead);
      final e = await _err(_create(_client(), fixed: fixed));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(e.retryable, isTrue);
    });
  });

  group('a past token with a short expiresIn', () {
    test('still open at the lookup is found', () async {
      final fixed = _retryEnv();
      env.script.add(Act.lose);
      await _err(
        _create(
          _client(),
          fixed: fixed,
          expiresIn: const Duration(seconds: 200),
        ),
      );
      invoiceNowMs = () => fixed + 5000;
      final inv = await _create(
        _client(),
        fixed: fixed,
        expiresIn: const Duration(seconds: 200),
      );
      expect(inv.id, invoiceIdOf(env.umids.first));
      expect(env.signs, 1);
    });

    test('a miss is the lookup-only answer, never VALIDATION', () async {
      final fixed = _retryEnv();
      invoiceNowMs = () => fixed + 5000;
      final e = await _err(
        _create(
          _client(),
          fixed: fixed,
          expiresIn: const Duration(seconds: 150),
        ),
      );
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(env.sent, isEmpty);
    });

    test('a short expiresIn with a live token is still refused', () async {
      final fixed = _retryEnv();
      final e = await _err(
        _create(
          _client(),
          fixed: fixed,
          expiresIn: const Duration(seconds: 30),
        ),
      );
      expect(e.code, VarnirErrorCode.validation);
    });
  });

  group('the token registry is read from the agreed nodes', () {
    Map<String, Map<String, Map<String, dynamic>>> truth([
      Map<String, dynamic>? extra,
    ]) => {
      'TRX-NILE': {
        usdt: {'symbol': 'USDT', 'decimals': 6, ...?extra},
      },
    };

    test(
      'a lying gateway cannot choose the address or the decimals (symbol)',
      () async {
        env.addWallet(w1);
        env.registry = truth();
        env.gatewayRegistry = {
          'TRX-NILE': {
            'bad0bad0bad0bad0bad0bad0bad0bad0bad0bad0': {
              'symbol': 'USDT',
              'decimals': 18,
            },
          },
        };
        final inv = await _create(_client(), amount: '2.5', currency: 'USDT');
        expect(env.creates.single.invoice['token'], usdt);
        expect(env.creates.single.invoice['amount'], '2500000');
        expect(inv.token, usdt);
      },
    );

    test(
      'a lying gateway serving other decimals for the real address (address)',
      () async {
        env.addWallet(w1);
        env.registry = truth();
        env.gatewayRegistry = {
          'TRX-NILE': {
            usdt: {'symbol': 'USDT', 'decimals': 18},
          },
        };
        await _create(_client(), amount: '2.5', currency: usdt);
        expect(env.creates.single.invoice['amount'], '2500000');
      },
    );

    test(
      'an unreadable registry is a retryable NODE_UNREACHABLE and signs nothing',
      () async {
        env.addWallet(w1);
        env.registry = truth();
        env.unreadable.add(vecRegistryStream);
        final e = await _err(_create(_client(), currency: 'USDT'));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(e.retryable, isTrue);
        expect(env.sent, isEmpty);
      },
    );

    test('a dead node does not fall back to the gateway registry', () async {
      env.addWallet(w1);
      env.registry = truth();
      env.deadNodes.add('node1.test');
      final e = await _err(
        _create(env.clientFor(gatewayFallback: true), currency: 'USDT'),
      );
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(env.sent, isEmpty);
    });

    test('a disabled token is refused', () async {
      env.addWallet(w1);
      env.registry = truth({'enabled': false});
      for (final c in ['USDT', usdt]) {
        expect(
          (await _err(_create(_client(), currency: c))).code,
          VarnirErrorCode.validation,
        );
      }
      expect(env.sent, isEmpty);
    });

    test(
      'an ambiguous symbol, one match without decimals included, is an error',
      () async {
        env.addWallet(w1);
        env.registry = {
          'TRX-NILE': {
            usdt: {'symbol': 'USDT', 'decimals': 6},
            'aa' * 20: {'symbol': 'USDT'},
          },
        };
        final e = await _err(_create(_client(), currency: 'USDT'));
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('ambiguous'));
        expect(env.sent, isEmpty);
      },
    );

    test('decimals outside 0 to 36 are refused', () async {
      env.addWallet(w1);
      env.registry = truth({'decimals': 37});
      expect(
        (await _err(
          _create(_client(), amount: '0.${'0' * 36}1', currency: 'USDT'),
        )).code,
        VarnirErrorCode.validation,
      );
      expect(env.sent, isEmpty);
    });

    test(
      'a client with no registry stream id refuses a token by name',
      () async {
        env.addWallet(w1);
        final c = VarnirClient(
          VarnirClientOptions(
            identity: vecIdentity,
            privateKey: vecPrivateKey,
            gateways: const ['https://gw1.test'],
            apiBaseUrl: 'https://api.test',
            invoicesContract: testnetInvoicesContract,
            ledgerNodes: const ['https://node1.test'],
            httpClient: env.client,
          ),
        );
        final e = await _err(_create(c, currency: 'USDT'));
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('tokenRegistryStream'));
      },
    );
  });

  group('a retry never claims', () {
    test(
      'the first call names the wallet it claimed; the retry claims nothing',
      () async {
        env.listLag = true;
        env.script.add(Act.lose);
        final first = await _err(_create(_client()));
        expect(env.claimedChains, ['niles']);
        expect(first.walletId, w3);

        final fixed = _now() + 120000;
        final retry = await _err(_create(_client(), fixed: fixed));
        expect(
          retry.code,
          VarnirErrorCode.validation,
          reason: 'not retryable: an automated retry would loop',
        );
        expect(retry.message, contains('walletId'));
        expect(env.claimedChains, ['niles'], reason: 'a retry claims nothing');
        expect(env.signs, 1);
      },
    );

    test(
      'a retry with the walletId reads that wallet even when the index lags',
      () async {
        env.listLag = true;
        env.streams[w3] = InvoiceWorld.walletDoc(w3);
        final fixed = _now() + 120000;
        env.script.add(Act.lose);
        await _err(_create(_client(), chain: null, walletId: w3, fixed: fixed));
        final inv = await _create(
          _client(),
          chain: null,
          walletId: w3,
          fixed: fixed,
        );
        expect(env.signs, 1);
        expect(inv.id, invoiceIdOf(env.umids.first));
      },
    );

    test('with the token and every wallet full nothing is claimed', () async {
      final fixed = _retryEnv();
      final far = _now() + 3600000;
      for (var n = 0; n < 20; n++) {
        env.addForeignOpen(w1, '${5000000 + n}', far);
      }
      final e = await _err(_create(_client(), fixed: fixed));
      expect(env.claimedChains, isEmpty);
      expect(e.code, VarnirErrorCode.validation);
      expect(
        e.message,
        isNot(contains('Nothing was signed')),
        reason: 'a create WAS signed and refused',
      );
      expect(e.message, contains('nothing was committed'));
    });

    test(
      'with the token and no listed wallet at all it is VALIDATION with the hint',
      () async {
        final e = await _err(_create(_client(), fixed: _now() + 120000));
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('createWallet'));
        expect(env.claimedChains, isEmpty);
      },
    );
  });

  group('wallets: the contract checks, as walletRefusal reads them', () {
    test(
      'a present field counts even when null; depositFeeRule alone needs non-null',
      () async {
        env.addWallet(w1, extra: {'retired': null});
        env.addWallet(w2, extra: {'depositFeeRule': null});
        await _create(_client());
        expect(_wallets(), [w2]);
      },
    );

    for (final extra in <Map<String, dynamic>>[
      {'role': 'gas'},
      {'role': null},
      {'type': 'utxo'},
      {'utxoBook': {}},
      {'signed': 1},
      {'btc': null},
      {'sender': 'x'},
      {'umidActual': 'x'},
      {'preSignedStream': 'x'},
      {'replacedBy': 'x'},
      {'retired': true},
      {'mpcFrozen': true},
      {'mpcPurged': true},
      {'mpcProtocol': 'mpc2'},
      {'mpcProtocol': 'mpc2', 'diffConfirmed': {}},
      {'network': 'BTC'},
    ]) {
      test('other unusable wallets are skipped: $extra', () async {
        env.addWallet(w1, extra: extra);
        env.addWallet(w2);
        await _create(_client());
        expect(_wallets(), [w2]);
      });
    }

    test('a deposit role, a canary and a signed proof are usable', () async {
      env.addWallet(w1, extra: {'role': 'deposit'});
      env.addWallet(w2, extra: {'mpcProtocol': 'mpc2', 'mpcCanary': 'c'});
      env.addWallet(
        w3,
        extra: {
          'mpcProtocol': 'mpc2',
          'diffConfirmed': {'sig': 's'},
        },
      );
      await _create(_client());
      expect(_wallets(), [w1]);
      env.wallets.removeAt(0);
      await _create(_client(), amount: '2');
      expect(_wallets().last, w2);
      env.wallets.removeAt(0);
      await _create(_client(), amount: '3');
      expect(_wallets().last, w3);
    });

    test(
      'a ledger lifecycle refusal on the reuse path tries the next wallet',
      () async {
        env.addWallet(w1);
        env.addWallet(w2);
        env.script.add(
          Act.refuse(
            'Invoices - the wallet cannot take an invoice: the Advanced wallet has no canary signature or signed DiffConsensus proof yet',
          ),
        );
        final inv = await _create(_client());
        expect(inv.walletId, w2);
        expect(env.signs, 2);
      },
    );

    test('the wallet-id path refuses an empty address', () async {
      env.streams[w2] = InvoiceWorld.walletDoc(w2, {'address': ''});
      final e = await _err(_create(_client(), chain: null, walletId: w2));
      expect(e.code, VarnirErrorCode.validation);
      expect(env.sent, isEmpty);
    });

    test(
      'the wallet-id path refuses a wallet on another chain than asked',
      () async {
        env.streams[w2] = InvoiceWorld.walletDoc(w2);
        final e = await _err(_create(_client(), chain: 'sep', walletId: w2));
        expect(e.code, VarnirErrorCode.validation);
        expect(env.sent, isEmpty);
      },
    );
  });

  group('the pay-to address comes from the agreed ledger state', () {
    test(
      'a listed wallet whose address differs from the ledgers is skipped',
      () async {
        env.wallets.addAll([
          InvoiceWorld.wallet(w1, address: 'GATEWAY-LIE'),
          InvoiceWorld.wallet(w2),
        ]);
        env.streams[w1] = InvoiceWorld.walletDoc(w1, {
          'address': 'LEDGER-ADDR',
        });
        env.streams[w2] = InvoiceWorld.walletDoc(w2);
        final inv = await _create(_client());
        expect(inv.walletId, w2);
        expect(inv.address, 'addr-b2');
        expect(inv.wallets!.single.address, 'addr-b2');
        expect(_wallets(), [w2]);
      },
    );

    test('the returned address is the ledgers', () async {
      env.wallets.add(InvoiceWorld.wallet(w1, address: 'LEDGER-ADDR'));
      env.streams[w1] = InvoiceWorld.walletDoc(w1, {'address': 'LEDGER-ADDR'});
      final inv = await _create(_client());
      expect(inv.address, 'LEDGER-ADDR');
      expect(inv.wallets!.single.address, 'LEDGER-ADDR');
    });

    test('a retry-found invoice carries the ledgers address', () async {
      final fixed = _now() + 120000;
      env.wallets.add(InvoiceWorld.wallet(w1, address: 'LEDGER-ADDR'));
      env.streams[w1] = InvoiceWorld.walletDoc(w1, {'address': 'LEDGER-ADDR'});
      env.script.add(Act.lose);
      await _err(_create(_client(), fixed: fixed));
      final inv = await _create(_client(), fixed: fixed);
      expect(inv.address, 'LEDGER-ADDR');
      expect(env.signs, 1);
    });

    test('a named wallet carries the ledgers address', () async {
      env.streams[w2] = InvoiceWorld.walletDoc(w2, {'address': 'NAMED-ADDR'});
      final inv = await _create(_client(), chain: null, walletId: w2);
      expect(inv.address, 'NAMED-ADDR');
    });

    test(
      'a listed wallet the nodes agree does not exist is unusable, not an outage',
      () async {
        env.wallets.add(InvoiceWorld.wallet(w1));
        final inv = await _create(_client());
        expect(inv.walletId, w3);
        expect(env.claimedChains, ['niles']);
      },
    );

    for (final change in <Map<String, dynamic>>[
      {'owner': 'f' * 64},
      {'owner': null},
      {'network': 'sep'},
      {'network': 'unknown-net'},
      {'address': null},
      {'address': ''},
      {'address': 5},
    ]) {
      test(
        'a listed wallet the ledger does not bind is never signed for: $change',
        () async {
          env.wallets.addAll([
            InvoiceWorld.wallet(w1),
            InvoiceWorld.wallet(w2),
          ]);
          env.streams[w1] = {...InvoiceWorld.walletDoc(w1), ...change};
          env.streams[w2] = InvoiceWorld.walletDoc(w2);
          final inv = await _create(_client());
          expect(inv.walletId, w2);
          expect(_wallets(), [w2]);
        },
      );
    }

    test(
      'a claim answer naming another address than the ledger is refused and named',
      () async {
        env.claimAnswerAddress = 'GATEWAY-LIE';
        env.claimLedgerAddress = 'LEDGER-NEW';
        final e = await _err(_create(_client()));
        expect(env.sent.where((s) => s.entry == 'create'), isEmpty);
        expect(e.walletId, w3);
      },
    );

    test(
      "the claimed wallet's address is the ledgers when they agree",
      () async {
        env.claimLedgerAddress = 'LEDGER-NEW';
        final inv = await _create(_client());
        expect(inv.address, 'LEDGER-NEW');
      },
    );

    test(
      'a claimed wallet the ledger does not show as ours is refused and named',
      () async {
        env.assignOwnerAs = 'f' * 64;
        final e = await _err(_create(_client()));
        expect(env.creates, isEmpty);
        expect(e.walletId, w3);
      },
    );

    test('a claimed wallet a node has not applied yet is read again', () async {
      env.lagOwner[w3] = 3;
      final inv = await _create(_client(), newWallet: true);
      expect(inv.walletId, w3);
      expect(env.claimedChains, ['niles']);
      expect(env.signs, 1);
    });

    test(
      'a claimed wallet that stays invisible is retryable by walletId, never claimed again',
      () async {
        env.lagOwner[w3] = 99;
        final e = await _err(_create(_client(), newWallet: true));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
        expect(e.walletId, w3);
        expect(env.creates, isEmpty);
        expect(env.claimedChains, ['niles']);
        env.lagOwner.clear();
        final inv = await _create(_client(), chain: null, walletId: w3);
        expect(inv.walletId, w3);
        expect(env.claimedChains, ['niles']);
      },
    );

    test('the claimed-wallet read backs off 0.25/0.5/1/2/4 s', () {
      // The real constant; tests replace it with zeros.
      restore();
      expect(
        [for (final d in claimedWalletReadDelays) d.inMilliseconds],
        [250, 500, 1000, 2000, 4000],
      );
      restore = fastInvoiceTiming();
    });
  });

  group('failed reads are never absent, unusable or not ours', () {
    test(
      'an unreadable listed wallet is never signed for nor replaced by a claim',
      () async {
        env.addWallet(w1);
        env.unreadable.add(w1);
        final e = await _err(_create(_client()));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(env.sent, isEmpty);
        expect(env.claimedChains, isEmpty);
      },
    );

    test(
      'an unreadable listed wallet never triggers a claim, though another was unusable',
      () async {
        env.addWallet(w1, extra: {'retired': true});
        env.addWallet(w2);
        env.unreadable.add(w2);
        final e = await _err(_create(_client()));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(env.claimedChains, isEmpty);
        expect(env.sent, isEmpty);
      },
    );

    test(
      'a claim happens only when every listed wallet was read and found unusable',
      () async {
        env.addWallet(w1, extra: {'retired': true});
        env.addWallet(w2, extra: {'mpcFrozen': true});
        final inv = await _create(_client());
        expect(env.claimedChains, ['niles']);
        expect(inv.walletId, w3);
      },
    );

    test(
      'without a token an unreadable named wallet is a retryable read error',
      () async {
        env.addWallet(w1);
        env.unreadable.add(w1);
        final e = await _err(_create(_client(), chain: null, walletId: w1));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(e.retryable, isTrue);
        expect(env.sent, isEmpty);
      },
    );

    test('an agreed absence of the named wallet is not found', () async {
      final e = await _err(_create(_client(), chain: null, walletId: w2));
      expect(e.code, VarnirErrorCode.notFound);
    });

    test('with the invoice reads the gateway fallback is never used', () async {
      env.addWallet(w1);
      env.deadNodes.add('node1.test');
      final c = env.clientFor(gatewayFallback: true);
      final e = await _err(_create(c));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(env.gatewayStreamReads, isEmpty);
      expect(env.sent, isEmpty);
    });

    test('a named wallet is not read through a gateway either', () async {
      env.addWallet(w1);
      env.deadNodes.add('node1.test');
      final c = env.clientFor(gatewayFallback: true);
      final e = await _err(_create(c, chain: null, walletId: w1));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(env.gatewayStreamReads, isEmpty);
    });

    test('a cancel is not read through a gateway either', () async {
      env.streams[invInvoice] = {
        'kind': 'varnir.invoice',
        'state': 'open',
        'creator': vecIdentity,
        'wallet': w1,
      };
      env.deadNodes.add('node1.test');
      final e = await _err(
        env.clientFor(gatewayFallback: true).cancelInvoice(invInvoice),
      );
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(env.gatewayStreamReads, isEmpty);
      expect(env.sent, isEmpty);
    });
  });

  group('the read quorum', () {
    final other = 'a' * 64;

    test(
      'the testnet contract keeps the client setting: one node answers',
      () async {
        env.addWallet(w1);
        await _create(
          env.clientFor(
            nodes: const ['https://node1.test', 'https://node2.test'],
          ),
        );
        expect(env.reads, isNotEmpty);
        expect(env.reads.every((r) => r.$1 == 'node1.test'), isTrue);
      },
    );

    test(
      'another contract needs two agreeing nodes whatever the setting',
      () async {
        env.addWallet(w1);
        final inv = await _create(
          env.clientFor(
            nodes: const ['https://node1.test', 'https://node2.test'],
            invoicesContract: other,
          ),
        );
        expect(inv.registered, isTrue);
        final hosts = {for (final r in env.reads) r.$1};
        expect(hosts, {'node1.test', 'node2.test'});
        expect(env.creates.single.tx[r'$contract'], '$other@1');
      },
    );

    test(
      'fewer configured nodes than the quorum is VALIDATION up front, nothing read or signed',
      () async {
        env.addWallet(w1);
        final c = env.clientFor(invoicesContract: other);
        final e = await _err(_create(c));
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('at least 2'));
        expect(env.sent, isEmpty);
        expect(env.reads, isEmpty);
        expect(
          (await _err(c.cancelInvoice(invInvoice))).code,
          VarnirErrorCode.validation,
        );
        final tight = env.clientFor(
          nodes: const ['https://node1.test', 'https://node2.test'],
          invoicesContract: testnetInvoicesContract,
          quorum: 3,
        );
        expect((await _err(_create(tight))).code, VarnirErrorCode.validation);
      },
    );

    test('an explicit opt-in allows one node for another contract', () async {
      env.addWallet(w1);
      final inv = await _create(
        env.clientFor(invoicesContract: other, allowSingleNode: true),
      );
      expect(inv.registered, isTrue);
    });

    test(
      'with two required nodes one dead node means the read does not agree',
      () async {
        env.addWallet(w1);
        env.deadNodes.add('node2.test');
        final c = env.clientFor(
          nodes: const ['https://node1.test', 'https://node2.test'],
          invoicesContract: other,
        );
        final e = await _err(_create(c));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(env.sent, isEmpty);
        expect(env.claimedChains, isEmpty);
      },
    );
  });

  group('next_free_amount is only set where the SDK computed it', () {
    test('errors built from node text never carry a next free amount', () {
      const text = 'Invoices - INVOICE_AMOUNT_TAKEN 1000001: an open invoice';
      for (final code in [
        VarnirErrorCode.contractRejected,
        VarnirErrorCode.outcomeUnknown,
        VarnirErrorCode.notOwner,
        VarnirErrorCode.tenantNeedsGateway,
      ]) {
        expect(VarnirError(code, text).nextFreeAmount, isNull);
      }
      expect(VarnirError.rejection(text).nextFreeAmount, isNull);
      expect(
        VarnirError.rejection(text, afterTransportFailure: true).nextFreeAmount,
        isNull,
      );
    });

    test('the unknown-outcome and tenancy wrappers carry none', () async {
      env.addWallet(w1);
      env.script.addAll([
        Act.dead,
        Act.refuse('Invoices - INVOICE_AMOUNT_TAKEN 1000001: x'),
      ]);
      final e = await _err(
        _create(_client(twoGateways: true), mode: AmountTakenMode.nextFree),
      );
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(e.message, contains('1000001'));
      expect(e.nextFreeAmount, isNull);

      env.script.add(
        Act.refuse(
          'Invoices - this identity belongs to a tenancy ... INVOICE_AMOUNT_TAKEN 7',
        ),
      );
      final t = await _err(_create(_client()));
      expect(t.code, VarnirErrorCode.contractRejected);
      expect(t.nextFreeAmount, isNull);
    });

    test('an owner-key refusal naming a number carries none', () async {
      env.addWallet(w1);
      env.script.add(
        Act.refuse(
          "Invoices - only the identity's own owner key may create (INVOICE_AMOUNT_TAKEN 9)",
        ),
      );
      final e = await _err(_create(_client()));
      expect(e.code, VarnirErrorCode.notOwner);
      expect(e.nextFreeAmount, isNull);
    });

    test('a scanner refusal carries none', () async {
      env.apiRefusals.add('bad INVOICE_AMOUNT_TAKEN 5');
      final e = await _err(_client().registerInvoice('a' * 64, name: 'x'));
      expect(e.nextFreeAmount, isNull);
    });
  });

  group('Transaction Exists on a create', () {
    for (final oldBuild in [false, true]) {
      test(
        'with the token it returns the open invoice its umid names, and '
        'registers it (build ${oldBuild ? 'below' : 'at or above'} 51103)',
        () async {
          env.oldBuild = oldBuild;
          final fixed = _retryEnv();
          await _create(_client(), fixed: fixed);
          // The wallet's index no longer shows it (a stale read), so only the
          // umid finds it.
          env.streams[w1]!['openInvoices'] = <String, dynamic>{};
          env.api.clear();
          final inv = await _create(_client(), fixed: fixed);
          expect(inv.id, invoiceIdOf(env.umids.first));
          expect(inv.umid, env.umids.first);
          expect(env.umids, hasLength(1));
          expect(env.signs, 2);
          expect((env.api.last['body'] as Map)['ledgerInvoiceId'], inv.id);
        },
      );
    }

    test(
      'without the token it is OUTCOME_UNKNOWN, never CONTRACT_REJECTED',
      () async {
        env.addWallet(w1);
        env.script.add(Act.refuse('Transaction Exists : abc'));
        final e = await _err(_create(_client()));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
        expect(e.message, contains('listInvoices'));
      },
    );

    test('one whose invoice is not on the ledger is OUTCOME_UNKNOWN', () async {
      final fixed = _retryEnv();
      env.script.add(Act.refuse('Transaction Exists : abc'));
      final e = await _err(_create(_client(), fixed: fixed));
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(e.invoiceId, isNull);
    });

    for (final (what, change) in <(String, Map<String, dynamic>)>[
      ('another creator', {'creator': otherIdentity}),
      ('another wallet', {'wallet': w2}),
      ('another kind', {'kind': 'varnir.other'}),
      ('a malformed amount', {'amount': '1e6'}),
      ('an unknown state', {'state': 'held'}),
    ]) {
      test('one whose invoice has $what is OUTCOME_UNKNOWN', () async {
        final fixed = _retryEnv();
        await _create(_client(), fixed: fixed);
        final id = invoiceIdOf(env.umids.first);
        env.streams[id] = {...env.streams[id]!, ...change};
        env.streams[w1]!['openInvoices'] = <String, dynamic>{};
        final e = await _err(_create(_client(), fixed: fixed));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
        expect(env.umids, hasLength(1));
      });
    }

    test(
      'a paid invoice of another creator is never ALREADY_SETTLED',
      () async {
        final fixed = _retryEnv();
        await _create(_client(), fixed: fixed);
        final id = invoiceIdOf(env.umids.first);
        env.streams[id] = {
          ...env.streams[id]!,
          'state': 'paid',
          'creator': otherIdentity,
        };
        env.removeOpen(w1, '1000000');
        final e = await _err(_create(_client(), fixed: fixed));
        expect(e.code, VarnirErrorCode.outcomeUnknown);
      },
    );

    test(
      'after a transport failure it also finds the invoice by its umid',
      () async {
        final fixed = _retryEnv();
        await _create(_client(), fixed: fixed);
        env.streams[w1]!['openInvoices'] = <String, dynamic>{};
        // gw1 does not answer; gw2 answers that these bytes are on the ledger.
        env.script.add(Act.dead);
        final inv = await _create(_client(twoGateways: true), fixed: fixed);
        expect(inv.id, invoiceIdOf(env.umids.first));
        expect(env.umids, hasLength(1));
      },
    );
  });

  group('what an error says was signed', () {
    test('after signed creates were refused the error never says nothing was '
        'signed (unreadable wallet)', () async {
      env.addWallet(w1);
      env.addWallet(w2);
      env.script.add(Act.refuse(_full));
      env.onSubmit = (n, tx) {
        if (n == 1) env.unreadable.add(w2);
      };
      final e = await _err(_create(_client()));
      expect(e.code, VarnirErrorCode.nodeUnreachable);
      expect(
        e.message,
        contains(
          'Every create this call signed was refused, so nothing was '
          'committed.',
        ),
      );
      expect(e.message, isNot(contains('Nothing was signed')));
    });

    test('a wallet claimed after a signed, refused create is not yet visible: '
        'the error says the creates were refused', () async {
      env.addWallet(w1);
      env.script.add(Act.refuse(_full));
      env.lagOwner[w3] = 100;
      final e = await _err(_create(_client()));
      expect(e.code, VarnirErrorCode.outcomeUnknown);
      expect(e.walletId, w3);
      expect(e.message, contains('Every create this call signed was refused'));
      expect(e.message, isNot(contains('Nothing was signed')));
    });

    test(
      'a next amount too long on the second wallet, after the first refused a '
      'signed create, says so',
      () async {
        env.addWallet(w1);
        env.addWallet(w2);
        env.addOwnOpen(w2, '9' * 30, _now() + 3600000);
        env.script.add(Act.refuse(_full));
        final e = await _err(
          _create(
            _client(),
            amount: '${'9' * 24}.999999',
            mode: AmountTakenMode.nextFree,
          ),
        );
        expect(e.code, VarnirErrorCode.validation);
        expect(
          e.message,
          contains('Every create this call signed was refused'),
        );
        expect(env.signs, 1);
      },
    );

    test(
      'before any signature the same errors say nothing was signed',
      () async {
        env.addWallet(w1);
        env.unreadable.add(w1);
        final e = await _err(_create(_client()));
        expect(e.code, VarnirErrorCode.nodeUnreachable);
        expect(e.message, contains('Nothing was signed.'));
        expect(env.signs, 0);
      },
    );
  });

  group('the deposit minimum', () {
    test(
      'an amount below the native minimum is VALIDATION before any wallet is '
      'read or anything signed',
      () async {
        env.addWallet(w1);
        // Tron Nile's testnet native minimum is 0.1 TRX.
        final e = await _err(_create(_client(), amount: '0.099999'));
        expect(e.code, VarnirErrorCode.validation);
        expect(
          e.message,
          'The minimum payment on Tron Nile is 0.1 TRX. Smaller deposits are '
          'not registered, so this invoice could never be paid. Nothing was '
          'signed.',
        );
        expect(env.sent, isEmpty);
        expect(env.claimedChains, isEmpty);
        expect([for (final r in env.reads) ...r.$2], isNot(contains(w1)));
      },
    );

    test('an amount exactly at the minimum is invoiced', () async {
      env.addWallet(w1);
      await _create(_client(), amount: '0.1');
      expect(env.creates.single.invoice['amount'], '100000');
    });

    test('a stablecoin below one whole unit is refused; a token with no known '
        'value is not gated', () async {
      env.addWallet(w1);
      final other = '77' * 20;
      env.registry = {
        'TRX-NILE': {
          usdt: {'symbol': 'USDT', 'decimals': 6},
          other: {'symbol': 'ZZZ', 'decimals': 6},
        },
      };
      final e = await _err(_create(_client(), amount: '0.5', currency: 'USDT'));
      expect(e.code, VarnirErrorCode.validation);
      expect(
        e.message,
        startsWith('The minimum payment on Tron Nile is 1 USDT.'),
      );
      expect(env.sent, isEmpty);
      await _create(_client(), amount: '0.000001', currency: 'ZZZ');
      expect(env.creates.single.invoice['amount'], '1');
    });
  });

  group('member-signed tenancy invoices', () {
    final tenant = '7e' * 32;
    const asset = 'TRX-NILE:$usdt';
    const day = 86400000;
    final rule = {
      'service': {
        'bps': 100,
        'assets': {
          asset: {'min': '250000', 'flat': '0'},
        },
      },
      'deposit': {
        'bps': 50,
        'assets': {
          asset: {'min': '100000', 'flat': '0'},
        },
      },
    };
    final ceiling = {
      'service': {
        'bps': 120,
        'assets': {
          asset: {'min': '500000', 'flat': '100000'},
        },
      },
      'deposit': {
        'bps': 100,
        'assets': {
          asset: {'min': '500000', 'flat': '0'},
        },
      },
      'version': 1,
    };
    Map<String, dynamic> master([
      Map<String, dynamic> o = const {},
      Map<String, dynamic> ruleExtra = const {'memberSigned': true},
    ]) => {
      'kind': 'varnir.tenant',
      'tenantId': tenant,
      'signing': {'mode': 'membership', 'leaseMs': 30 * day},
      'suspended': false,
      'feeConfig': {
        'version': 3,
        'shards': 4,
        'rates': <String, dynamic>{},
        'invoiceFee': {...rule, ...ruleExtra},
      },
      'invoiceFeeCeiling': ceiling,
      ...o,
    };
    void member([Map<String, dynamic>? m, Map<String, dynamic> tm = const {}]) {
      final mm = m ?? master();
      env.streams[tenant] = mm;
      env.streams[vecIdentity] = {
        'tm': {
          'h': tenantMemberHash(mm, vecIdentity),
          'issued': 10,
          'expires': _now() + 10 * day,
          'm': tenant,
          ...tm,
        },
      };
      env.registry = {
        'TRX-NILE': {
          usdt: {'symbol': 'USDT', 'decimals': 6},
        },
      };
      env.addWallet(w1);
    }

    Future<CreatedInvoice> usdtCreate({int? fixed, bool newWallet = false}) =>
        _create(
          _client(),
          amount: '100',
          currency: 'USDT',
          fixed: fixed,
          newWallet: newWallet,
        );

    test(
      'a member of a tenancy that allows them signs a tenancy invoice itself',
      () async {
        member();
        final inv = await usdtCreate();
        final sent = env.creates.single;
        final tx = sent.tx;
        expect(tx.keys.toList(), [
          r'$namespace',
          r'$contract',
          r'$entry',
          r'$i',
          r'$o',
          r'$expire',
          r'$r',
        ]);
        final fees = invoiceTermsFor(master(), 3, 'TRX-NILE', usdt);
        final shard = shardStreamId(
          tenant,
          shardIndexFor(
            vecIdentity,
            master()['feeConfig'] as Map<String, dynamic>,
          ),
        );
        final owner = (tx[r'$i'] as Map)['owner'] as Map;
        expect((tx[r'$i'] as Map).keys, ['owner'], reason: 'no \$i.tenant');
        expect(owner['tenant'], {
          'id': tenant,
          'version': 3,
          'maxFee': '0',
          'invoiceFee': fees,
        });
        expect(tx[r'$o'], {
          'wallet': {r'$stream': w1},
          'tenant': {r'$stream': shard},
        });
        expect(tx[r'$r'], {'tenant': tenant});
        expect(tx[r'$expire'] as int, lessThanOrEqualTo(_now() + 3600000));
        expect(sent.sigs.keys, [vecIdentity], reason: 'the member alone signs');
        expect(sent.signatureOk, isTrue);
        expect(
          sent.gateway,
          'node1.test',
          reason: "entered at the tenancy's node",
        );
        expect(inv.tenant!.id, tenant);
        expect(inv.tenant!.shardId, shard);
        expect(inv.tenant!.fees, fees);
        expect(inv.rawAmount, '100000000');
      },
    );

    test(
      'a member-signed retry with the token is looked up like a hub one',
      () async {
        member();
        final fixed = _now() + 120000;
        env.script.add(Act.lose);
        await _err(usdtCreate(fixed: fixed));
        final inv = await usdtCreate(fixed: fixed);
        expect(env.signs, 1);
        expect(inv.id, invoiceIdOf(env.umids.first));
        expect(env.creates.first.tx[r'$expire'], fixed);
      },
    );

    for (final (label, m) in [
      ('the rule has no memberSigned', master(const {}, const {})),
      (
        'live signing',
        master({
          'signing': {'mode': 'live'},
        }),
      ),
      ('no signing (live)', {...master()}..remove('signing')),
    ]) {
      test('a member whose tenancy does not allow member-signed invoices is '
          'VALIDATION before signing ($label)', () async {
        member(m);
        final e = await _err(usdtCreate());
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('does not allow member-signed invoices'));
        expect(e.message, isNot(contains('gateway')));
        expect(env.sent, isEmpty);
      });
    }

    test('a revoked membership is TENANT_NOT_MEMBER before signing', () async {
      member(master({'revokedBefore': 50}));
      expect((await _err(usdtCreate())).code, VarnirErrorCode.tenantNotMember);
      expect(env.sent, isEmpty);
    });

    // No membership lease (2026-11-30): expires is not read.
    for (final offset in [-1, 60000]) {
      test(
        'no lease: a record with expires at now ${offset < 0 ? '-' : '+'} '
        '${offset.abs()} ms is still a member and signs a tenancy invoice',
        () async {
          member(null, {'expires': _now() + offset});
          final inv = await usdtCreate();
          expect(inv.tenant, isNotNull);
          expect(env.sent, isNotEmpty);
        },
      );
    }

    test(
      'an asset the tenancy does not invoice is VALIDATION before signing',
      () async {
        member();
        final e = await _err(_create(_client(), amount: '1'));
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('does not invoice TRX-NILE:#native'));
        expect(env.sent, isEmpty);
      },
    );

    test('a sub-tenancy member is refused (no invoice fees yet)', () async {
      member(master({'parentId': 'aa' * 32}));
      expect((await _err(usdtCreate())).code, VarnirErrorCode.validation);
      expect(env.sent, isEmpty);
    });

    test(
      'an older membership record that names no tenancy is VALIDATION',
      () async {
        member(null, {'m': null});
        expect((await _err(usdtCreate())).code, VarnirErrorCode.validation);
        expect(env.sent, isEmpty);
      },
    );

    test(
      'an unreadable identity or tenancy signs nothing (retryable)',
      () async {
        member();
        env.unreadable.add(vecIdentity);
        expect(
          (await _err(usdtCreate())).code,
          VarnirErrorCode.nodeUnreachable,
        );
        env.unreadable
          ..remove(vecIdentity)
          ..add(tenant);
        expect(
          (await _err(usdtCreate())).code,
          VarnirErrorCode.nodeUnreachable,
        );
        expect(env.sent, isEmpty);
      },
    );

    test("a member's wallet carrying its own tenancy's deposit fee takes the "
        "invoice; another tenancy's does not", () async {
      member();
      env.wallets
        ..clear()
        ..add(InvoiceWorld.wallet(w1))
        ..add(InvoiceWorld.wallet(w2));
      env.streams[w1] = InvoiceWorld.walletDoc(w1, {
        'depositFeeRule': {'tenantId': 'other'},
      });
      env.streams[w2] = InvoiceWorld.walletDoc(w2, {
        'depositFeeRule': {'tenantId': tenant},
      });
      final inv = await usdtCreate();
      expect(inv.walletId, w2);
      expect(_wallets(), [w2]);
    });

    test('the ledger refusing a member-signed create (flag turned off meanwhile) '
        'is TENANT_NEEDS_GATEWAY', () async {
      member();
      env.script.add(
        Act.refuse(
          "Invoices - this tenancy approves each invoice: name your shard in "
          "\$i.tenant, signed by the tenancy's key (its gateway), or ask the "
          'tenancy to allow member-signed invoices',
        ),
      );
      final e = await _err(usdtCreate());
      expect(e.code, VarnirErrorCode.contractRejected);
      expect(
        e.message,
        startsWith(
          'This identity belongs to a tenancy that does not allow member-signed invoices',
        ),
      );
    });

    test('a member-signed retry finds its first invoice even after the tenancy '
        'turned memberSigned off', () async {
      member();
      final fixed = _now() + 120000;
      env.script.add(Act.lose);
      await _err(usdtCreate(fixed: fixed));
      env.streams[tenant] = master(const {}, const {});
      final inv = await usdtCreate(fixed: fixed);
      expect(inv.id, invoiceIdOf(env.umids.first));
      expect(env.signs, 1);
    });

    test(
      'a tenancy not in membership signing gets its own wording (VALIDATION)',
      () async {
        member(
          master({
            'signing': {'mode': 'live'},
          }),
        );
        final e = await _err(usdtCreate());
        expect(e.code, VarnirErrorCode.validation);
        expect(e.message, contains('signs every transaction itself'));
      },
    );

    test(
      'without a token a member refusal comes before any wallet is claimed',
      () async {
        member(master(const {}, const {}));
        env.wallets.clear();
        final e = await _err(usdtCreate(newWallet: true));
        expect(e.code, VarnirErrorCode.validation);
        expect(env.claimedChains, isEmpty);
      },
    );
  });
}
