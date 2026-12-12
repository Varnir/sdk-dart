import 'plan_limits.dart';

/// Varnir's stable error vocabulary. The [wire] strings cross a process
/// boundary and are matched on by callers in every language, so they are the
/// contract - not the Dart identifiers.
///
/// Ported from the TypeScript reference's `errors.ts`, which implements
/// section 6 of the SDK core contract. See there for the message-to-code
/// survey each of these was derived from.
enum VarnirErrorCode {
  /// The signer's L2 balance cannot cover the debit.
  insufficientBalance('INSUFFICIENT_BALANCE'),

  /// The signing key lacks the stake or authority.
  notOwner('NOT_OWNER'),

  /// The target already reached a terminal state.
  alreadySettled('ALREADY_SETTLED'),

  /// Past the object's own validity window - an order, a treasury proposal,
  /// or an authority key that has passed its own `expire`.
  expired('EXPIRED'),

  /// Blocked by the propose/confirm separation of duties. NOT the "silent
  /// success" of a held send, which comes back as a result, not an error.
  treasuryGated('TREASURY_GATED'),

  /// Any other contract-level "no" - the fallback bucket.
  contractRejected('CONTRACT_REJECTED'),

  /// A referenced id does not exist, or is not the type expected.
  notFound('NOT_FOUND'),

  /// A malformed request, caught here or by the contract's own format checks.
  validation('VALIDATION'),

  /// No node or gateway answered. The only blindly retryable code.
  nodeUnreachable('NODE_UNREACHABLE'),

  policyPerTxExceeded('POLICY_PER_TX_EXCEEDED'),
  policyAssetDenied('POLICY_ASSET_DENIED'),
  policyRecipientDenied('POLICY_RECIPIENT_DENIED'),
  policyPeriodCapExceeded('POLICY_PERIOD_CAP_EXCEEDED'),

  /// A SWAP leg over the key's co-sign threshold. A `send` over it is not
  /// refused - it comes back held, as a [SendResult] with `held` set.
  policyCosignRequired('POLICY_COSIGN_REQUIRED'),

  /// The key lacks the off-ledger scope for this REST route.
  scopeDenied('SCOPE_DENIED'),

  /// An outgoing transaction named an identity social recovery has retired.
  /// [VarnirError.newIdentity] names its successor.
  identityRecovered('IDENTITY_RECOVERED'),

  /// An identical payment was sent in the last 10 minutes.
  /// [VarnirError.priorUmid] and [VarnirError.priorAt] name it.
  repeatPayment('REPEAT_PAYMENT'),

  /// Held by the new-recipient protection; [VarnirError.holdUntil] says when
  /// it releases by itself.
  withdrawalHeld('WITHDRAWAL_HELD'),
  holdCodeInvalid('HOLD_CODE_INVALID'),
  holdSpeedupLocked('HOLD_SPEEDUP_LOCKED'),
  holdOwnerKeyRequired('HOLD_OWNER_KEY_REQUIRED'),
  holdNotActive('HOLD_NOT_ACTIVE'),

  /// An off-ledger plan cap refused a create.
  planLimit('PLAN_LIMIT'),

  // Wallet checks (VarnirClient.checkWallet and its companions). Each is
  // raised as a [WalletCheckError], which carries the retry guidance.

  /// Checks are off: paused, not on this network or plan, or no Plans ids.
  checkNotEnabled('CHECK_NOT_ENABLED'),

  /// The credit balance cannot cover the hold. Nothing was charged.
  insufficientCredits('INSUFFICIENT_CREDITS'),

  /// The quote (its ref or its hold) is past its window, or the price moved.
  quoteExpired('QUOTE_EXPIRED'),

  /// The hold was refused or does not match, or the payment failed.
  holdRejected('HOLD_REJECTED'),

  /// The quote is above the caller's maxPrice. Nothing was held or charged.
  priceTooHigh('PRICE_TOO_HIGH'),

  /// The backend refused the chain data this host read.
  uploadRejected('UPLOAD_REJECTED'),

  /// Too many requests.
  rateLimited('RATE_LIMITED'),

  /// The report is stored but the charge is still being taken (HTTP 202).
  chargePending('CHARGE_PENDING'),

  /// The service, the ledger or the network failed, or answered something
  /// malformed.
  checkUnavailable('CHECK_UNAVAILABLE'),

  /// The transaction COMMITTED ([VarnirError.committedUmid]) but what it
  /// created could not be read back in time, so whether it moved money or is
  /// held for co-sign is not known yet. Never resend: confirm first.
  outcomeUnknown('OUTCOME_UNKNOWN'),

