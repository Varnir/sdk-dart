part of 'client.dart';

/// Where [VarnirClient.send] moves money.
enum Settlement {
  /// The default. Settles on the ledger (no L1 gas) when `to` is a Varnir
  /// identity, or an address of a Varnir wallet whose owner can still be
  /// credited; otherwise over L1. A lookup outage, or a wallet whose owner
  /// was recovered to a successor, also falls back to L1 - auto never blocks
  /// a payment on the ledger route being unavailable.
  auto,

  /// Always withdraws over the chain. The address lookup is never attempted.
  l1,

  /// Only ever settles on the ledger. Refuses (VALIDATION, nothing sent)
  /// rather than falling back to L1, including on a lookup failure.
  ledger,
}

/// How quickly an L1 withdrawal asks to go out.
///
/// Not built on the network yet: every withdrawal still goes out at once and
/// is charged at the Standard rate. The choice is recorded for when batching
/// ships. It is never signed into the transaction, so it never changes the
/// `$tx`, the umid or the repeat-payment fingerprint.
enum PayoutSpeed {
  /// Out within 24 hours. The default.
  economy,

  /// Out within an hour.
  standard,

  /// Out straight away, on its own.
  instant,
}

/// Six reads over about 7.75 seconds, between reads of a stream a
/// transaction just created. Mutable only so tests can shorten it; not
/// exported.
List<Duration> createdStreamRetryDelays = const [
  Duration(milliseconds: 250),
  Duration(milliseconds: 500),
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
];

/// How long a payout-speed record waits before its one retry. Mutable only
/// so tests can shorten it; not exported.
Duration withdrawalSpeedRetryDelay = const Duration(seconds: 2);

const Duration _withdrawalSpeedTimeout = Duration(seconds: 10);

final RegExp _identityIdPattern = RegExp(r'^[0-9a-f]{64}$');

/// Whether [value] is a Varnir identity id - exactly 64 lowercase hex
/// characters, no 0x - as opposed to an L1 address.
bool isIdentityId(String value) => _identityIdPattern.hasMatch(value);

/// What a transfer actually did.
///
/// A SEND CAN SUCCEED WITHOUT MOVING MONEY. Over the signing key's co-sign
/// threshold the ledger records a proposal instead of executing, and nothing
/// is thrown either way. Treating "no error" as "money moved" reports a
/// payment that has not happened - so this type makes the caller look.
class SendResult {
  const SendResult({
    this.umid,
    required this.settled,
    required this.held,
    this.proposalId,
    this.settledOn,
    this.speed,
    this.speedRecorded,
    this.tenant,
    this.hold,
  });

  /// The transaction's umid. Null only for a hold reported as a rejection.
  final String? umid;

  /// True only when the money actually moved. False for a co-sign hold
  /// ([held]) and for a new-recipient hold ([hold]).
  final bool settled;

  /// Set when the new-recipient protection holds this payment for 24 hours:
  /// it was debited, but nothing goes out (or is credited) until the hold
  /// ends, is sped up with the emailed code, or is cancelled. See
  /// [VarnirHolds.speedUpTransfer], [VarnirHolds.cancelHeldTransfer], and
  /// [VarnirHolds.waitForTransfer], which refuses it with WITHDRAWAL_HELD.
  final TransferHold? hold;

  /// True when the transfer waits for a co-signature. NO MONEY HAS MOVED,
  /// and none will until a different key confirms it.
  final bool held;

  /// The held proposal's stream id - what [VarnirClient.confirmTransfer]
  /// takes.
  final String? proposalId;

  /// "ledger" or "l1": the path [VarnirClient.send] took. Null from
  /// [VarnirClient.transferOnLedger] called directly.
  final String? settledOn;

  /// The payout speed an L1 withdrawal that went out asked for. Null on a
  /// ledger settlement and on a held result.
  final PayoutSpeed? speed;

  /// Set only when a speed was passed explicitly: whether Varnir's API
  /// stored it. false NEVER means the send failed - the money already moved.
  final bool? speedRecorded;

  /// Set when the send named this identity's tenancy shard: a tenant-tagged
  /// ledger transfer, or a member-paid L1 withdrawal (W2: the tenancy's
  /// `rates.withdrawal` fee goes to the shard). The shard and the fee quoted
  /// at build time. Null when it went untagged.
  final TenantTag? tenant;

  SendResult _with({
    String? settledOn,
    PayoutSpeed? speed,
    bool? speedRecorded,
  }) => SendResult(
    umid: umid,
    settled: settled,
    held: held,
    proposalId: proposalId,
    settledOn: settledOn ?? this.settledOn,
    speed: speed ?? this.speed,
    speedRecorded: speedRecorded ?? this.speedRecorded,
    tenant: tenant,
    hold: hold,
  );

  SendResult _withTenant(MembershipTransfer tagged) => SendResult(
    umid: umid,
    settled: settled,
    held: held,
    proposalId: proposalId,
    settledOn: settledOn,
    speed: speed,
    speedRecorded: speedRecorded,
    tenant: TenantTag(shardId: tagged.shardId, quote: tagged.quote),
    hold: hold,
  );
}

/// The tenant to tag a transfer for: the 64-character hex id of the tenant
/// (or sub-tenant) master this identity joined.
class TenantRef {
  const TenantRef({required this.id});
  final String id;
}

/// What a tenant-tagged transfer paid and where.
class TenantTag {
  const TenantTag({required this.shardId, required this.quote});

  /// The tenant shard stream the fee was credited to.
  final String shardId;

  /// The fee quoted at build time (on a transfer, signed as `maxFee`),
  /// amount + fee, and a sub-tenant's split.
  final TenantQuote quote;
}

/// The tenancy fee a member's send pays, per route, as
/// [VarnirTransfers.quoteTenantFee] returns it. Amounts are raw, in the
/// smallest unit of the asset sent.
class TenantFeeQuote {
  const TenantFeeQuote({
    required this.tenantId,
    required this.shardId,
    required this.transfer,
    required this.withdrawal,
  });

  /// The tenancy the sender's own membership record names (`tm.m`).
  final String tenantId;

  /// The sender's one valid shard of it.
  final String shardId;

  /// A send that settles on the ledger (and an invoice payment).
  final TenantFee transfer;

  /// An L1 withdrawal (W2).
  final TenantFee withdrawal;
}

/// A transfer the ledger HELD rather than executed, because it crossed the
/// signing key's co-sign threshold.
class TransferProposal {
  const TransferProposal({
    required this.id,
    this.umid,
    this.network,
    this.token,
    this.amount,
    this.to,
    this.entry,
    this.recipient,
    this.approvedBy,
    this.approvedAt,
    this.proposedBy,
    this.voidedBy,
    this.voidedAt,
    this.expiresAt,
    required this.isExpired,
    this.tenantFeeShard,
    this.tenantFee,
    this.invoice,
  });

