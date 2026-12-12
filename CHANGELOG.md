# Changelog

## Unreleased

### Removed (breaking): a guardian's withdraw is no longer offered (2026-12-07)

`withdrawRecoveryApproval` and the `recoveryWithdrawInput` builder are removed from the public surface (port of the chain-client change). Varnir.Recovery keeps its
`withdraw` entry unchanged; the SDK just does not offer it. The owner's cancel stays the way to stop a recovery.

### Changed (breaking): invoice creation never sends a tenancy member to a gateway (2026-12-06)

Breaking for a caller that matched on the code: on invoice CREATION, `TENANT_NEEDS_GATEWAY` becomes `validation` (refused
before signing: a tenancy that does not allow member-signed invoices) or `contractRejected` (the ledger's own refusal). A ledger
refusal that only says the identity "belongs to a tenancy" (a hub create the ledger counts as a member's) is a generic
`contractRejected`: "The ledger counts this identity as a tenancy member, so it refused the invoice: try again."

Port of the chain-client change. Every invoice is created on the ledger and signed by the member alone; the tenancy
gateway's `/v1/prepare-invoice` and `/v1/submit-invoice` are gone, so no invoice error points at them any more.

- A member whose tenancy does not allow member-signed invoices (no `memberSigned`, `live` signing, or an older
  membership record that names no tenancy) is `validation` before anything is signed, not `TENANT_NEEDS_GATEWAY`: "this
  tenancy does not allow member-signed invoices".
- The ledger's own refusal of a member's create for that reason ("this tenancy approves each invoice" or "needs a live tenancy key's signature") is `contractRejected`, in the same words.
- `TENANT_NEEDS_GATEWAY` is unchanged for a `live` tenancy's transfers, withdrawals and invoice payments.

### Changed: social recovery with guardian identities (no back-compat)

Port of chain-client's guardian-key recovery (Varnir.Recovery, scheme `identity-v1`). Not proven live from this SDK.

- Removed: the emailed-code recovery: `submitRecoveryCodes`, `resendRecoveryCode`, `RecoveryGuardian`, `ownerEmail`
  and the gateway recovery reads. The contract no longer accepts them.
- Owner: `setupRecovery(guardians, threshold)`, `updateRecovery` (and its revert), `disableRecovery`, `cancelRecovery`.
  Guardian: `acknowledgeGuardian` (optionally pinned to the version shown), `approveRecovery`,
  `withdrawRecoveryApproval`. Payer: `getRecoveryBond`, `bondRecovery`, `releaseRecoveryBond`. New key:
  `startRecovery(options, target, payer, carryKeys)` (self-signed, returns the session client and the umid), then
  `finalizeRecovery` / `expireRecovery`. Reads: `getRecoveryConfig`, `getRecovery`, `recoveryIds`.
- Pure helpers: the `recovery*Input` builders, `recoveryTxBody`, `recoveryCarryKeysHash`, `effectiveRecoveryConfig`,
  `isRecoveryConfigured`, `acknowledgedGuardians`, `isRecoveryProtected`, `recoveryEpochOf`, `recoveryBondSplit`, the
  `recoveryRefusals` table and `recoveryRefusal`.
- Every write goes straight to `ledgerNodes` (VALIDATION when none are set); every read needs 2 agreeing nodes, never a
  gateway (`allowSingleNodeRecoveryReads` is for a private dev ledger). A read that fails or disagrees is a retryable
  NODE_UNREACHABLE, never "no recovery". Bond amount, guardian set, ids and payer != target are checked before signing.
- Pinned byte for byte, signatures included, by the new shared `recovery-guardian.json` (`copy-vectors.sh` copies it; `test/recovery_test.dart`).
  The emailed-code cases still recorded in `requests.json` / `results.json` are skipped by name.

## 0.10.0 - 2026-12-04

Version 0.10.0 in `pubspec.yaml` (and the node-read `User-Agent`, `varnir-sdk-dart/0.10.0`). A GitHub-only release: tag `sdk-dart-v0.10.0`; nothing is on pub.dev. It covers everything since 0.9.0. The tag-free tenancy fee switch (`tenantFeeFromIdentity`) is OFF on testnet on 2026-12-04, so the tag-free withdrawal (W2), the fee bounds that use it and M-B on invoice payments change what this SDK signs only once it is switched ON; with it OFF a member's payment ends as before (a self-added tag the ledger refuses as switched off is sent once more untagged; an M-B payment is refused before signing). None of it is proven live yet.

### Changed: member invoice payments from policy keys and over approval thresholds (M-B, 2026-12-04)

Port of the chain-client change. Not yet proven live; the tag-free switch is OFF on
testnet.

- `payInvoice`: a tenancy member's TAGGED payment from a key with a spending policy, or one that needs co-sign or
  treasury approval, is no longer refused before signing once tag-free tenancy fees are on (`readTagFreeFeesOn`, read
  fresh just before signing; any failure reads OFF). The ledger enforces the policy and raises the approval with the
  payer's tenancy fee in escrow (`proposal.tenantFee`). Switch OFF: refused exactly as before. An untagged payment of
  a tenancy invoice that needs approval is still refused. The owner key's direct payment never reads the switch.
- `payInvoiceApprovalProblem(..., tagFreeOn: false)`: new named parameter, as chain-client's `o.tagFreeOn`.
- New `VarnirClient.readTagFreeFeesOn({fresh})`, `readTagFreeFeesOnFromNodes` and `clearTagFreeSwitchCache`
  (`node_read.dart`), ported from chain-client `tag-free-switch.ts`: ON only when more than half of the distinct
  configured ledger nodes serve `<CryptoTransfer id>:data` with `tenantFeeFromIdentity.enabled` exactly `true`; cached
  2 minutes (a read no node answered, 30 s); never throws.
- `TransferProposal.tenantFee` (the escrowed fee as stored) and `TransferProposal.invoice` (`ProposalInvoice {id,
  wallet}`): what an invoice-payment proposal pays, as the ledger stored it.
- `confirmTransfer` confirms an invoice-payment proposal: it names `$o.to`, the escrow shard (`$o.tenant`),
  `$o.invoice`, `$o.wallet` and, for a tenancy invoice, the creator's shard (`$o.invoiceTenant`, from the agreed node
  read at the confirm). One that records no invoice or recipient is refused before signing (VALIDATION).
- `copy-vectors.sh` copies the new shared `pay-invoice-mb.json` (driven by `test/pay_invoice_mb_test.dart`);
  `pay-invoice-tenancy.json` is unchanged.

### Added: tag-free withdrawal (W2) and the tenancy fee quote (2026-12-03)

- An L1 withdrawal by a member of a tenancy (the same `identityTenancy` rule a ledger transfer tags by) names its shard
  unsigned in `$o.tenant` with the fee bound `$i.owner.tenant = {version[, parentVersion][, maxFee]}`: no `id`, no
  `$r.tenant`, `$r.parent` for a sub-tenancy (`buildMemberWithdrawal`, ported from chain-client
  `buildMemberWithdrawal`). It enters at the tenant family's node, the advisory balance check
  counts amount + fee, and `SendResult.tenant` reports the shard and quote. The same switch-off rules as a transfer:
  refused because tag-free fees are off, it is sent once more plain and remembered for 5 minutes (the memory applies
  with a cap too: the capped withdrawal names no id); a remembered plain withdrawal refused "name its shard" clears the
  memory and is rebuilt with the shard once, in the same call. A non-member sends the plain withdrawal as before.
- `send(maxTenantFee: ...)` now also caps an L1 withdrawal's tenancy `withdrawal` fee on every route that reaches L1
  (below the quote: VALIDATION, nothing signed).
- `quoteTenantFee(amountRaw: ...)` returns a `TenantFeeQuote` (`tenantId`, `shardId`, `transfer`, `withdrawal`) or
  null for a hub sender; reads only, signs nothing. New pure function `quoteMemberFee` and type `TenantFee`.
- A tenancy read failure names the operation (`... whether this withdrawal carries its tenancy fee is unknown ...`).
- `requests.json` and `results.json` (regenerated on the shared vectors): the four L1 withdrawal vectors
  (`send.toExternalAddress`, `send.settlementL1`, `send.toExternalAddress.ref`, `send.toExternalAddress.speed`) and
  the hold-off results case gain the own-stream read (`POST /a/stream`) before the order-book read.

### Added: tag-free tenancy fees, client side (2026-11-30)

- An on-ledger transfer with no named tenancy now reads this identity's own stream and, for a member of a live tenancy
  in `membership` signing (the ledger's `tenantOfIdentity` rule: `tm.m`, the hash, not revoked, not stopped, a sub's
  parent not stopped), names its one valid shard.
  Anyone else sends exactly as before. With the optional, highly recommended fee cap (`maxTenantFee`) the transfer is the
  tagged form with the cap as `maxFee` (and `$r.tenant` while the shard copies are not all current, M3); a cap below
  the quoted fee is refused before signing. With no cap it is the tag-free form (`{version[, parentVersion]}`, no id,
  no bound; the ledger refuses a fee above 3% of the amount). A self-added tag the ledger refuses only because tag-free fees are off
  (a shard named without an id, a co-sign raise, a spending-policy key, a shard out of credits) is sent once more
  untagged. New pure functions mirror the reference: `membershipTenancyId`, `identityTenancy`, `isSwitchOffTagRefusal`, `proposalEscrowShard`, `feeBoundShape`.
- R2: confirming a co-sign proposal whose tenancy fee is held in escrow (`tenantFee.state` "held") names that shard as
  `$o.tenant`; the proposal carries it (`TransferProposal.tenantFeeShard`).
- Vectors: `tenant-tag.json` gains `identityTenancy` (28), `switchOffRefusals` (8), `escrowShards` (7) and
  `feeShapes` (13).
- Review follow-ups: a switch-off refusal that arrives after a transport failure is never retried untagged (the first
  send may have committed); after a switch-off retry the client sends untagged for 5 minutes without reading the
  tenancy (in memory, per client, never persisted; a change in the membership record ends it; an untagged send under that memory refused "name its shard", the switch now on, clears it and is sent once more, tagged, in the same call, and when that fresh read finds no usable tenancy the refusal is thrown with no second send, in every port alike; a send with a fee cap skips the memory, since the capped form names the tenancy id and the ledger accepts it with the switch off); a tenancy whose fee
  config the builder cannot use is sent untagged (the ledger decides) instead of blocking the send. `requests.json` and
  `results.json` are regenerated with the own-stream node read (`POST /a/stream`), which every harness now answers.

### Changed: no membership lease (2026-11-30)

- A tenancy membership has no lease any more (testnet contracts 1.0.168). The client no longer reads `tm.expires`: a member is judged on the record's hash and the
  tenancy's `revokedBefore` only, for a tagged transfer, a member-signed invoice, and paying an invoice as a member.
  A record past `expires` is still a member (it used to be refused with `TENANT_MEMBERSHIP_EXPIRED` or paid untagged).
  `TENANT_MEMBERSHIP_EXPIRED` is kept but no longer raised. The shared `tenant-tag.json` and
  `pay-invoice-tenancy.json` vectors gained the lease-less cases. The client assumes the lease-less ledger contracts that testnet runs.

### Added: `payInvoice` pays tenancy invoices and tenancy members (stage B; not yet proven live)

- `payInvoice(invoiceId, {tenantId, asMember})` pays a tenancy invoice (naming the creator's shard as `$o.invoiceTenant`, worked out as the contract proves it) and pays as a tenancy member (decisions 2026-11-29): a member always pays tagged, automatically for the invoice's own tenancy, otherwise with `tenantId` (`VALIDATION` without it). Refused before anything is signed: a live-signing tenancy (`TENANT_NEEDS_GATEWAY`), a suspended tenancy (`CONTRACT_REJECTED`), a payment that would need a co-signer's or the treasury's approval or a policy key paying tagged (`VALIDATION`), and a tenancy that cannot price the payment now or a creator shard that cannot be worked out (`NODE_UNREACHABLE`, retryable). A revoked or lapsed membership pays untagged. `asMember: PayInvoiceAsMember.refuse` is for a surface that cannot name a tenancy. `InvoicePayment` adds `serviceFee`, `payerFee` and `shardIds`. A tenancy member paying a HUB invoice is now refused unless it names its tenancy (it used to be signed untagged).
- New pure helpers `memberPayInvoiceTx`, `invoiceTenancyOf`, `invoiceCreatorShard`, `invoiceUnpriceable`, `payInvoicePayerTenancy`, `payInvoiceMemberHereProblem`, `payInvoiceApprovalProblem`, `invoiceServiceFee`; `invoicePayTx` takes `invoiceTenant`, `payInvoiceDocProblem` takes `tenancy: true` (without it a tenancy invoice is still refused), `payInvoiceFundsProblem` takes `payerFee`. Pinned by the shared `pay-invoice-tenancy.json` vectors (5 builds, 9 docChecks, 4 funds, 18 payerTenancy, 4 memberHere, 18 approvals, 8 creatorShard, 12 unpriceable; copied in by `copy-vectors.sh`); the hub vectors `pay-invoice.json` (3 builds, 41 checks) still pass. Ported from `@varnir/chain-client` (). Not yet proven live.

### Added: `payInvoice(invoiceId)` (not yet proven live)

- Pays an open hub ledger invoice from the identity's balance: one `payinvoice` transaction on `Varnir.CryptoTransfer`, no L1 transfer. Reads the invoice, the merchant wallet and the payer's balance from agreed ledger nodes and refuses before signing (`NOT_FOUND`, `ALREADY_SETTLED`, `VALIDATION` for an own, held or tenancy invoice, `INSUFFICIENT_BALANCE`); a lost reply re-reads the invoice (`ALREADY_SETTLED` if paid by this identity, else `OUTCOME_UNKNOWN`). The result carries a new-recipient `hold` or a co-sign `proposalId`. New pure helpers `invoicePayTx`, `payInvoiceDocProblem`, `payInvoiceFundsProblem`, pinned by the shared `pay-invoice.json` vectors (3 builds, 41 checks; copied in by `copy-vectors.sh`). The ledger switch `payInvoice.enabled` is off, so the ledger refuses it today. `send()` is unchanged and never routes here. Ported from `@varnir/chain-client`.

### Changed: open-invoice helpers keep a reserved entry

- `openInvoicesOf` / `nextFreeInvoiceAmount` keep a wallet index entry that carries `reserved` (a held `payinvoice` payment) past its expiry, and an entry without a string `invoiceId` is not taken, as `Varnir.Invoices` `openIndexOf` and `@varnir/chain-client` do. A listed entry names its hold. Five new shared `nextFree` vectors pin the rule.

### Changed: the cancel of a held invoice payment names its wallet

- `cancelHeldTransfer` names the invoice's wallet as `$o.wallet` when the hold is a held ledger payment of an invoice (`Varnir.CryptoTransfer` `payinvoice`: the hold stream's `invoice.wallet`), which the contract requires so the invoice's reservation is cleared; any other hold's cancel is unchanged. New helper `heldInvoiceWallet`. Ported from `@varnir/chain-client`. Speed-up of such a hold is refused (next entry). Paying an invoice from a balance is not live (contract switch off). Not yet proven live.
- `speedUpTransfer` of a held ledger payment of an invoice (`Varnir.CryptoTransfer` `payinvoice`: the hold stream records `invoice`) is refused with `VALIDATION` before anything is signed or any code attempt is spent: its release needs the invoice's streams (`$o.wallet`, `$o.invoice`, and `$o.invoiceTenant` for a tenancy invoice), which this call does not name. Wait for the hold to end, or cancel it with `cancelHeldTransfer`. Any other hold's speed-up is unchanged. Not yet proven live.

### Added: ledger-invoice follow-ups (not yet proven live)

- **Transaction Exists on a create**. A clean "Transaction Exists" (or one after a transport failure, once the fresh lookup missed) is never `CONTRACT_REJECTED`: with `fixedExpireAt` the SDK reads the invoice its entry's umids name (`entryUmidCandidates`: sha256 of `$tx`, and of the whole entry as this SDK sends it, `$sigs` first); ours and open is returned and registered, ours and paid / cancelled / expired is `ALREADY_SETTLED` with the new `VarnirError.invoiceId`, anything else `OUTCOME_UNKNOWN`. Without the token: `OUTCOME_UNKNOWN`. A retry after the first invoice was paid no longer "makes a new one": an identical rebuilt create is refused by the ledger (same token, wallet and amount; classical keys at any build, every key at Activeledger build 51103 or more); below 51103 with a post-quantum key, or when the retry picks another wallet or amount, a second invoice is possible. Not yet proven live.
- **Member-signed tenancy invoices.** A member of a tenancy that allows them (`invoiceFee.memberSigned: true`, membership signing) signs a tenancy invoice itself: `invoiceTermsFor` (new, pinned by the shared vectors), `invoiceCreateTx(tenant: ...)` with `$o.tenant`, `owner.tenant`, then `$r.tenant`; `$expire` within the hour; sent to the tenancy's entry node; `CreatedInvoice.tenant` (new `InvoiceTenant`). Any other member: `TENANT_NEEDS_GATEWAY` before signing (also for the ledger's "this tenancy approves each invoice"); revoked / lapsing membership `TENANT_NOT_MEMBER` / `TENANT_MEMBERSHIP_EXPIRED`. A wallet with its own tenancy's deposit fee rule may take the invoice. Not yet proven live.
- **Deposit minimum on create.** `ledgerInvoiceMinimumProblem` and the default tables (`nativeDepositMinimums`, `testnetNativeDepositMinimums`, `depositMinimumStablecoins`, from `@varnir/network-codes`): an amount below its asset's deposit minimum is `VALIDATION` before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first). Not yet proven live.
- **Wording.** An error after signed, refused creates (no usable wallet, an unreadable wallet, a claimed wallet not yet visible, a next amount too long) says "Every create this call signed was refused, so nothing was committed." instead of "Nothing was signed.".
- Shared vectors `invoices-followups.json` (entry umids, invoice terms, tenancy creates, deposit minimums) copied in by `copy-vectors.sh`, with an exact-count guard.

