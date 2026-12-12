# `varnir` — the Varnir SDK for Dart and Flutter

The Dart sibling of [`@varnir/chain-client`](https://www.npmjs.com/package/@varnir/chain-client) and the Python,
.NET, Kotlin/Java, Go, PHP and Rust SDKs. Every one of them implements the
same core contract, so an amount, a network code, a transaction's bytes and
an error code mean the same thing in every language. This port is held to the
TypeScript reference by the shared golden vectors, not by reading it and
hoping.

It is written for Flutter apps and Dart servers alike: pure Dart, no
`dart:io` in the library, and every request goes through a
[`package:http`](https://pub.dev/packages/http) `Client` you can supply.

## It implements no cryptography

Signing, key generation, BIP-39 phrase recovery and canonical JSON all come
from Activeledger's own Dart SDK, [`activeledger`](https://pub.dev/packages/activeledger)
(pinned to 1.0.0). Webhook HMACs come from
[`package:crypto`](https://pub.dev/packages/crypto). What is here is the
Varnir half: amounts, networks, the error taxonomy, the identity hash, the
transaction shapes and the client over them.

Standards it follows rather than inventing:

| What | Standard |
| --- | --- |
| secp256k1 signatures | RFC 6979 deterministic ECDSA, low-S — byte-identical to the reference |
| Post-quantum signatures | ML-DSA-65 (FIPS 204); Falcon-512 via an add-on |
| Recovery phrases | BIP-39, with checksum validation |
| Webhook signatures | HMAC-SHA256, `v1=` hex, timestamped against replay |
| HTTP | `package:http` `Client`, injectable and mockable (`MockClient`) |
| Errors | one `VarnirError implements Exception` with a stable `code` |

## Install

The package is not on pub.dev yet (`publish_to: none`). Depend on it by path
from a checkout of this repository:

```yaml
dependencies:
  varnir:
        path: path/to/sdk-dart
```

Dart 3.10 or later.

## Use it

```dart
import 'package:varnir/varnir.dart';

Future<void> main() async {
  // A new identity: generate a key and onboard it. Keep privateKey secret -
  // it never leaves this process.
  final key = generateKey(); // ml-dsa-65
  final client = await VarnirClient.onboard(VarnirClientOptions(
    privateKey: key.privateKey,
    gateways: ['https://gateway.example'],
    onboardContract: '<onboard contract id>',
    transferContract: '<transfer contract id>',
    tokenRegistryStream: '<token registry stream id>',
  ));
  print('identity ${client.identity}');

  // Send 1.5 TRX. To a Varnir identity or wallet this settles in one ledger round,
  // with no gas; to any other address it is an L1 withdrawal.
  final sent = await client.send(chain: 'niles', to: '<address or identity>', amount: '1.5');
  if (sent.held) {
    print('held for a co-signature: proposal ${sent.proposalId}');
  } else {
    print('settled on ${sent.settledOn}: ${sent.umid}');
  }
}
```

An identity that already exists uses the constructor instead:
`VarnirClient(VarnirClientOptions(identity: ..., privateKey: ..., gateways: [...]))`.

Recover a key from a phrase with `deriveKeyFromPhrase(phrase)`. The same
twelve words give the same key in every Varnir SDK; the tests check that
against values the TypeScript reference and upstream's Go SDK agree on.

### What is here

- **Identity and keys:** `generateKey`, `deriveKeyFromPhrase`, `computeIdentity`,
  `VarnirClient.onboard`, `getIdentityStream`, `identityExists`.
- **Balances:** `getBalances` returns one `VarnirBalance` per partition:
  `raw` and `amount`, `reserved` (what this identity's own open orders
  commit), `available`, `held` (what approved orders hold) and
  `reservedKnown` (false when the order book could not be read).
- **Sending:** `send` (with `settlement`, `ref`/`repeat`, payout `speed`),
  `transferOnLedger`, `getTransfer`, `waitForTransfer`,
  `getDeposit`, `listTransactions`.
- **New-recipient holds:** a first payment to a new recipient can be held
  for 24 hours (`SendResult.hold`). `getTransferHold`, `speedUpTransfer`
  (owner key plus the emailed code), `cancelHeldTransfer`,
  `getWithdrawalHoldSetting`, `setWithdrawalHold`, `learnKnownAddresses`.
  `waitForTransfer` refuses a held payment with `WITHDRAWAL_HELD` at once.
- **Tenant-tagged transfers:** `transferOnLedger(tenant: TenantRef(id: ...))`,
  for an identity that joined a tenant in `membership` signing. The SDK reads
  the tenant master, a sub-tenant's parent and the member's own `tm` record
  straight from the public ledger nodes (`POST /a/stream`, the first node that
  answers is believed; `nodeReadQuorum: 2` requires 2 of 4 to agree), builds the tagged transfer, signs it with
  the sender's key only and sends it to the ledger node the tenant hashes to.
  No tenant gateway is involved. Needs `VarnirClientOptions.ledgerNodes`
  (node1..node4, in that order); see `nodeReadQuorum` and
  `nodeReadGatewayFallback`. `buildMembershipTransfer`, `readStreamsFromNodes`
  and `entryNodeOrder` are exported for callers who want the pieces.
- **Treasury approval:** `getTransferProposal`, `listPendingApprovals`,
  `watchPendingApprovals`, `confirmTransfer`, `voidTransfer`,
  `setApprovalThreshold`, `setApprovalThresholdPerAsset`.
- **Ledger keys:** `addKey` with a `role` (`offledger`, `proposer`,
  `verifier`, `dual`, `readonly`), `scopes`, a `SpendPolicy`, an approval
  threshold and an `expire`; `removeKey`, `listLedgerKeys`.
- **Social recovery with guardian identities:** guardians are Varnir
  identities that sign with their own owner key, never email addresses.
  Owner: `setupRecovery` (3 to 10 guardians, threshold from 2 to the count
  minus 1), `updateRecovery` (applied after 48 hours; `revert: true` drops a
  staged change), `disableRecovery`, `cancelRecovery` (the veto, at any
  point). Guardian: `acknowledgeGuardian`, `approveRecovery`. Payer: `getRecoveryBond`, `bondRecovery`,
  `releaseRecoveryBond`. New key: `VarnirClient.startRecovery(options,
  target:, payer:)` (returns the session client), then `finalizeRecovery`
  after the 48-hour wait or `expireRecovery`. Reads: `getRecoveryConfig`,
  `getRecovery`, `VarnirClient.recoveryIds`. Pure helpers: the
  `recovery*Input` builders, `recoveryTxBody`, `effectiveRecoveryConfig`,
  `acknowledgedGuardians`, `isRecoveryProtected`, `recoveryEpochOf`,
  `recoveryBondSplit`, `recoveryRefusal` (a contract refusal in plain
  words). Needs `recoveryContract` and `ledgerNodes`: every request goes
  straight to the ledger nodes and every read needs 2 agreeing nodes (never a
  gateway; `allowSingleNodeRecoveryReads` is for a private dev ledger only).
  A read the nodes cannot agree on throws a retryable NODE_UNREACHABLE,
  never "no recovery". The emailed-code recovery (`submitRecoveryCodes`,
  `resendRecoveryCode`, `RecoveryGuardian`) is gone.
- **Tenants:** `leaveTenant` (needs `tenantsContract`).
- **Wallets:** `listWallets`, `getWallet`, `createWallet`, `getWalletL1Balances`.
- **Wallet check:** `checkWallet` reads a TRON address's recent history from
  TronGrid on this host (the scanner's signed proxy when TronGrid
  rate-limits), pays with a Varnir.Plans credit hold signed by this
  identity's own key and returns the report with its Safety Score (an
  internal indicator, not a regulated risk rating or financial advice).
  `quoteWalletCheck`, `listWalletChecks`, `getWalletCheck`,
  `shareWalletCheck`, `revokeWalletCheckShare`. Needs `plansContract` and
  `plansConfig`.
- **Tokens:** `listTokens`, `getToken`.
- **Exchange:** `getOrderBook`, `createOrder`, `postOrder`, `fillOrder`,
  `matchOrders`, `cancelOrder`, `pruneOrder`, `buildSwap`, `signSwap`,
  `submitSwap`, `marketOrder`, and orders that need a second key:
  `placeOrder`, `proposeOrder`, `getOrderProposal`,
  `listPendingOrderApprovals`, `approveOrder`, `voidOrderProposal`,
  `releaseOrderHold`.
- **Commerce:** `createInvoice`, `cancelInvoice` and `payInvoice` (invoices on
  the ledger, see below), `registerInvoice`, `createScannerInvoice` (the scanner-only
  call, for a network with no invoices contract), `listInvoices`,
  `getInvoice`, `getWebhookSettings`, `setWebhookUrl`, `deleteWebhookUrl`, and
  `verifyWebhookSignature` / `verifyWebhookRequest` for the receiver.
  `useApiKey` signs these with a separate scoped key, `useOwnKey` switches
  back.
- **Helpers:** `signMessage` / `verifyMessage` (Varnir signed messages,
  EIP-191 style), `findLookalike` (address poisoning), `payoutStatus`,
  `parsePlanLimit`, `advancedOfferedOn`, `marketsAccessMessage`,
  `membershipMasterOf`, `orderNeedsApproval`.
  `createScannerInvoice(newWallets: NewInvoiceWallets(chains: ['sep', 'niles']), ...)`
  gives a scanner-only invoice brand-new wallets of its own (returned on
  `CreatedInvoice.wallets`), so a payment can only match that invoice. A
  `native` invoice takes one chain.

### Invoices on the ledger

`createInvoice` makes the invoice on the ledger (`Varnir.Invoices`), signed
with your own owner key and sent to the nodes by the SDK. The scanner holds no
key and creates nothing: it keeps a display copy (name, description,
reference, webhook URL), sends webhooks and serves the pay page. The ledger
holds only the wallet, `network`, `token`, `amount` and the expiry, and the
ledger alone decides which payment pays it. It needs
`VarnirClientOptions.invoicesContract` (testnet:
`6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e`),
`ledgerNodes` (the ledger reads) and `apiBaseUrl` (the display copy).
With no invoices contract configured, `createInvoice` throws
`VALIDATION` naming `invoicesContract` and `createScannerInvoice`.

```dart
final invoice = await client.createInvoice(
  chain: 'niles',
  name: 'Order 1042',
  amount: '25', // a human decimal, scaled at the token's decimals
  currency: 'USDT', // 'native', a token address, or its symbol
  reference: 'order-1042',
  callbackUrl: 'https://shop.example/hook',
);
print(invoice.url); // the pay page
print('${invoice.address} ${invoice.amount}'); // where, and what the payer pays
```

A token may be named by its symbol or its contract address. On a Tron network the address may also be in Tron's base58 form (`T...`): it is decoded (base58check, version byte `0x41`) to the hex form the token registry uses, and a bad checksum is refused. On any other chain a `T...` address is refused with `VALIDATION` before anything is signed.

- **One wallet, reused.** An invoice is paid to one wallet in one asset. The
  SDK reuses a wallet you already own on `chain` (the first that is usable
  and not full), so one address carries invoice after invoice. It claims a
  wallet only when you have none or all are full; `newWallet: true` always
  claims a fresh address (counts towards your plan's wallet allowance).
  `walletId` names a wallet yourself. A registry token with no `decimals` is
  refused (an amount cannot be scaled safely).
- **Same amount twice.** The ledger refuses a second open invoice for the
  same amount and asset on a wallet. By default the SDK declines it (never
  adjusted) and throws a `VarnirError` whose `nextFreeAmount` is the free one.
  That number is computed by the SDK from an agreed read of the wallet, never
  taken from a node's refusal text, and an adjustment more than 50 units above
  the asked amount is not followed. `onAmountTaken: AmountTakenMode.nextFree`
  opts in to using that amount: it sets `invoice.amountAdjusted`, and **the
  payer must pay `invoice.amount`**, which differs from what you asked.
  Amounts are strings of smallest units, up to 30 digits, handled as `BigInt`.
- **Agreed reads.** The pay-to address, the owner and the network of a
  wallet, and the next free amount, come from the wallet's ledger state read
  with `nodeReadQuorum` nodes agreeing, never from the gateway's wallet
  listing or a node's refusal text. That is only as strong as the quorum: the
  default is 1 (one node), but that default applies only on the testnet. The
  invoice reads use `nodeReadQuorum` as set when `invoicesContract` is the
  testnet's id, or with `allowSingleNodeInvoiceReads: true` (only for a
  private dev/test ledger); everywhere else they need at least 2 agreeing
  nodes whatever `nodeReadQuorum` says (and more if it says more). The token
  registry (the address and decimals signed into a token invoice) is read
  the same way, from the nodes, never from one gateway. Invoice reads never
  use `nodeReadGatewayFallback`. A registry that cannot be read is a
  retryable `NODE_UNREACHABLE` and nothing is signed. With fewer
  `ledgerNodes` than that, `createInvoice` and `cancelInvoice` throw `VALIDATION`. Host names are never used to guess a testnet.
  A wallet whose state cannot be read is not signed for, and never makes the
  SDK claim another (that is a retryable `NODE_UNREACHABLE`); right after a
  claim on a lagging node, retry with `walletId` (the error names it as
  `VarnirError.walletId`).
- **Expiry.** `expiresIn` (a `Duration`) or `expiresAt` (ms); at most 30 days
  on the ledger's clock, 30 days minus an hour by default. A wallet holds at
  most 20 open invoices by default.
- **Retrying after a lost reply.** `fixedExpireAt` (ms, a few minutes ahead,
  at most 30 minutes) is the retry token and it is the invoice's expiry
  (`expiresAt` is refused with it). Pass it from the start on any call that
  may need a retry, and make it **unique per logical request** (add random
  milliseconds; a bare timestamp is not enough). If a call fails with
  `NODE_UNREACHABLE` or `OUTCOME_UNKNOWN` the invoice may exist. If the
  call had no token and no node answered, it is `OUTCOME_UNKNOWN` too (not
  retryable: check `listInvoices` and the wallet's open invoices, do not
  retry blindly, and pass `fixedExpireAt` from the start if you may retry);
  the advice below applies to calls that passed a token. Call again
  with the same arguments and mode (the same `chain` or `walletId`;
  `newWallet` is refused with a token) and the same `fixedExpireAt`: the SDK
  scans all open entries of your candidate wallets for your own invoice with
  that expiry and returns it (registered again, last write wins) instead of
  creating another. A hit at an amount that cannot be this request's (lower,
  or any other in refuse mode) is another request that reused the token:
  `VALIDATION`. A different `walletId`, `expiresIn`, mode or amount is a new
  request. A call with a token never claims a wallet: with none usable it is
  `VALIDATION` ("claim one with `createWallet()` and pass `walletId`").
  **Transaction Exists** (not yet proven live): a retry the scan misses signs
  the identical create again, and the ledger refuses the same bytes as
  "Transaction Exists". The SDK then reads the invoice named by that entry's
  own umid (sha256 of `$tx` at network build 51103 or more, of the whole
  entry as this SDK sends it below that; both are tried): yours, on this
  wallet and open, is returned and registered; yours and paid, cancelled or
  expired is `ALREADY_SETTLED` with `VarnirError.invoiceId` (an identical rebuilt create never
  makes a second invoice (same token, wallet and amount; classical keys at any build, every key at Activeledger build 51103 or more); below 51103 with a post-quantum key, or when the retry picks another wallet or amount, a second invoice is possible: a new order needs a new `fixedExpireAt`); anything
  else is `OUTCOME_UNKNOWN`. Without a token a "Transaction Exists" is
  `OUTCOME_UNKNOWN`, never a plain refusal. **Known limit:** a node that timed out can still commit the first
  transaction until the token has passed. The fully safe recipe is to wait
  until `fixedExpireAt` has passed by 25 minutes (a node's contract run
  timeout plus 5 minutes, plus a minute for clock skew), then call with the
  same token, check `listInvoices`, and create again with a NEW token only
  if no invoice for that order exists. A token in the past runs the lookup
  only (nothing is signed) and returns the invoice found; a miss is
  `OUTCOME_UNKNOWN` naming the time to wait until, and only after that time
  `NOT_FOUND`, which means only that no OPEN invoice exists under the token:
  it may have been created and since paid, cancelled or expired, which the
  open-invoice index cannot show. `NOT_FOUND` is never "a new token is safe"
  by itself. Without a token there is no lookup, and a
  refusal that follows a node that timed out is `OUTCOME_UNKNOWN` (check
  `listInvoices` and the wallet).
- **Display copy.** If the scanner refuses it (a reference already in use)
  the invoice still exists and is payable: you get it back with
  `invoice.registered == false` and `invoice.registrationError`; fix it and
  call `registerInvoice(invoice.id, name: ..., reference: ...)`. Never create
  it again.
- **Cancel.** `cancelInvoice(id)` reads the invoice from the ledger and
  cancels it (`NOT_OWNER`, `ALREADY_SETTLED`, `NOT_FOUND` only for an absence
  the nodes agree on). The scanner follows from the ledger's event.
- **Pay from a balance** (not yet proven live; the ledger switch is off).
  `payInvoice(id)` pays an open invoice, hub or tenancy, from the identity's
  own balance (`payinvoice` on Varnir.CryptoTransfer, needs `transferContract`).
  It refuses before signing for `NOT_FOUND`, `ALREADY_SETTLED`, `VALIDATION`
  (own invoice, held) and `INSUFFICIENT_BALANCE`; a lost reply is
  `ALREADY_SETTLED` if the invoice reads paid by us, else `OUTCOME_UNKNOWN`.
  A tenancy invoice names the creator's shard (`NODE_UNREACHABLE`, retryable,
  when that shard cannot be worked out or the tenancy cannot price the payment
  now). A tenancy member always pays tagged: automatically for the invoice's
  own tenancy, otherwise `payInvoice(id, tenantId: ...)` (`VALIDATION` without
  it); a live-signing tenancy is `TENANT_NEEDS_GATEWAY`, and a payment that
  would need a co-signer's or the treasury's approval, or a policy key paying
  tagged, is `VALIDATION`. `asMember: PayInvoiceAsMember.refuse` is for a
  surface that cannot name a tenancy. The result adds `serviceFee`, `payerFee`
  and `shardIds`. `send` never routes to it.