  /// The shard a co-sign raise holds this proposal's tenancy fee for, in
  /// escrow (`tenantFee.state` "held"): [VarnirClient.confirmTransfer] names
  /// it as `$o.tenant`, as the ledger requires. Null when none is held.
  final String? tenantFeeShard;

  /// The tenancy fee this proposal holds in escrow, as the ledger stored it
  /// (`state`, `shard`, `tenantId`, `fee`, `asset`): for M-B, a member's
  /// tagged invoice payment raised for approval with tag-free fees on. Null
  /// when the proposal records none.
  final Map<String, dynamic>? tenantFee;

  /// The invoice an invoice-payment proposal (`entry` "payinvoice", raised by
  /// [VarnirLedgerInvoices.payInvoice]) pays, as the ledger stored it at the
  /// raise. [VarnirClient.confirmTransfer] names both again (`$o.invoice`,
  /// `$o.wallet`), as the ledger requires. Null on any other entry; an
  /// invoice-payment proposal without it cannot be confirmed (void it and pay
  /// again).
  final ProposalInvoice? invoice;

  /// The proposal's own stream id.
  final String id;

  /// The transaction that raised it.
  final String? umid;

  // The terms as stored. A confirmer executes exactly these.
  final String? network;
  final String? token;
  final String? amount;
  final String? to;

  /// "transfer" for an on-ledger transfer, "sign" for an L1 withdrawal,
  /// "payinvoice" for an invoice paid from the balance
  /// ([VarnirLedgerInvoices.payInvoice]; send never routes there).
  final String? entry;

  /// Who an on-ledger transfer credits, as stored at the raise. Null on a
  /// withdrawal, and on a transfer raised before recipients were stored.
  final ProposalRecipient? recipient;

  /// The confirming transaction's umid, once executed. Single-use.
  final String? approvedBy;
  final String? approvedAt;

  /// The hash of the key that raised it. That key may not also confirm it.
  final String? proposedBy;
  final String? voidedBy;
  final String? voidedAt;

  /// When this stops being confirmable.
  final String? expiresAt;

  /// FAILS CLOSED: no expiry at all reads as expired, the rule the contract
  /// enforces. The OPPOSITE of [LedgerKey.isExpired].
  final bool isExpired;
}

/// The stored recipient of a held on-ledger transfer.
class ProposalRecipient {
  const ProposalRecipient({required this.stream, this.wallet, this.toAddress});

  final String stream;
  final String? wallet;
  final String? toAddress;
}

/// The invoice a held invoice payment pays, as the ledger stored it at the
/// raise.
class ProposalInvoice {
  const ProposalInvoice({required this.id, required this.wallet});

  /// The invoice's stream id.
  final String id;

  /// The merchant wallet whose open-invoice index lists it.
  final String wallet;

  @override
  bool operator ==(Object other) =>
      other is ProposalInvoice && other.id == id && other.wallet == wallet;

  @override
  int get hashCode => Object.hash(id, wallet);
}

/// One proposal on this identity waiting for a treasury key.
class PendingApproval {
  const PendingApproval({
    required this.id,
    this.umid,
    this.network,
    this.token,
    this.amount,
    this.to,
    this.at,
    this.expiresAt,
    required this.isExpired,
  });

  final String id;
  final String? umid;
  final String? network;
  final String? token;
  final String? amount;
  final String? to;
  final String? at;
  final String? expiresAt;
  final bool isExpired;
}

/// FAILS CLOSED: absent or unreadable reads as expired.
bool _proposalExpired(String? expiresAt) {
  if (expiresAt == null || expiresAt.isEmpty) return true;
  final at = DateTime.tryParse(expiresAt);
  if (at == null) return true;
  return !DateTime.now().isBefore(at);
}

String? _string(Object? value) => value is String ? value : null;

/// An invoice-payment proposal's stored invoice as `{id, wallet}` (both
/// strings, other fields dropped), else null.
ProposalInvoice? _proposalInvoice(Object? raw) {
  if (raw is! Map) return null;
  final id = raw['id'];
  final wallet = raw['wallet'];
  if (id is! String || wallet is! String) return null;
  return ProposalInvoice(id: id, wallet: wallet);
}

extension VarnirTransfers on VarnirClient {
  /// Sends [amount] to [to], choosing where it settles by [settlement].
  ///
  /// - [to] is a Varnir identity ([isIdentityId]): always settles on the
  ///   ledger - no lookup, no L1 gas.
  /// - [to] is an L1 address: auto and ledger look it up first
  ///   (`GET /wallets/by-address/<ledgerCode>/<to>`). A Varnir wallet with a
  ///   live owner settles on the ledger, naming the wallet and the address
  ///   so the contract can check the owner still matches. A 404, or a
  ///   wallet with no owner, goes out over L1.
  /// - [Settlement.ledger] never falls back, and refuses (VALIDATION) when
  ///   there is no ledger route.
  ///
  /// [ref] distinguishes an otherwise identical payment for the
  /// repeat-payment guard (1-256 characters); [repeat] deliberately resends
  /// one made in the last 10 minutes, and only the owner key may set it.
  /// [speed] applies to an L1 withdrawal only - see [PayoutSpeed].
  ///
  /// Every result says in [SendResult.settledOn] which path was taken, and
  /// in [SendResult.held] whether money actually moved.
  ///
  /// [maxTenantFee] (smallest unit; optional, HIGHLY RECOMMENDED) is the most
  /// tenancy fee a member agreed to, signed as the fee bound. On the ledger
  /// route see [transferOnLedger]. An L1 withdrawal by a member names its
  /// shard too (W2, member-paid) and the cap bounds the tenancy's
  /// `withdrawal` fee, which differs from its `transfer` fee: quote both with
  /// [quoteTenantFee] and pass the one for the route the send takes (pin
  /// [settlement]), or the larger when the route is not known. A cap below
  /// the fee quoted at build time is refused before signing (VALIDATION) on
  /// either route; a non-member's cap is ignored on L1.
  Future<SendResult> send({
    required String chain,
    required String to,
    required String amount,
    String? token,
    Settlement settlement = Settlement.auto,
    String? ref,
    bool repeat = false,
    PayoutSpeed? speed,
    String? maxTenantFee,
  }) async {
    _validateRef(ref, 'send');
    // The destination must be a well-formed address for THIS network before
    // the by-address lookup, the ledger or a signature sees it (core contract
    // 5.2). An identity id is a ledger target, not an L1 address, unless the
    // caller pinned l1.
    if (settlement == Settlement.l1 || !isIdentityId(to)) {
      assertValidL1Address(chain, to);
    }
    if (settlement == Settlement.l1) {
      return _sendOnL1(
        chain,
        to,
        amount,
        token,
        ref,
        repeat,
        speed,
        maxTenantFee: maxTenantFee,
      );
    }
    final cfg = chainConfig(chain);
    if (cfg == null) throw validationError('Unknown chain "$chain"');

    if (isIdentityId(to)) {
      final moved = await transferOnLedger(
        chain: chain,
        to: to,
        amount: amount,
        token: token,
        ref: ref,
        repeat: repeat,
        maxTenantFee: maxTenantFee,
      );
      return moved._with(settledOn: 'ledger');
    }

    String? owner;
    String? walletId;
    try {
      final found = jsonDecode(
        await transport.getChecked(
          '/wallets/by-address/${encodePathSegment(cfg.ledgerCode)}/${encodePathSegment(to)}',
        ),
      );
      if (found is Map) {
        owner = _string(found['owner']);
        walletId = _string(found['id']);
      }
    } on FormatException catch (e) {
      if (settlement == Settlement.ledger) {
        throw validationError(
          'The wallet lookup returned unreadable JSON: ${e.message}',
        );
      }
    } catch (e) {
      // 404 = not a Varnir address. Any other failure: auto must not block a
      // payment on a lookup outage, but ledger must never fall back to L1.
      final notFound = e is GatewayHttpError && e.status == 404;
      if (settlement == Settlement.ledger && !notFound) rethrow;
    }

    if (owner != null &&
        owner.isNotEmpty &&
        walletId != null &&
        walletId.isNotEmpty) {
      try {
        final moved = await transferOnLedger(
          chain: chain,
          to: owner,
          amount: amount,
          token: token,
          wallet: walletId,
          toAddress: to,
          ref: ref,
          repeat: repeat,
          maxTenantFee: maxTenantFee,
        );
        return moved._with(settledOn: 'ledger');
      } catch (e) {
        // The wallet's owner was recovered to a new identity. On L1 the
        // deposit lands and is swept to the successor, so auto goes there.
        final recovered = e is VarnirError
            ? e.message.contains('Identity recovered')
            : '$e'.contains('Identity recovered');
        if (settlement == Settlement.ledger || !recovered) rethrow;
        return _sendOnL1(
          chain,
          to,
          amount,
          token,
          ref,
          repeat,
          speed,
          maxTenantFee: maxTenantFee,
        );
      }
    }

    if (settlement == Settlement.ledger) {
      throw validationError(
        "$to is not a Varnir identity or wallet on $chain, and settlement "
        "'ledger' does not allow L1",
      );
    }
    return _sendOnL1(
      chain,
      to,
      amount,
      token,
      ref,
      repeat,
      speed,
      maxTenantFee: maxTenantFee,
    );
  }