### Changed (breaking): invoices are created on the ledger

- `createInvoice` now builds, signs and sends a `Varnir.Invoices` `create` locally (own owner key, the client's own signing helper, like `send`), then registers the display copy with the scanner (`POST /api/invoices` with `ledgerInvoiceId`). Its parameters are now `name`, `amount`, `chain`, `walletId`, `currency`, `newWallet`, `keyMethod`, `expiresAt`, `expiresIn`, `onAmountTaken`, `description`, `reference`, `callbackUrl`, `fixedExpireAt`; the `wallets` and `newWallets` parameters are gone (compile error, by design). It reuses a wallet the account already owns, declines an amount already open on the wallet and names the next free one (`VarnirError.nextFreeAmount`; `onAmountTaken: AmountTakenMode.nextFree` opts in to using it, with `amountAdjusted`), and returns the invoice with `address`, `chain`, `token`, `amount`, `rawAmount`, `walletId`, `expiresAt`, `umid` and `registered` / `registrationError` on `CreatedInvoice`. A tenancy member gets `TENANT_NEEDS_GATEWAY` (see the follow-ups above for member-signed invoices). It needs the new `VarnirClientOptions.invoicesContract` (testnet `6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e`; a network without one: `VALIDATION`) and `ledgerNodes`. Retry safety: `fixedExpireAt` is the retry token and the expiry, all open entries of every candidate wallet are scanned, a call with a token never claims a wallet, `OUTCOME_UNKNOWN` after a transport failure, a token in the past is lookup only.
- New: `cancelInvoice(id)`, `registerInvoice(id, name: ...)`, and the pure helpers `invoiceIdOf`, `invoiceIndexKey`, `invoiceToken`, `openInvoicesOf`, `nextFreeInvoiceAmount`, `parseInvoiceAmountTaken`, `invoiceCreateTx`, `invoiceCancelTx`, pinned by the shared `invoices.json` vectors (copied in by `copy-vectors.sh`; the signed bytes equal the vectors' `json`). Amounts are strings handled as `BigInt` (2^128 is in the vectors).
- The old scanner-only call is `createScannerInvoice` (same body and request vector as before: `wallets` / `newWallets`), explicit, for a network with no invoices contract. There is no silent fallback.
- `VarnirError` gained `nextFreeAmount` (set only where the SDK computed it from an agreed read, never parsed from node or scanner text) and `walletId` (the wallet a failed `createInvoice` claimed). `VarnirToken` gained `decimalsKnown`: a registry token with no `decimals` is refused for invoices.
- The invoice reads (wallet, invoice streams, next free amount, retry lookups) never use the gateway fallback, and require at least 2 agreeing nodes unless `invoicesContract` is the testnet's id or the new `VarnirClientOptions.allowSingleNodeInvoiceReads` is set (an explicit signal, never a host-name guess); with fewer `ledgerNodes` than that the calls throw `VALIDATION`. A wallet this call has just claimed is re-read with backoff (0.25, 0.5, 1, 2, 4 s) until the ledger shows it as the identity's.
- The token registry behind a token invoice (address and decimals) is read through the same agreed node read, never from one gateway: unreadable is a retryable `NODE_UNREACHABLE` with nothing signed; a disabled token, decimals outside 0 to 36 and an ambiguous symbol are refused. With no token and every node failing, `createInvoice` throws `OUTCOME_UNKNOWN` (not retryable: check `listInvoices`), not `NODE_UNREACHABLE`. The lookup-only miss after the 25 min + 60 s window (`NOT_FOUND`) no longer says "a new token is safe": the open-invoice index cannot show an invoice since paid, cancelled or expired, so it says no OPEN invoice exists and to check `listInvoices` first. A past `fixedExpireAt` with a short `expiresIn` runs the lookup-only path instead of `VALIDATION`.

### Added: the tenant deposit fee

- `quoteDepositFee`, `depositFeeCharged` and `parseDepositFeeRule` (lib/src/tenant_tag.dart): the tenant deposit fee on one credited amount (max(floor(amount x bps / 10000), min), plus the activation on a wallet's first credited deposit, never more than half the amount), what the ledger charges (the lower of the wallet's `depositFeeRule` snapshot and the tenant's current rule clamped to Varnir's ceiling; the snapshot only on a wallet of the rule's tenant, the activation derived from the wallet: its snapshot row has one and `depositFeeActivated` is unset; a hex token looked up in lower case; a malformed row is no row), and reading the snapshot off a wallet's state. Pinned by the shared `deposit-fee.json` vectors.

### Added: payout status "Awaiting refund" (2026-11-23)

- `payoutStatus(..., refundAt:)`: a payout the network refused at the gas estimate reads "Awaiting refund" (`awaitingRefundLabel`) until its refund time, then "Failed — refunded" with the same reason; one that went through after all reads "Confirmed". Shared `core.json` vectors.

### Changed: the bundled network registry (2026-11-18)

- the embedded registry (`lib/src/networks_json.dart`) is regenerated from `@varnir/network-codes`. Ethereum Sepolia: `https://0xrpc.io/sep` (it stopped at the 2026-11-18 fork) is dropped from both lists; `publicRpcUrls` is now publicnode, nodies, `https://ethereum-sepolia-rpc.blockreq.com` (added), and `scanner.rpcUrls` is publicnode, `https://ethereum-sepolia-rpc.blockreq.com` (added), `https://11155111.rpc.thirdweb.com` (added). Arbitrum Sepolia and Polygon Amoy gain a third, last `scanner.rpcUrls` entry: `https://421614.rpc.thirdweb.com` and `https://80002.rpc.thirdweb.com`.

### Removed (breaking)

- Removed: `consolidate()` (the gateway route was removed; consolidation runs inside the gateway)

### Changed (breaking)

- `submitRecoveryCodes`, `finalizeRecovery` and `expireRecovery` throw a `VarnirError` `NOT_FOUND` for a missing recovery record, where they threw a `StateError`. A caller catching `StateError` for this must catch `VarnirError` instead.

### Fixed

- The client's memory of held transfers no longer grows without bound in a long-running process, as in the reference. `waitForTransfer` drops an entry when it sees the hold released, and `speedUpTransfer` (on release) and `cancelHeldTransfer` drop the one they act on; entries older than a hold lasts (24 h) are evicted on the next insert; at most 1,000 are kept, oldest first. Forgetting a hold is a direct lookup, not a scan. A hold that `waitForTransfer` sees cancelled elsewhere is still remembered (until it ages out), so a repeat `waitForTransfer` still rejects at once. No public API change.
- `submitRecoveryCodes`, `finalizeRecovery` and `expireRecovery` no longer read an unreadable recovery record as a missing one. A read that failed is `NODE_UNREACHABLE`, retryable, with the read error as `cause`. Nothing is signed or sent in either case. `getRecovery` itself is unchanged: it still answers `null` for any failure. Pinned by nine new `results.json` cases.
- A recovery record whose `target` is an empty string is no record, as the reference now reads it: `getRecovery` answers `null` and the session methods throw `NOT_FOUND`, rather than signing `$o.target.$stream: ""`. Pinned by two new `results.json` cases.

## 0.9.0 - 2026-11-12

### SDK parity wave 1

#### Changed (breaking)

- `getBalances()` returns the derived per-token list (`List<VarnirBalance>`:
  `chain`, `token`, `symbol`, `raw`, `amount`, `decimals`, `reserved`,
  `available`, `reservedKnown`, `held`) instead of the identity stream. Use
  `getIdentityStream()` for the stream itself.
- The order book is read from `GET /book/orders` first, falling back to
  `/orders` when that answer is not a list. This changes `getOrderBook`,
  `marketOrder`, and the advisory reserved guard behind `send`,
  `transferOnLedger`, `createOrder`, `buildSwap` and `proposeOrder`. The
  guard no longer counts an order already approved into a hold.
- `SendResult.settled` is false, with `SendResult.hold` set, for a payment
  the new-recipient protection holds.
- `postOrder` reads each gateway's answer: a plan cap is `PLAN_LIMIT` (with
  `VarnirError.planLimit`), the approval gate is `TREASURY_GATED` (a plan
  refusal wins over an approval refusal). It now posts to every gateway at
  once. When no gateway accepts, it is `NODE_UNREACHABLE` only if every
  gateway failed to answer or answered a non-2xx status; if any gateway
  refused the order, it is a classified rejection (previously always
  `NODE_UNREACHABLE`).
- The new ledger writes (holds, order proposals, recovery, the wallet-check
  hold) throw a `StateError` when the ledger commits but returns no
  transaction id (`leaveTenant`: `OUTCOME_UNKNOWN`), as the reference does.
- Own-key lookups (approval checks, the owner-key gate, `addKey`'s expiry
  check) compare keys with the new `samePublicKey`: hex ignores case and
  `0x`, a post-quantum base64 key never has its case folded.

#### Added

- Order proposals: `placeOrder`, `proposeOrder`, `getOrderProposal`,
  `listPendingOrderApprovals`, `approveOrder`, `voidOrderProposal`,
  `releaseOrderHold`, and the pure `orderNeedsApproval`, `heldByPartition`,
  `orderProposalFromDoc`.
- New-recipient withdrawal holds: `getTransferHold`, `speedUpTransfer`,
  `cancelHeldTransfer`, `getWithdrawalHoldSetting`, `setWithdrawalHold`,
  `learnKnownAddresses`, `SendResult.hold`, and `waitForTransfer` (which
  refuses a held payment with `WITHDRAWAL_HELD` and remembers the holds this
  client's own sends reported). The parsers and key helpers
  (`parseTransferHold`, `holdFromResponses`, `readWithdrawalHoldSetting`,
  `withdrawalHoldKey`, `ledgerHoldKey`, `holdKeyNetwork`,
  `normaliseHoldCode`, `isPlausibleHoldCode`, `holdKindOfDoc`, the `hold*`
  constants). `VarnirError.holdId`.
- Wallet check: `checkWallet` (TronGrid read with the signed proxy fallback,
  Deep re-quote, Varnir.Plans hold, `POST /api/check`), `quoteWalletCheck`,
  `listWalletChecks`, `getWalletCheck`, `shareWalletCheck`,
  `revokeWalletCheckShare`, the typed `WalletCheckError` family and the new
  codes `CHECK_NOT_ENABLED`, `INSUFFICIENT_CREDITS`, `QUOTE_EXPIRED`,
  `HOLD_REJECTED`, `PRICE_TOO_HIGH`, `UPLOAD_REJECTED`, `RATE_LIMITED`,
  `CHARGE_PENDING`, `CHECK_UNAVAILABLE`. New options `plansContract` and
  `plansConfig`. Cancel with a `WalletCheckCancellation`.
- Social recovery, all twelve methods: `setupRecovery`, `updateRecovery`,
  `disableRecovery`, `cancelRecovery`, `getRecoveryConfig`,
  `VarnirClient.recoveryIds`, `VarnirClient.startRecovery`,
  `submitRecoveryCodes`, `resendRecoveryCode`, `finalizeRecovery`,
  `expireRecovery`, `getRecovery`. New option `recoveryContract`.
- `leaveTenant`, with the new option `tenantsContract`.
- `addKey` takes `role` (`offledger`, `proposer`, `verifier`, `dual`,
  `readonly`), `scopes`, `policy` (`SpendPolicy`, `AssetRule`),
  `approvalThreshold` / `approvalThresholdPerAsset` and `expire`.
- `useApiKey` / `useOwnKey`.
- `watchPendingApprovals`.
- Pure helpers: `signMessage` / `verifyMessage` (the Varnir Signed Message
  prefix), `findLookalike`, `payoutStatus`, `parsePlanLimit` /
  `planLimitMessage`, `advancedOfferedOn`, `marketsAccessMessage`,
  `membershipMasterOf`.
- Tests: every method `requests.json` records is now driven
  (`unportedMethods` is empty), the new `results.json` is read
  (`test/results_test.dart`), and the new `core.json` sections are checked.

### Added

- Tenant-tagged transfers: `transferOnLedger(tenant: TenantRef(id: ...))`
  builds the membership-mode tagged transfer itself (the tenant gateway's
  `/v1/prepare` shape, key order and all), signs it with the sender's key only,
  and sends it to the ledger node the tenant id hashes to (rendezvous over node
  positions, a lock refusal retried at the same node). The result's `tenant`
  carries the shard and the signed quote. Mirrors the TypeScript SDK.
- Tenant state is read straight from the public ledger nodes with
  `POST /a/stream`. `nodeReadQuorum` defaults to 1: the nodes are tried one at
  a time in the configured order and the first usable answer is believed (an
  absent stream counts as an answer); a node that fails, times out, is over the
  size caps or sends an unusable reply falls through to the next. With
  `nodeReadQuorum` 2 or more (any whole number at least 1) that many nodes must
  return the same `_rev`, `umid` and document (strict, all asked at once). A
  failed read is
  `TENANT_READ_FAILED`, never "not a member". `nodeReadGatewayFallback` (default
  `false`) reads a failed id through the gateways instead; with it off no
  gateway is contacted on this path. A normal `User-Agent` is sent, since the
  testnet nodes sit behind Cloudflare (error 1010 on library defaults).
- New error codes `TENANT_NOT_MEMBER`, `TENANT_MEMBERSHIP_EXPIRED`,
  `TENANT_NEEDS_GATEWAY` and `TENANT_READ_FAILED`.
- New client options `ledgerNodes` (no default; node1..node4 in order),
  `nodeReadQuorum`, `nodeReadGatewayFallback` and `nodeReadTimeout`.
- Exported pieces: `buildMembershipTransfer`, `readStreamsFromNodes`,
  `entryNodeOrder`, `sendToStreamNode`, and the shard and fee functions.
- `leaveTenant` was not ported in this change; it is now (see SDK parity wave 1 above).

- Bitcoin Signet (`btc-signet`), beside `btc-testnet4`: the Bitcoin address
  table knows it (the same format as testnet4: `tb1...`, P2PKH 0x6f, P2SH
  0xc4; mainnet and regtest addresses are refused on it), and it is on the
  testnet chain list, from the regenerated `networks.json` and vectors.
- A new wallet for each invoice: `createInvoice(newWallets:
  NewInvoiceWallets(chains: [...], keyMethod: 'standard'), ...)` claims one
  wallet per distinct chain and assigns them all in ONE AssignOwner
  transaction (`$o` is `wallet`, `wallet2`, ... in chain order), then
  raises the invoice on exactly those wallets and returns them on
  `CreatedInvoice.wallets`. The request body gains `"newWallets": true` as its
  last key; without `newWallets` it is byte-for-byte unchanged. Giving both
  `wallets` and `newWallets` is refused, and so is a `native` invoice with
  more than one chain - before any wallet is created. Mirrors the TypeScript
  SDK's `createInvoice({newWallets})`. `wallets` is now optional. While the
  API's wallet index catches up with the new wallets, a refusal matching
  "every wallet must belong to this identity" is retried (re-signed) every 1.5
  s, up to 10 times; invoices on existing wallets are never retried.
- `createWallet` and `createInvoice(newWallets: ...)` retry an AssignOwner the
  ledger refuses with "Key already assigned" (a parallel caller took the
  claimed pool wallet first): every wallet is claimed afresh and the
  transaction re-sent, up to three attempts in all. Any other refusal, or the
  third, is thrown as before.

### Changed (scanner API, no SDK code change)

- `createInvoice` with a native coin (`currency: "native"`), or a token that
  is not a USD stablecoin, now needs every wallet on ONE network: wallets on
  more than one network are refused with HTTP 400 ("An invoice in a native coin
  or a non-stablecoin token accepts wallets on that coin's network only.").
  Stablecoin invoices may still span networks. The scanner also accepts a
  `currencies` list (several USD stablecoins, each payable as the full amount),
  which this SDK does not send yet.

### Changed

- `createWallet()` sends `?identity=` on the pool claim, so the gateway can
  refuse an account already over its plan's wallet allowance. That refusal
  (`code: plan_limit`) now throws `PLAN_LIMIT` with the gateway's message at
  the first gateway instead of trying the next one.
- `send()` now checks the destination for the requested network before the
  by-address lookup and before signing, and refuses with `VALIDATION` (nothing
  is looked up, signed or sent). Inputs now refused that were passed through
  before: a mixed-case EVM address with a bad EIP-55 checksum; an address with
  surrounding whitespace; an EVM address without `0x`; a Tron address in its
  42-hex `41...` form (only the `T...` base58check form is a destination);
  an upper-case 64-hex identity id (identity ids are lower-case); an identity
  id under `settlement` `l1` (it is a ledger target, not an L1 address); an
  address of the wrong family for the network (a Tron address on an EVM
  network, an EVM address on Tron or Bitcoin, a mainnet Bitcoin address on
  testnet4); and any network whose family has no destination rules (Solana
  today), which fails closed. A send with no destination is refused too where
  the type allows it. Core contract section 5.2.

### Changed

- Transactions are built, signed into and sent as upstream's
  `activeledger` `Transaction`, and ledger replies are read through its
  `LedgerResponse`, replacing this package's own envelope helpers and
  response parsing. `buildSwap`, `signSwap` and `submitSwap` now use
  `Transaction` (re-exported) in place of `SwapTx`.

## 0.1.0 - Unreleased

### Added

- First release: a port of `@varnir/chain-client` to Dart, built on
  `activeledger` 1.0.0 and checked against the shared golden vectors (core,
  requests, failover, read-back).
- Identity, keys and phrase recovery (ml-dsa-65 and secp256k1; Falcon-512 with
  the `activeledger_falcon` add-on), sending with settlement routing, the
  repeat-payment guard and payout speed, treasury approvals, ledger keys,
  wallets, tokens, the exchange, invoices and webhook settings.
- `verifyWebhookSignature` and `verifyWebhookRequest` for webhook receivers.