- **Deposit minimum** (not yet proven live). An invoice is paid by one
  deposit of the exact amount, and a deposit below its asset's minimum is
  never registered, so an amount below it is `VALIDATION` before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first): "The minimum payment on Tron Nile is 0.1 TRX.
  Smaller deposits are not registered, so this invoice could never be paid.
  Nothing was signed." The table is the published default of
  `@varnir/network-codes` (`deposit-minimum.ts`): a native coin's testnet row
  on a network the registry marks `testnet` (0.1 TRX on Nile, 0.00001 ETH on
  Sepolia, ...), else about US$1 of it; one whole unit of USDT, TETHER, USDC
  or VUSDC (by symbol, any case, at the token's own decimals); any other
  token, Bitcoin and Solana are not gated. A gateway's own override is not
  visible to the SDK.
- **Member-signed tenancy invoices** (not yet proven live). A member of a
  tenancy that signs by membership and whose current invoice fee rule has
  `memberSigned: true` signs a tenancy invoice itself: the fee terms that
  apply now (`invoiceTermsFor`, clamped to Varnir's ceiling), its shard named
  as `$o.tenant`, `$r.tenant`, `$expire` within the hour (the token, else 3
  minutes), sent to the tenancy's entry node; `invoice.tenant` carries the
  tenancy, shard and fees. A wallet carrying its own tenancy's deposit fee
  may take it, another tenancy's may not. Without a token the tenancy is read
  before any wallet is claimed; with one, only after the retry scan missed
  (so a first call's invoice is found whatever the rule says now).
- **Errors.** A member of a tenancy that does not allow member-signed
  invoices (no `memberSigned`, or `live` signing) gets `VALIDATION`: every
  invoice is member-signed, there is no gateway path. A revoked membership is
  `TENANT_NOT_MEMBER` (there is no membership lease), a sub-tenancy
  `VALIDATION`, all before anything is signed. An error that follows signed
  creates the ledger refused says "Every create this call signed was
  refused, so nothing was committed." rather than "Nothing was signed.". Only the
  identity's own owner key (stake 100) may create or cancel an invoice: a
  scoped off-ledger key with `invoices:create` is refused (`NOT_OWNER`).

**Breaking:** what was `createInvoice(wallets: ..., newWallets: ...)` (a
scanner-only call) is now `createScannerInvoice`, with the same body. Code
that called `createInvoice(wallets: [...])` stops compiling, by design:
decide between the ledger invoice and the scanner-only one.

### Three things to get right

1. **A held transfer is not a sent one.** A treasury-gated transfer commits
   and returns a real umid, but moves no money until it is co-signed. Check
   `SendResult.held` before telling anyone the money went - and
   `SendResult.hold`: a first payment to a new recipient can be held for 24
   hours (`settled` is false for both).
2. **`OUTCOME_UNKNOWN` means it committed.** If the ledger accepted the
   transaction but the stream it created could not be read back, the error
   carries `committedUmid`. Do not resend; look the umid up.
3. **Only `NODE_UNREACHABLE` is blindly retryable.** A rejection with
   `afterTransportFailure` may have landed on an earlier node.

## Falcon-512

The upstream SDK signs ML-DSA-65 and secp256k1 in pure Dart. Falcon-512
needs the `activeledger_falcon` add-on, which loads liboqs (prebuilt for
Android, iOS, macOS, Linux and Windows):

```dart
import 'package:activeledger_falcon/activeledger_falcon.dart';

void main() {
  ActiveledgerFalcon.enable();
  // Falcon keys now work everywhere in this SDK.
}
```

Without it, a Falcon key is refused when the client is constructed (not at
the first signature), with a message that says what to add. That is also why
`generateKey()` defaults to **ml-dsa-65** here, where the TypeScript
reference defaults to Falcon-512: a default that needs a native library would
fail on a plain `dart run`.

## Differences from the TypeScript reference

- `generateKey()` defaults to ml-dsa-65 (see above).
- The client carries no per-network config: contract ids, `ledgerNodes`, the
  recovery, tenants and Plans ids are passed in, and a method whose id is
  missing refuses by name (VALIDATION; CHECK_NOT_ENABLED for a wallet check).
- `SendResult` says what happened in fields (`settled`, `held` for a co-sign
  hold, `proposalId`, `hold` for a new-recipient hold) rather than the
  reference's optional `proposal` object.
- `waitForTransfer(umid, hold: ...)` takes the hold as a named argument; the
  reference also takes `{umid, hold}`. Its timeout is a `TimeoutException`.
- A Dart client always holds its identity's key, so `useOwnKey` never
  refuses (the reference refuses on a client built from an API key only).
- A wallet check is cancelled with a `WalletCheckCancellation` (the
  reference takes an `AbortSignal`) and throws `WalletCheckCancelled`.
- Falcon-512 signing needs the `activeledger_falcon` add-on (above).

## Bitcoin addresses

Check a Bitcoin address before paying it. Networks are `btc`, `btc-testnet4` and `btc-regtest`; anything else, an address for the other network, a bad checksum or a witness version we do not pay is refused with `VALIDATION`. Bech32 comes back lower-case. Amounts need nothing new: Bitcoin is 8 decimal places, so `"0.0001"` is `"10000"` satoshis, and `send()` returns the ledger `umid` as on every chain (core contract section 5.1). `send()` itself refuses a destination that is not valid for the requested network (EVM with its EIP-55 checksum, Tron, Bitcoin) with `VALIDATION`, before the Varnir-known lookup and before anything is signed (section 5.2). The cases are generated from the TypeScript reference.

```dart
isValidBtcAddress('btc-testnet4', 'tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx'); // true
normaliseBtcAddress('btc-testnet4', 'TB1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KXPJZSX'); // lower-case
networkFamily('btc-testnet4'); // 'bitcoin', even while the network is disabled
```

## Build and test

```sh
dart pub get
dart analyze
dart test
```

The tests read the shared golden vectors, generated from the TypeScript
reference client, so this SDK is pinned to the same bytes, amounts and error
codes as every other Varnir SDK.

## Tenancy members: the shard and the optional fee cap

When this identity's own membership record names a tenancy that is live, not
stopped, signs in `membership` mode and still counts it a member (the ledger's
own rule), `transferOnLedger` and `send` name that tenancy's one valid shard for it, so the ledger
can take the tenancy's fee in the same transaction. Anyone else (no record, a
record without the tenancy id, a revoked membership, a stopped or `live`
tenancy) sends exactly as before. A tenancy you name yourself (`tenant: TenantRef(...)`) works
as before.

The fee cap `maxTenantFee` is **optional and highly recommended**: pass the fee you
showed the user, in the asset's smallest unit.

- No cap: the send processes, unless the fee is above 3% of the amount or the
  tenancy raised its fee a few minutes ago (then it is refused until a cap is
  signed).
- Fee at or below the cap: the send processes.
- Fee above the cap: the send fails. A cap below the fee the SDK quotes is
  refused before anything is signed.

While the ledger's tag-free fee switch is off, a send the SDK tagged on its own
that the ledger refuses only for that reason is sent once more untagged, as
before (never after a transport failure, when the first send may have
committed), and the client then sends untagged for a few minutes without
reading the tenancy (in memory only; a change in the membership record ends
it). A tenancy whose fee config the SDK cannot use is sent untagged too: the
ledger decides.

## Related docs

- [SDK core contract](https://docs.varnir.site/sdk/core-contract): the language-agnostic spec every port implements
- [Dart guide](https://docs.varnir.site/sdk/dart): the public guide for this SDK
- [SDK overview and backends](https://docs.varnir.site/sdk/backends)
- [`CHANGELOG.md`](CHANGELOG.md)

## Licence

Licensed under the MIT licence; see [`LICENSE`](LICENSE).