  /// The L1 withdrawal path.
  ///
  /// Submits ONE transaction and returns its umid. It does not wait for the
  /// money to move: what the ledger accepts is a presign request, and the
  /// gateway's presign queue finishes the broadcast.
  ///
  /// No `$r.wallet`: this client does not choose which wallet signs. The
  /// gateway is the last hop before signing and picks one that covers the
  /// send.
  ///
  /// A MEMBER of a tenancy ([identityTenancy], the rule [transferOnLedger]
  /// tags by) names its shard unsigned in `$o.tenant` with the fee bound
  /// `$i.owner.tenant = {version[, parentVersion][, maxFee]}`
  /// ([buildMemberWithdrawal], W2), entered at the tenant family's node; the
  /// tenancy's `withdrawal` fee goes to the shard and [maxTenantFee] bounds
  /// it. Refused only because tag-free fees are off, the plain withdrawal is
  /// sent once more and that is remembered for [tagFreeOffMemory] (with a
  /// cap too: the capped withdrawal names no id either). [retryOf] is set on
  /// the one rebuild that names the shard after a remembered switch-off went
  /// stale: the refusal that started it, thrown as is (no second send) when
  /// the fresh reads find no usable tenancy.
  Future<SendResult> _sendOnL1(
    String chain,
    String to,
    String amount,
    String? token,
    String? ref,
    bool repeat,
    PayoutSpeed? speed, {
    String? maxTenantFee,
    VarnirError? retryOf,
  }) async {
    final contract = _requireContract(
      'send',
      transferContract,
      'transferContract',
    );
    final asset = await _resolveAsset(chain, token, amount);
    Json plainTx() => sendTx(
      identity: identity,
      network: asset.network,
      token: asset.token,
      amount: asset.amount,
      to: to,
      ref: ref,
      repeat: repeat,
      contract: contract,
      namespace: namespace,
      expire: _expire(),
    );

    // A member names its shard (W2); everyone else sends the plain withdrawal.
    final own = await _buildOwnWithdrawal(
      plainTx(),
      asset.amount,
      maxTenantFee,
    );
    var member = own.built;
    if (retryOf != null && member == null) throw retryOf;
    // Advisory. A member's withdrawal also debits the tenancy fee, in the
    // same asset, so it is checked against amount + fee.
    await _assertWithinAvailable(
      asset.network,
      asset.token,
      member == null
          ? asset.amount
          : (BigInt.parse(asset.amount) + BigInt.parse(member.quote.fee))
                .toString(),
      'send',
    );

    // A new-recipient hold still records the speed: the debit happened and
    // the presign exists, so it applies once the hold is released.
    SendResult result;
    try {
      result = member != null
          ? await _submitTransfer(
              member.tx,
              'l1',
              entry: (nodes: ledgerNodes, label: member.entryLabel),
            )
          : await _submitTransfer(plainTx(), 'l1');
    } on VarnirError catch (error) {
      // Plain only because a switch-off refusal was remembered, and refused
      // "name its shard": the switch has since been turned on. Forget it and
      // build the withdrawal again, naming the shard (fresh reads), once.
      if (member == null &&
          own.remembered &&
          nameItsShardRefusal.hasMatch(error.message)) {
        _tagFreeOff = null;
        if (retryOf != null || error.afterTransportFailure) rethrow;
        return _sendOnL1(
          chain,
          to,
          amount,
          token,
          ref,
          repeat,
          speed,
          maxTenantFee: maxTenantFee,
          retryOf: error,
        );
      }
      // Refused only because tag-free fees are off: the plain withdrawal,
      // once, to any node. Never after a transport failure (the first may
      // have committed).
      if (member == null ||
          error.afterTransportFailure ||
          !isSwitchOffTagRefusal(error.message)) {
        rethrow;
      }
      try {
        result = await _submitTransfer(plainTx(), 'l1');
      } on VarnirError catch (second) {
        // Refused again "name its shard": the switch is on; the first
        // refusal is the one that says why.
        if (nameItsShardRefusal.hasMatch(second.message)) throw error;
        rethrow;
      }
      member = null; // nothing was charged
      _tagFreeOff = (
        until: DateTime.now().add(tagFreeOffMemory),
        tm: own.tmKey!,
      );
    }
    if (member != null) result = result._withTenant(member);
    if (result.held) {
      // Nothing went out, so there is no payout to speed up.
      return result._with(settledOn: 'l1');
    }
    if (speed == null) {
      // An omitted speed is the default and sends nothing extra.
      return result._with(settledOn: 'l1', speed: PayoutSpeed.economy);
    }
    final recorded = await _recordWithdrawalSpeed(result.umid ?? '', speed);
    return result._with(settledOn: 'l1', speed: speed, speedRecorded: recorded);
  }