  /// A tenant-tagged `transferOnLedger` (option `tenant`) was refused before
  /// anything was signed: the sender's stream holds no membership record
  /// (`tm`) for that tenant, or it was revoked. Join the tenant first.
  tenantNotMember('TENANT_NOT_MEMBER'),

  /// No longer raised: there is no membership lease (2026-11-30). Kept for
  /// code that matches on it.
  tenantMembershipExpired('TENANT_MEMBERSHIP_EXPIRED'),

  /// The tenant signs every transfer (`live` signing), so its tenant key must
  /// sign the shard: send through the tenant gateway.
  tenantNeedsGateway('TENANT_NEEDS_GATEWAY'),

  /// The tenant master, its parent or this identity's own stream could not be
  /// read from the ledger nodes: no node gave a usable answer (quorum 1), or fewer than
  /// `nodeReadQuorum` nodes returned the same state (quorum 2 or more). NEVER means "not a
  /// member": membership could not be checked at all. Retry.
  tenantReadFailed('TENANT_READ_FAILED');

  const VarnirErrorCode(this.wire);

  /// The stable string every Varnir SDK uses for this code.
  final String wire;

  /// Whether this is a spend-policy refusal - the key was bounded, not
  /// broken. Worth telling apart: a policy refusal is the system working.
  bool get isPolicy =>
      this == policyPerTxExceeded ||
      this == policyAssetDenied ||
      this == policyRecipientDenied ||
      this == policyPeriodCapExceeded ||
      this == policyCosignRequired ||
      this == scopeDenied;

  @override
  String toString() => wire;
}

/// A Varnir failure carrying a stable [code].
///
/// [message] is the underlying text, kept verbatim: a classifier that
/// discarded it would leave a caller unable to see what the ledger said.
class VarnirError implements Exception {
  VarnirError(
    this.code,
    this.message, {
    this.afterTransportFailure = false,
    String? committedUmid,
    String? holdUntil,
    String? holdId,
    PlanLimitRefusal? planLimit,
    this.cause,
    this.nextFreeAmount,
    this.walletId,
    this.invoiceId,
  }) : planLimit = code == VarnirErrorCode.planLimit ? planLimit : null,
       holdId = code == VarnirErrorCode.withdrawalHeld ? holdId : null,
       committedUmid = code == VarnirErrorCode.outcomeUnknown
           ? committedUmid
           : null,
       newIdentity = code == VarnirErrorCode.identityRecovered
           ? _identityRecoveredPattern.firstMatch(message)?.group(1)
           : null,
       priorUmid = code == VarnirErrorCode.repeatPayment
           ? parseRepeatRefusal(message)?.priorUmid
           : null,
       priorAt = code == VarnirErrorCode.repeatPayment
           ? parseRepeatRefusal(message)?.priorAt
           : null,
       holdUntil = code == VarnirErrorCode.withdrawalHeld
           ? holdUntil ?? parseHeldUntil(message)
           : null;

  /// A ledger or API refusal, classified by [classifyRejectionMessage].
  factory VarnirError.rejection(
    String message, {
    bool afterTransportFailure = false,
  }) => VarnirError(
    classifyRejectionMessage(message),
    message,
    afterTransportFailure: afterTransportFailure,
  );

  /// The stable failure kind. Branch on this, not on [message].
  final VarnirErrorCode code;

  final String message;

  /// True only when a blind resend is safe - [VarnirErrorCode.nodeUnreachable].
  /// Everything else is terminal, or retryable only after the caller changes
  /// something, which is not a blind resend.
  bool get retryable => code == VarnirErrorCode.nodeUnreachable;

  /// Whether this is a spend-policy refusal. See [VarnirErrorCode.isPolicy].
  bool get policy => code.isPolicy;

  /// Set only for [VarnirErrorCode.identityRecovered]: the successor identity.
  final String? newIdentity;

  /// Set only for [VarnirErrorCode.repeatPayment]: the prior payment's umid.
  final String? priorUmid;

  /// Set only for [VarnirErrorCode.repeatPayment]: the prior payment's ISO
  /// time, verbatim (no date parsing), so it compares across languages.
  final String? priorAt;

  /// Set only for [VarnirErrorCode.withdrawalHeld]: when the hold ends.
  final String? holdUntil;

  /// Set only for [VarnirErrorCode.withdrawalHeld], when the hold's id is
  /// known: what speedUpTransfer and cancelHeldTransfer take.
  final String? holdId;

  /// Set only for [VarnirErrorCode.planLimit]: which cap refused, the plan,
  /// and the count against the cap.
  final PlanLimitRefusal? planLimit;