  /// Records an explicit payout speed with the API, after the withdrawal was
  /// accepted: `POST /api/withdrawals/speed`, body exactly
  /// `{"umid":...,"speed":...}`, signed.
  ///
  /// BEST-EFFORT, AND NEVER AN ERROR. The money has already moved; failing
  /// the send here would invite the caller to send again. A 503 (the API
  /// could not read the identity yet) or a network failure is retried once.
  Future<bool> _recordWithdrawalSpeed(String umid, PayoutSpeed speed) async {
    final bodyText = al.canonicalJson({'umid': umid, 'speed': speed.name});
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) await Future<void>.delayed(withdrawalSpeedRetryDelay);
      try {
        // Signed per attempt: the timestamp is part of the signed message.
        final headers = _apiAuthHeaders(
          _routeWithdrawalSpeed,
          bodyText,
          ownKey: true,
        )..['content-type'] = 'application/json';
        final status = await transport.apiPostStatus(
          'recordWithdrawalSpeed',
          '/api/withdrawals/speed',
          bodyText,
          headers,
          timeout: _withdrawalSpeedTimeout,
        );
        if (status >= 200 && status < 300) return true;
        if (status != 503) return false;
      } on VarnirError catch (e) {
        // No API base: retrying cannot help. Unreachable: the one retry.
        if (e.code == VarnirErrorCode.validation) return false;
      }
    }
    return false;
  }

  /// Moves funds to another Varnir identity - instant, gas-free, inside
  /// Varnir.
  ///
  /// [wallet] and [toAddress] are for a transfer raised on behalf of an
  /// address-routed [send]; leave them out when [to] is the identity itself.
  ///
  /// With no [tenant] (the usual case) and [ledgerNodes] set, this reads the
  /// identity's own stream and, when its membership record names a tenancy
  /// (`tm.m`) that is live, not stopped, in `membership` signing and still
  /// counts it a member ([identityTenancy], the ledger's rule), names that
  /// tenancy's one valid shard: with [maxTenantFee] the tagged form with that
  /// cap as `maxFee`, without it the tag-free form (`{version}`, no id, no
  /// bound; [feeBoundShape]). Anyone else sends untagged, as before. A
  /// self-added tag the ledger refuses only because tag-free fees are off
  /// ([switchOffTagRefusals]) is sent once more untagged. Own stream
  /// unreadable: untagged; tenancy unreadable: TENANT_READ_FAILED.
  ///
  /// [maxTenantFee] (OPTIONAL, HIGHLY RECOMMENDED): the most tenancy fee, in
  /// the asset's smallest unit (pass the fee the user saw), signed as
  /// `maxFee`; one below the quoted fee is refused before signing
  /// (VALIDATION). The ledger: no cap, the send processes (refused if the fee is above 3% of the amount, and refused right after a fee rise until a
  /// cap is signed); fee <= cap, it processes; fee > cap, it fails.
  Future<SendResult> transferOnLedger({
    required String chain,
    required String to,
    required String amount,
    String? token,
    String? wallet,
    String? toAddress,
    String? ref,
    bool repeat = false,
    TenantRef? tenant,
    String? maxTenantFee,
  }) => _transferOnLedger(
    chain: chain,
    to: to,
    amount: amount,
    token: token,
    wallet: wallet,
    toAddress: toAddress,
    ref: ref,
    repeat: repeat,
    tenant: tenant,
    maxTenantFee: maxTenantFee,
  );

  /// [transferOnLedger]; [retryOf] is set on the one tagged rebuild after a
  /// remembered switch-off went stale: the refusal that started it, thrown as
  /// is (no second send) when the fresh reads find no usable tenancy.
  Future<SendResult> _transferOnLedger({
    required String chain,
    required String to,
    required String amount,
    String? token,
    String? wallet,
    String? toAddress,
    String? ref,
    bool repeat = false,
    TenantRef? tenant,
    String? maxTenantFee,
    VarnirError? retryOf,
  }) async {
    _validateRef(ref, 'transferOnLedger');
    final contract = _requireContract(
      'transferOnLedger',
      transferContract,
      'transferContract',
    );
    final asset = await _resolveAsset(chain, token, amount);
    // A tenant-tagged transfer (membership signing) is built by
    // buildMembershipTransfer, the tenant gateway's shape exactly.
    // Not with a cap: the capped form names the tenancy id, which the ledger
    // accepts with the switch off too.
    final ownRead = tenant == null
        ? await _ownTenancy(useMemory: maxTenantFee == null)
        : null;
    final remembered = ownRead?.remembered ?? false;
    final own = remembered ? null : ownRead;
    // A tenancy the ledger counts this identity a member of but whose config
    // the builder cannot use is sent untagged (the ledger decides).
    MembershipTransfer? buildOwn() {
      try {
        return buildMembershipTransfer(
          cryptoTransferId: contract,
          namespace: namespace,
          from: identity,
          to: to,
          network: asset.network,
          token: asset.token,
          amount: asset.amount,
          tenantId: own!.tenantId,
          master: own!.master,
          parent: own!.parent,
          senderState: own!.state,
          expire: _expire(),
          ownerExtra: {
            if (toAddress != null && toAddress.isNotEmpty)
              'toAddress': toAddress,
            if (ref != null && ref.isNotEmpty) 'ref': ref,
            if (repeat) 'repeat': true,
          },
          toExtra: {if (wallet != null && wallet.isNotEmpty) 'wallet': wallet},
        );
      } on VarnirError {
        return null;
      }
    }

    final tagged = own != null
        ? buildOwn()
        : tenant == null
        ? null
        : await _buildTenantTagged(
            tenant: tenant,
            contract: contract,
            to: to,
            asset: asset,
            wallet: wallet,
            toAddress: toAddress,
            ref: ref,
            repeat: repeat,
          );
    if (retryOf != null && tagged == null) throw retryOf;
    // A tagged transfer also debits the tenant fee, in the same asset, so it
    // is checked against amount + fee.
    await _assertWithinAvailable(
      asset.network,
      asset.token,
      tagged == null
          ? asset.amount
          : (BigInt.parse(asset.amount) + BigInt.parse(tagged.quote.fee))
                .toString(),
      'transferOnLedger',
    );
    Json plain() => transferOnLedgerTx(
      identity: identity,
      to: to,
      network: asset.network,
      token: asset.token,
      amount: asset.amount,
      wallet: wallet,
      toAddress: toAddress,
      ref: ref,
      repeat: repeat,
      contract: contract,
      namespace: namespace,
      expire: _expire(),
    );
    if (tagged != null) {
      // A self-added tag carries the caller's cap as maxFee (refused here
      // below the quote), or with no cap the tag-free form (feeBoundShape).
      final tx = own != null || maxTenantFee != null
          ? feeBoundShape(tagged.tx, tagged.quote.fee, maxTenantFee)
          : tagged.tx;
      // Signed with the sender's key only and entered at the tenant family's
      // node (entry-node rendezvous), as the tenant gateway and the
      // minigates send every tenant write.
      try {
        final result = await _submitTransfer(
          tx,
          'l2',
          entry: (nodes: ledgerNodes, label: tagged.entryLabel),
        );
        return result._withTenant(tagged);
      } on VarnirError catch (first) {
        // Refused only because tag-free fees are off: the same transfer
        // untagged, once (a tag this SDK added on its own only).
        if (own == null ||
            first.afterTransportFailure ||
            !isSwitchOffTagRefusal(first.message))
          rethrow;
        try {
          final result = await _submitTransfer(plain(), 'l2');
          // The switch is off: skip self-tagging for a while (in memory only).
          _tagFreeOff = (
            until: DateTime.now().add(tagFreeOffMemory),
            tm: own.tmKey,
          );
          return result;
        } on VarnirError catch (second) {
          if (nameItsShardRefusal.hasMatch(second.message)) throw first;
          rethrow;
        }
      }
    }
    try {
      return await _submitTransfer(
        transferOnLedgerTx(
          identity: identity,
          to: to,
          network: asset.network,
          token: asset.token,
          amount: asset.amount,
          wallet: wallet,
          toAddress: toAddress,
          ref: ref,
          repeat: repeat,
          contract: contract,
          namespace: namespace,
          expire: _expire(),
        ),
        'l2',
      );
    } on VarnirError catch (error) {
      // Untagged only because a switch-off refusal was remembered, and
      // refused "name its shard": the switch has since been turned on. Forget
      // it and build the transfer again, tagged (fresh reads), once.
      if (!remembered || !nameItsShardRefusal.hasMatch(error.message)) rethrow;
      _tagFreeOff = null;
      if (retryOf != null || error.afterTransportFailure) rethrow;
      return _transferOnLedger(
        chain: chain,
        to: to,
        amount: amount,
        token: token,
        wallet: wallet,
        toAddress: toAddress,
        ref: ref,
        repeat: repeat,
        maxTenantFee: maxTenantFee,
        retryOf: error,
      );
    }
  }

  /// A held proposal by its stream id, or null when that stream is not one.
  Future<TransferProposal?> getTransferProposal(String id) async =>
      (await _readProposal(id)).proposal;

  /// [getTransferProposal], plus whether the stream was visible at all and
  /// the document read.
  Future<({TransferProposal? proposal, bool visible, Map<String, dynamic> doc})>
  _readProposal(String id) async {
    final doc = await _readStreamMap(id);
    if (doc['notFound'] == true ||
        (doc['error'] is String && (doc['error'] as String).isNotEmpty)) {
      return (proposal: null, visible: false, doc: doc);
    }
    if (doc['requiresTreasury'] != true) {
      return (proposal: null, visible: true, doc: doc);
    }
    final request = doc['request'] is Map ? doc['request'] as Map : const {};
    final recipient = doc['recipient'];
    final expiresAt = _string(doc['expiresAt']);
    return (
      proposal: TransferProposal(
        id: id,
        umid: _string(doc['umid']),
        network: _string(request['network']),
        token: _string(request['token']),
        amount: _string(request['amount']),
        to: _string(request['to']),
        entry: _string(doc['entry']),
        recipient:
            recipient is Map && _string(recipient['stream'])?.isNotEmpty == true
            ? ProposalRecipient(
                stream: recipient['stream'] as String,
                wallet: _string(recipient['wallet']),
                toAddress: _string(recipient['toAddress']),
              )
            : null,
        approvedBy: _string(doc['approved']),
        approvedAt: _string(doc['approvedAt']),
        proposedBy: _string(doc['proposedBy']),
        voidedBy: _string(doc['voided']),
        voidedAt: _string(doc['voidedAt']),
        expiresAt: expiresAt,
        isExpired: _proposalExpired(expiresAt),
        tenantFeeShard: proposalEscrowShard(doc),
        tenantFee: doc['tenantFee'] is Map
            ? (doc['tenantFee'] as Map).cast<String, dynamic>()
            : null,
        invoice: _proposalInvoice(doc['invoice']),
      ),
      visible: true,
      doc: doc,
    );
  }

  /// Reads a stream the transaction just created until it is visible, and
  /// returns the proposal it holds, if any.
  ///
  /// Read-after-write: the gateway may read a node that has not written this
  /// commit yet. Every id in `$streams.new` exists once the commit has
  /// landed, so not-found here is lag - retried with backoff, and if it never
  /// appears, OUTCOME_UNKNOWN carrying the committed umid rather than a
  /// guess. Not a resend signal.
  Future<({TransferProposal? proposal, Map<String, dynamic> doc})>
  _readCreatedProposal(String id, String umid) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final read = await _readProposal(id);
        if (read.visible) return (proposal: read.proposal, doc: read.doc);
      } catch (_) {
        // Every gateway failed this time; that is lag too.
      }
      if (attempt >= createdStreamRetryDelays.length) break;
      await Future<void>.delayed(createdStreamRetryDelays[attempt]);
    }
    throw VarnirError(
      VarnirErrorCode.outcomeUnknown,
      'transaction $umid COMMITTED, but the stream it created ($id) could not '
      'be read back, so whether it was held for co-sign is unknown. Do NOT '
      'resend: check getTransferProposal("$id") once the gateways catch up',
      committedUmid: umid,
    );
  }

  /// The proposals on this identity waiting for a treasury key, off the
  /// identity's own stream where the contract registers each one. Each is
  /// checked against its proposal stream, so one a confirmation could not
  /// tidy up is not reported as still pending.
  Future<List<PendingApproval>> listPendingApprovals() async {
    final doc = await getIdentityStream();
    final pending = doc['pendingTreasury'];
    if (pending is! Map) return [];
    final ids = pending.keys.map((k) => '$k').toList()..sort();
    final out = <PendingApproval>[];
    for (final id in ids) {
      final summary = pending[id] is Map ? pending[id] as Map : const {};
      final TransferProposal? proposal;
      try {
        proposal = await getTransferProposal(id);
      } catch (_) {
        continue;
      }
      if (proposal == null ||
          proposal.approvedBy != null ||
          proposal.voidedBy != null) {
        continue;
      }
      out.add(
        PendingApproval(
          id: id,
          umid: _string(summary['umid']),
          network: _string(summary['network']),
          token: _string(summary['token']),
          amount: _string(summary['amount']),
          to: _string(summary['to']),
          at: _string(summary['at']),
          expiresAt: proposal.expiresAt,
          isExpired: proposal.isExpired,
        ),
      );
    }
    return out;
  }

  /// Calls [onPending] for every proposal [listPendingApprovals] reports
  /// that this watcher has not reported before, and returns a function that
  /// stops it.
  ///
  /// Polling, deliberately: an approver is usually an automated process that
  /// can neither host a callback nor be relied on to hold a connection open,
  /// and the identity stream is consensus state, so asking it always works.
  ///
  /// The first poll runs at once; the next is scheduled only after one
  /// finishes ([interval] later, default 15 s), so a slow read never stacks
  /// polls. An id is reported at most once per watcher, even if it goes and
  /// comes back. Any error (from the poll or thrown by [onPending]) goes to
  /// [onError], or is swallowed; it never ends the watcher. Stopping cancels
  /// the pending timer; a poll already in flight reports nothing further.
  ///
  /// NOT PINNED: driven by a timer, so no vector sees it; tested in
  /// client_test.dart.
  void Function() watchPendingApprovals(
    void Function(PendingApproval approval) onPending, {
    Duration interval = const Duration(seconds: 15),
    void Function(Object error)? onError,
  }) {
    final seen = <String>{};
    var stopped = false;
    Timer? timer;
    Future<void> tick() async {
      try {
        for (final approval in await listPendingApprovals()) {
          if (stopped) return;
          if (!seen.add(approval.id)) continue;
          onPending(approval);
        }
      } catch (e) {
        onError?.call(e);
      } finally {
        if (!stopped) timer = Timer(interval, tick);
      }
    }

    unawaited(tick());
    return () {
      stopped = true;
      timer?.cancel();
    };
  }

  /// Executes a held proposal on the terms the LEDGER stored - not on
  /// anything passed here.
  ///
  /// Needs a key with treasury authority on this identity. The authority
  /// check before submitting is not politeness: without it, a key that
  /// cannot confirm still gets a umid back, because the contract quietly
  /// re-files the request as a BRAND-NEW proposal. The caller would see
  /// success and nothing would have moved.
  ///
  /// Single-use: confirming twice is refused as "Approved Already" rather
  /// than sending twice, so a retry after an ambiguous timeout is safe.
  Future<String> confirmTransfer(String proposalId) async {
    final contract = _requireContract(
      'confirmTransfer',
      transferContract,
      'transferContract',
    );
    final proposal = await getTransferProposal(proposalId);
    if (proposal == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$proposalId is not a treasury proposal on this network',
      );
    }
    if (proposal.approvedBy != null && proposal.approvedBy!.isNotEmpty) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'proposal $proposalId was already confirmed by ${proposal.approvedBy} - '
        'proposals are single-use',
      );
    }
    if (proposal.isExpired) {
      throw VarnirError(
        VarnirErrorCode.expired,
        'proposal $proposalId can no longer be confirmed (expiresAt '
        '"${proposal.expiresAt}"; an absent expiry reads as expired, fail-closed, '
        'the same as the contract). Void it instead if it is no longer wanted',
      );
    }
    if (proposal.entry == 'transfer' && proposal.recipient == null) {
      throw validationError(
        'proposal $proposalId: proposal predates recipient storage; void and resubmit',
      );
    }
    // A payinvoice proposal is confirmed by naming its own recipient, invoice
    // and wallet again; the ledger refuses it with this same message when it
    // recorded none of them.
    if (proposal.entry == 'payinvoice' &&
        (proposal.recipient == null || proposal.invoice == null)) {
      throw validationError(
        'Proposal $proposalId: PayInvoice - the proposal does not record its '
        'invoice; void it and pay again.',
      );
    }
    await _requireTreasuryAuthority(proposalId, 'confirm');
    final tx = confirmTransferTx(
      identity: identity,
      proposalId: proposalId,
      network: proposal.network,
      token: proposal.token,
      amount: proposal.amount,
      to: proposal.to,
      recipientStream: proposal.recipient?.stream,
      contract: contract,
      namespace: namespace,
      expire: _expire(),
    );
    // R2: a proposal holding its tenancy fee in escrow names that shard,
    // which the confirm pays; the ledger refuses a confirm without it.
    final shard = proposal.tenantFeeShard;
    if (shard != null) {
      (tx[r'$o'] as Map<String, dynamic>)['tenant'] = {r'$stream': shard};
    }
    // A payinvoice proposal (M-B) is paid on the ledger: no L1 wallet. The
    // confirm names the invoice and its wallet as stored and, for a tenancy
    // invoice, the creator's shard as $o.invoiceTenant, worked out now from
    // the agreed node read (the ledger re-runs every invoice check at the
    // confirm).
    final invoice = proposal.invoice;
    if (proposal.entry == 'payinvoice' && invoice != null) {
      final invoiceTenant = await _confirmInvoiceTenant(invoice.id);
      final outputs = tx[r'$o'] as Map<String, dynamic>;
      outputs['invoice'] = {r'$stream': invoice.id};
      outputs['wallet'] = {r'$stream': invoice.wallet};
      if (invoiceTenant != null) {
        outputs['invoiceTenant'] = {r'$stream': invoiceTenant};
      }
    }
    return _submit(tx);
  }

  /// Retires a held proposal without executing it. Moves no money, and
  /// cannot.
  ///
  /// Who may void: the key that RAISED it, or any key that could have
  /// confirmed it. A read-only or off-ledger key never may.
  Future<String> voidTransfer(String proposalId) async {
    final contract = _requireContract(
      'voidTransfer',
      transferContract,
      'transferContract',
    );
    final proposal = await getTransferProposal(proposalId);
    if (proposal == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$proposalId is not a treasury proposal on this network',
      );
    }
    if (proposal.approvedBy != null && proposal.approvedBy!.isNotEmpty) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'proposal $proposalId was already confirmed by ${proposal.approvedBy} - '
        'a confirmed proposal cannot be voided',
      );
    }
    if (proposal.voidedBy != null && proposal.voidedBy!.isNotEmpty) {
      throw VarnirError(
        VarnirErrorCode.alreadySettled,
        'proposal $proposalId was already voided by ${proposal.voidedBy} - '
        'voiding is single-use, the same as confirming',
      );
    }
    if (proposal.proposedBy == null || proposal.proposedBy != _ownKeyHash()) {
      await _requireTreasuryAuthority(proposalId, 'void');
    }
    return _submit(
      voidTransferTx(
        identity: identity,
        proposalId: proposalId,
        contract: contract,
        namespace: namespace,
        expire: _expire(),
      ),
    );
  }

  /// The tenancy this identity's own record makes it a member of
  /// ([identityTenancy]) and the documents the tag is built from, or null
  /// (untagged). Own stream unreadable or absent, or no ledger nodes: null
  /// (the ledger decides). The tenancy unreadable: TENANT_READ_FAILED.
  /// `remembered` (the other fields empty): untagged only because a
  /// switch-off refusal is remembered for this record; only with
  /// [useMemory]. [kind] ("transfer", "withdrawal" or "send") names the
  /// operation in the TENANT_READ_FAILED message.
  Future<
    ({
      String tenantId,
      Map<String, dynamic>? master,
      Map<String, dynamic>? parent,
      Map<String, dynamic>? state,
      String tmKey,
      bool remembered,
    })?
  >
  _ownTenancy({bool useMemory = true, String kind = 'transfer'}) async {
    if (ledgerNodes.isEmpty) return null;
    Map<String, dynamic>? state;
    try {
      state = (await _readAgreedStreams([identity]))[identity]!.doc;
    } catch (_) {
      return null;
    }
    final tenantId = membershipTenancyId(state);
    if (tenantId == null) return null;
    // A switch-off refusal remembered for this same membership record: send
    // untagged without reading the tenancy (in memory, per client).
    final tmKey = jsonEncode(state?['tm']);
    final off = _tagFreeOff;
    if (off != null && useMemory) {
      if (DateTime.now().isBefore(off.until) && off.tm == tmKey) {
        return (
          tenantId: tenantId,
          master: null,
          parent: null,
          state: state,
          tmKey: tmKey,
          remembered: true,
        );
      }
      _tagFreeOff = null;
    }
    Future<Map<String, dynamic>?> readOrNull(String id, String what) async {
      final r = (await _readAgreedStreams([id]))[id]!;
      if (r.doc != null) return r.doc;
      if (r.why.startsWith('not found')) return null;
      throw VarnirError(
        VarnirErrorCode.tenantReadFailed,
        'Could not read $what $id from the ledger nodes (${r.why}), so whether '
        'this $kind carries its tenancy fee is unknown. Nothing was signed. '
        'Retry shortly.',
      );
    }

    final master = await readOrNull(tenantId, "this identity's tenancy");
    final parentId = master?['parentId'];
    final parent = parentId is String && parentId.isNotEmpty
        ? await readOrNull(parentId, "this identity's tenancy's parent")
        : null;
    if (identityTenancy(identity, state, master, parent) == null) return null;
    return (
      tenantId: tenantId,
      master: master,
      parent: parent,
      state: state,
      tmKey: tmKey,
      remembered: false,
    );
  }

  /// [_sendOnL1]'s member-paid withdrawal (W2) for the tenancy this
  /// identity's own record names. `built` null sends the plain withdrawal:
  /// not a member the ledger counts, a switch-off refusal remembered for the
  /// same record (`remembered`; the memory applies with a cap too, as the
  /// capped withdrawal names no id either), or a tenancy whose config the
  /// builder cannot use (the ledger decides). The caller's own amount or cap
  /// refused by the builder is thrown: nothing signed.
  Future<({MembershipTransfer? built, String? tmKey, bool remembered})>
  _buildOwnWithdrawal(Json tx, String amountRaw, String? maxFee) async {
    final own = await _ownTenancy(kind: 'withdrawal');
    if (own == null) return (built: null, tmKey: null, remembered: false);
    if (own.remembered) {
      return (built: null, tmKey: own.tmKey, remembered: true);
    }
    try {
      return (
        built: buildMemberWithdrawal(
          tx: tx,
          from: identity,
          amount: amountRaw,
          tenantId: own.tenantId,
          master: own.master,
          parent: own.parent,
          senderState: own.state,
          maxFee: maxFee,
        ),
        tmKey: own.tmKey,
        remembered: false,
      );
    } on VarnirError catch (e) {
      if (RegExp(
        r"^(amount must|maxTenantFee must|This identity's tenancy now charges)",
      ).hasMatch(e.message)) {
        rethrow;
      }
      return (built: null, tmKey: own.tmKey, remembered: false);
    }
  }

  /// Whether tag-free tenancy fees (`tenantFeeFromIdentity`) are on, as more
  /// than half of this client's ledger nodes serve Varnir.CryptoTransfer's
  /// contract data ([readTagFreeFeesOnFromNodes]). Cached a few minutes; never
  /// throws; anything it cannot read is false (OFF), including a client with
  /// no `transferContract` or no ledger nodes. [fresh] asks the nodes now (the
  /// last check before signing); it still fails closed. Reads only; signs
  /// nothing.
  Future<bool> readTagFreeFeesOn({bool fresh = false}) =>
      readTagFreeFeesOnFromNodes(
        transport.httpClient,
        ledgerNodes,
        transferContract ?? '',
        fresh: fresh,
      );

  /// The tenancy fee a send of [amountRaw] (smallest unit of the asset sent)
  /// from this identity would carry, for the review a wallet shows before
  /// signing, or null when this identity sends as the hub (no membership
  /// record, a record without `m`, revoked, a stopped or `live` tenancy:
  /// [identityTenancy], the rule [send] tags by). Priced with the functions
  /// the send is built with ([quoteMemberFee]) from the master's current fee
  /// config: `transfer` for a send that settles on the ledger, `withdrawal`
  /// for an L1 withdrawal (W2). Pass the one shown to [send] as
  /// `maxTenantFee`, so a fee that rose in between is refused before signing.
  ///
  /// Reads only (this identity's stream, its tenancy and a sub-tenancy's
  /// parent, from the ledger nodes, `POST /a/stream`); signs nothing and
  /// ignores the switch-off memory. TENANT_READ_FAILED when the tenancy
  /// cannot be read; VALIDATION for an amount that is not a whole-number
  /// string (before any read) or a fee config the quote cannot use. Null too
  /// when the client has no ledger nodes or its own stream is unreadable.
  Future<TenantFeeQuote?> quoteTenantFee({required String amountRaw}) async {
    if (!RegExp(r'^[0-9]{1,40}$').hasMatch(amountRaw)) {
      throw validationError(
        'amountRaw must be a whole-number string in the smallest unit of the '
        'asset sent.',
      );
    }
    final own = await _ownTenancy(useMemory: false, kind: 'send');
    if (own == null) return null;
    try {
      return TenantFeeQuote(
        tenantId: own.tenantId,
        shardId: shardStreamId(
          own.tenantId,
          shardIndexFor(
            identity,
            own.master?['feeConfig'] is Map
                ? (own.master!['feeConfig'] as Map).cast<String, dynamic>()
                : null,
          ),
        ),
        transfer: quoteMemberFee(own.master, own.parent, 'transfer', amountRaw),
        withdrawal: quoteMemberFee(
          own.master,
          own.parent,
          'withdrawal',
          amountRaw,
        ),
      );
    } catch (e) {
      final why = e is StateError
          ? e.message
          : e is ArgumentError
          ? '${e.message}'
          : e is FormatException
          ? e.message
          : '$e';
      throw validationError(
        "This identity's tenancy fee cannot be quoted: $why",
      );
    }
  }

  /// The tenant-tagged body for [transferOnLedger]'s `tenant` option.
  ///
  /// Reads the tenant master, a sub-tenant's parent and this identity's own
  /// stream (for its `tm` record) straight from the ledger nodes
  /// (`POST /a/stream`, one node by default, or [nodeReadQuorum] agreeing when that is 2 or more),
  /// then builds with [buildMembershipTransfer], which refuses early with a
  /// TENANT_* code. No gateway is asked unless [nodeReadGatewayFallback] is
  /// set.
  Future<MembershipTransfer> _buildTenantTagged({
    required TenantRef tenant,
    required String contract,
    required String to,
    required ({String network, String token, String amount}) asset,
    String? wallet,
    String? toAddress,
    String? ref,
    required bool repeat,
  }) async {
    final tenantId = tenant.id;
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(tenantId)) {
      throw validationError(
        'tenant.id must be the 64-character hex id of the tenant master this '
        'identity joined.',
      );
    }
    if (ledgerNodes.isEmpty) {
      throw validationError(
        'A tenant-tagged transfer reads the tenant from the ledger nodes and '
        'submits to them, but this client was built without any. Pass '
        'VarnirClientOptions.ledgerNodes (node1..node4, in that order)',
      );
    }
    final first = await _readAgreedStreams([tenantId, identity]);
    final master = first[tenantId]!;
    final senderState = first[identity]!;
    // An empty read is not found OR nodes that did not agree: neither proves
    // "not a member".
    if (master.doc == null) {
      throw VarnirError(
        VarnirErrorCode.tenantReadFailed,
        'Could not read the tenant master $tenantId from the ledger nodes '
        '(${master.why}). Check the id, or retry.',
      );
    }
    if (senderState.doc == null) {
      throw VarnirError(
        VarnirErrorCode.tenantReadFailed,
        "Could not read this identity's own stream ($identity) from the "
        'ledger nodes (${senderState.why}), so its membership is unknown. '
        'Retry shortly.',
      );
    }
    final parentId = master.doc!['parentId'] is String
        ? master.doc!['parentId'] as String
        : null;
    final parentRead = parentId == null
        ? null
        : (await _readAgreedStreams([parentId]))[parentId]!;
    if (parentId != null && parentRead!.doc == null) {
      throw VarnirError(
        VarnirErrorCode.tenantReadFailed,
        "Could not read the sub-tenant's parent master $parentId from the "
        'ledger nodes (${parentRead.why}). Retry shortly.',
      );
    }
    return buildMembershipTransfer(
      cryptoTransferId: contract,
      namespace: namespace,
      from: identity,
      to: to,
      network: asset.network,
      token: asset.token,
      amount: asset.amount,
      tenantId: tenantId,
      master: master.doc,
      parent: parentRead?.doc,
      senderState: senderState.doc,
      expire: _expire(),
      ownerExtra: {
        if (toAddress != null && toAddress.isNotEmpty) 'toAddress': toAddress,
        if (ref != null && ref.isNotEmpty) 'ref': ref,
        if (repeat) 'repeat': true,
      },
      toExtra: {if (wallet != null && wallet.isNotEmpty) 'wallet': wallet},
    );
  }

  /// Stream documents read straight from the ledger nodes with
  /// [nodeReadQuorum] agreeing: per id, the agreed document, or null with
  /// `why`. Only when [nodeReadGatewayFallback] is set is a stream that
  /// reached no quorum read through the gateways instead.
  Future<Map<String, ({Map<String, dynamic>? doc, String why})>>
  _readAgreedStreams(List<String> ids) async {
    final reads = await readStreamsFromNodes(
      transport.httpClient,
      ledgerNodes,
      ids,
      quorum: nodeReadQuorum,
      timeout: nodeReadTimeout,
    );
    final out = <String, ({Map<String, dynamic>? doc, String why})>{};
    for (final id in ids) {
      final r = reads[id]!;
      if (r.ok) {
        out[id] = (
          doc: r.doc,
          why: r.doc != null
              ? ''
              : nodeReadQuorum == 1
              ? 'not found on the ledger node read'
              : 'not found on $nodeReadQuorum agreeing nodes',
        );
      } else if (nodeReadGatewayFallback) {
        out[id] = (
          doc: await _readStreamDocViaGateways(id),
          why: '${r.reason}; the gateway fallback found nothing either',
        );
      } else {
        out[id] = (doc: null, why: r.reason);
      }
    }
    return out;
  }

  /// One stream's document off the gateways, or null for a not-found or
  /// error body (or no gateway answering).
  Future<Map<String, dynamic>?> _readStreamDocViaGateways(String id) async {
    try {
      if (id.contains(':volatile')) return null;
      final raw = await transport.getChecked(
        '/console/stream/${encodePathSegment(id)}',
      );
      final doc = jsonDecode(raw);
      if (doc is! Map) return null;
      if (_truthyJson(doc['notFound']) || _truthyJson(doc['error'])) {
        return null;
      }
      return doc.cast<String, dynamic>();
    } catch (_) {
      return null;
    }
  }

  /// Signs, submits, and reads whether money actually moved. [kind] is the
  /// hold kind a new-recipient hold on it would be: "l1" for a withdrawal,
  /// "l2" for a ledger transfer.
  Future<SendResult> _submitTransfer(
    Json tx,
    String kind, {
    ({List<String> nodes, String label})? entry,
  }) async {
    final SubmitResult result;
    try {
      result = entry == null
          ? await transport.submit(_signed(tx))
          : await sendToStreamNode(
              transport,
              entry.nodes,
              _signed(tx),
              tenantEntryLabel(entry.label),
            );
    } on VarnirError catch (e) {
      // A co-sign hold reported as a REJECTION is not a failure: the ledger
      // refused to commit and said why. Reporting it as one would be as
      // wrong as reporting it as sent.
      if (e.code == VarnirErrorCode.policyCosignRequired) {
        return const SendResult(settled: false, held: true);
      }
      rethrow;
    }

    // The other way a transfer is held: a treasury-gated transfer SUCCEEDS
    // without sending, having written the request to a new stream. The only
    // way to tell is to look at what was created - EVERY created stream,
    // each read until visible, because a failover between two reads can land
    // on a node that has not written this commit yet.
    //
    // A first payment to a new recipient is held for 24 hours instead: the
    // hold is read from $responses first (no extra request), else off the
    // created `l1.presign` / `l2.hold` stream, read in the same pass.
    var hold = holdFromResponses(result.responses, kind);
    for (final id in result.createdStreams) {
      final read = await _readCreatedProposal(id, result.umid);
      if (read.proposal != null) {
        return SendResult(
          umid: result.umid,
          settled: false,
          held: true,
          proposalId: read.proposal!.id,
        );
      }
      if (hold == null && _truthyJson(read.doc['hold'])) {
        hold = parseTransferHold(read.doc['hold'], id: id, kind: kind);
      }
    }
    if (hold != null) {
      // Remembered so waitForTransfer(umid) alone still sees it.
      _knownHolds.remember(result.umid, hold);
      return SendResult(
        umid: result.umid,
        settled: false,
        held: false,
        hold: hold,
      );
    }
    return SendResult(umid: result.umid, settled: true, held: false);
  }
}

/// Fails fast, before any request, on a ref outside 1-256 characters. An
/// empty ref means omitted.
void _validateRef(String? ref, String method) {
  if (ref != null && ref.length > 256) {
    throw validationError('$method: ref must be 1-256 characters');
  }
}

bool _truthyJson(Object? v) => !(v == null || v == false || v == 0 || v == '');