  /// Set only for [VarnirErrorCode.outcomeUnknown]: the transaction that
  /// committed but whose result could not yet be read.
  final String? committedUmid;

  /// True when an earlier node in the same submit failed at the transport
  /// level (no answer, or an unreadable one) before this rejection arrived.
  ///
  /// That earlier node may have COMMITTED the transaction and only lost the
  /// reply, so this rejection may be the next node refusing a duplicate - the
  /// money may already have moved. Treat the outcome as unknown, not as a
  /// clean refusal to edit and retry.
  final bool afterTransportFailure;

  /// What stopped the operation, when that was something other than the
  /// ledger's own answer.
  final Object? cause;

  /// The next free invoice amount (smallest units), set ONLY where this SDK
  /// computed it from an agreed read of the wallet: the refuse-mode clash of
  /// `createInvoice`. It is never parsed from a node's or the scanner's text
  /// and never set by the constructors that classify a message, so every
  /// other error (unknown outcome, tenancy, owner key, scanner) carries null.
  final String? nextFreeAmount;

  /// The wallet a failed `createInvoice` call claimed, when it claimed one
  /// before failing, so the caller can pass it as `walletId` on the retry
  /// rather than claim another. Null otherwise.
  String? walletId;

  /// The invoice an ALREADY_SETTLED `createInvoice` retry refers to: the
  /// retry token already made it (it is paid, cancelled or expired now), so a
  /// new invoice needs a new `fixedExpireAt`. Set only there, from the
  /// SDK's own umid of the refused create; null on every other error.
  final String? invoiceId;

  @override
  String toString() => '${code.wire}: $message';
}

/// Varnir.Recovery's refusal of an outgoing transaction from a retired
/// identity; captures the successor.
final RegExp _identityRecoveredPattern = RegExp(
  r'identity recovered\s*-\s*new identity is ([0-9a-f]{64})',
  caseSensitive: false,
);

/// Varnir.CryptoTransfer's repeat-guard refusal; captures the prior umid and
/// its ISO time. The reference's REPEAT_PAYMENT_PATTERN exactly - same
/// groups, same case-insensitivity, unanchored.
final RegExp _repeatPaymentPattern = RegExp(
  r'repeat payment: identical to (\S+) at (\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)',
  caseSensitive: false,
);

final RegExp _withdrawalHeldUntilPattern = RegExp(
  r'(?:withdrawal|transfer|payment)\s+held\s+until\s+(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)',
  caseSensitive: false,
);

/// The prior payment a REPEAT_PAYMENT refusal names, or null for any other
/// message.
({String priorUmid, String priorAt})? parseRepeatRefusal(String message) {
  final match = _repeatPaymentPattern.firstMatch(message);
  if (match == null) return null;
  return (priorUmid: match.group(1)!, priorAt: match.group(2)!);
}

/// The ISO release time a WITHDRAWAL_HELD refusal names, or null.
String? parseHeldUntil(String message) =>
    _withdrawalHeldUntilPattern.firstMatch(message)?.group(1);

/// Which hold code a lower-cased rejection names, or null. Checked before
/// every broader bucket.
VarnirErrorCode? _classifyHoldMessage(String m) {
  if (m.contains('hold_owner_key_required') ||
      RegExp(
        r'(speed-?up|holdrelease|release|turn\w* (?:it )?off|disabl\w*|holdconfig)[^.]{0,60}needs? the owner key',
      ).hasMatch(m)) {
    return VarnirErrorCode.holdOwnerKeyRequired;
  }
  if (m.contains('hold_speedup_locked') ||
      RegExp(r'speed-?up (?:is )?locked').hasMatch(m)) {
    return VarnirErrorCode.holdSpeedupLocked;
  }
  if (m.contains('hold_code_invalid') ||
      RegExp(r'invalid (?:hold|speed-?up) code').hasMatch(m) ||
      RegExp(r'(?:hold|speed-?up) code (?:is )?invalid').hasMatch(m)) {
    return VarnirErrorCode.holdCodeInvalid;
  }
  if (m.contains('hold_not_active') ||
      RegExp(r'hold (?:is )?not active').hasMatch(m) ||
      RegExp(r'hold (?:already|was already) (?:released|cancel)').hasMatch(m)) {
    return VarnirErrorCode.holdNotActive;
  }
  if (m.contains('withdrawal_held') ||
      _withdrawalHeldUntilPattern.hasMatch(m) ||
      RegExp(r'withdrawal (?:is )?held').hasMatch(m)) {
    return VarnirErrorCode.withdrawalHeld;
  }
  return null;
}

/// Maps a ledger or API rejection message to a stable code.
///
/// A line-for-line port of the reference's `classifyRejectionMessage`, and
/// THE ORDER OF THESE CHECKS IS LOAD-BEARING: each place where two buckets
/// could claim one message was resolved on purpose. Anything unrecognised is
/// [VarnirErrorCode.contractRejected] - the honest answer, rather than a guess
/// that sends a caller to fix the wrong thing.
VarnirErrorCode classifyRejectionMessage(String message) {
  final m = message.toLowerCase();

  if (_identityRecoveredPattern.hasMatch(message)) {
    return VarnirErrorCode.identityRecovered;
  }
  if (_repeatPaymentPattern.hasMatch(message)) {
    return VarnirErrorCode.repeatPayment;
  }

  // The new-recipient hold. Before ALREADY_SETTLED ("hold already cancelled"
  // would otherwise land in its `already cancel` match) and before NOT_OWNER.
  final hold = _classifyHoldMessage(m);
  if (hold != null) return hold;

  if (m.contains('approval mismatched') ||
      m.contains('cannot verify your own proposal') ||
      m.contains('verifier key cannot raise')) {
    return VarnirErrorCode.treasuryGated;
  }

  if (m.contains('already filled') ||
      m.contains('already fully filled') ||
      m.contains('order already') ||
      m.contains('approved already') ||
      m.contains('voided already') ||
      m.contains('proposal voided') ||
      m.contains('already signed') ||
      m.contains('already settled') ||
      RegExp(r'already\s+(filled|settled|cancel)').hasMatch(m) ||
      // Onboarding is single-use and, once done, terminal: an existing
      // stream name is a success, not a failure.
      m.contains('stream name exists')) {
    return VarnirErrorCode.alreadySettled;
  }

  // Note the contract's own "to low" typo - matched as written, not as meant.
  if (m.contains('part-balance') ||
      m.contains('balance to low') ||
      m.contains('balance too low')) {
    return VarnirErrorCode.insufficientBalance;
  }

  // Spend-policy rejections carry the code verbatim as the reject string.
  if (m.contains('policy_per_tx_exceeded')) {
    return VarnirErrorCode.policyPerTxExceeded;
  }
  if (m.contains('policy_asset_denied')) {
    return VarnirErrorCode.policyAssetDenied;
  }
  if (m.contains('policy_recipient_denied')) {
    return VarnirErrorCode.policyRecipientDenied;
  }
  if (m.contains('policy_period_cap_exceeded')) {
    return VarnirErrorCode.policyPeriodCapExceeded;
  }
  if (m.contains('policy_cosign_required')) {
    return VarnirErrorCode.policyCosignRequired;
  }

  if (m.contains('off-ledger key')) return VarnirErrorCode.notOwner;

  if (m.contains('scope_denied') ||
      RegExp(r"does not have the '.*' permission").hasMatch(m)) {
    return VarnirErrorCode.scopeDenied;
  }

  // BEFORE the NOT_OWNER block, and that placement is the point: a lapsed
  // authority (1235 "Signature Expired") must not read as "that is not your
  // key" (1220 "Signature Incorrect").
  if (m.contains('signature expired')) return VarnirErrorCode.expired;

  if (m.contains('stake permission') ||
      m.contains('incorrect signing key') ||
      m.contains('afx missing') ||
      m.contains('read-only and cannot') ||
      m.contains('no owner found') ||
      m.contains('no contract authority') ||
      m.contains('no authority to void') ||
      m.contains('repeat override needs the owner key')) {
    return VarnirErrorCode.notOwner;
  }

  if (m.contains('has expired') ||
      m.contains('order expired') ||
      m.contains('proposal expired') ||
      m.contains('expiry could not be read')) {
    return VarnirErrorCode.expired;
  }

  if (m.contains('is not a treasury proposal') ||
      m.contains('not a proposal') ||
      m.contains('proposal mismatched') ||
      RegExp(r'unknown token .* network').hasMatch(m)) {
    return VarnirErrorCode.notFound;
  }

  if (m.contains('is not in the token registry') ||
      m.contains('is missing \$stream') ||
      m.contains('must be a decimal integer') ||
      m.contains('decimal integer string') ||
      m.contains('missing proposal to void') ||
      m.contains('invalid repeat flag') ||
      m.contains('invalid payment ref')) {
    return VarnirErrorCode.validation;
  }

  return VarnirErrorCode.contractRejected;
}

/// A client-side refusal, raised before anything is sent.
VarnirError validationError(String message) =>
    VarnirError(VarnirErrorCode.validation, message);
