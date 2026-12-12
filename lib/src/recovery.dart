part of 'client.dart';

// Social recovery with guardian identities (Varnir.Recovery, scheme
// `identity-v1`). Port of the TypeScript SDK's src/recovery.ts and the
// VarnirClient recovery methods; shared vectors `recovery-guardian.json`
// (generate-recovery-guardian.ts), which also pin every input against the live drill
// (Varnir's live testnet recovery drill). The contract,
// Varnir.Recovery, is the source of truth for every
// entry, field and refusal.
//
// Guardians are Varnir identities that sign with their own owner key; a
// recovery is a record stream owned by a brand-new key, bonded by a payer
// identity, approved by `threshold` guardians, then completed after a 48-hour
// wait in which the owner can still cancel. Every request goes straight to the
// ledger nodes and every read comes from them (2 agreeing nodes, never a
// gateway), so recovery keeps working without Varnir's gateways.

/// The only configuration scheme the contract accepts: guardians are Varnir
/// identity ids.
const String recoveryScheme = 'identity-v1';

/// Domain tags of the signed statements, as the contract's DOMAIN_*
/// constants: one entry's statement never reads as another's.
abstract final class RecoveryDomains {
  static const String approve = 'varnir.recovery.approve.v1';
  static const String withdraw = 'varnir.recovery.withdraw.v1';
  static const String acknowledge = 'varnir.recovery.acknowledge.v1';
  static const String bond = 'varnir.recovery.bond.v1';
}

/// At least 3 guardians, at most 10, threshold from 2 to the guardian count
/// minus 1.
const int recoveryMinGuardians = 3;
const int recoveryMaxGuardians = 10;
const int recoveryMinThreshold = 2;

/// A signed approve or withdraw statement's `expiresAt` must be at most this
/// far ahead of the ledger's clock.
const int recoveryStatementWindowMs = 60 * 60 * 1000;

/// What this client signs: 50 minutes, inside the window so node clock skew
/// does not refuse it.
const int recoveryStatementTtlMs = 50 * 60 * 1000;

/// A bond hold lasts this long; `start` must take it before then.
const int recoveryBondHoldMs = 60 * 60 * 1000;

/// From the threshold being met to `finalAt`: the owner's window to cancel.
const int recoveryWaitMs = 48 * 60 * 60 * 1000;

/// On a completed recovery this share of the bond is added to the recovered
/// account; the rest is burnt.
const int recoveryBondRefundPercent = 90;

/// The bounds the contract puts on the bond amount (credits; 1 credit =
/// US$0.01). The amount in force is contract data
/// ([VarnirRecovery.getRecoveryBond]).
const int recoveryBondMinCredits = 10000;
const int recoveryBondMaxCredits = 100000;

/// The clock the recovery statements and `$expire` read (ms since the epoch).
/// Mutable so a test can pin it; not exported.
int Function() recoveryNowMs = () => DateTime.now().millisecondsSinceEpoch;

final RegExp _recoveryIdPattern = RegExp(r'^[0-9a-f]{64}$');

String _recoveryIso(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

bool _isWholeNumber(Object? v) =>
    v is int || (v is double && v.isFinite && v == v.truncateToDouble());

/// sha256 hex of a UTF-8 string, as the contract's `this.sha256`.
String recoverySha256(String s) => sha256.convert(utf8.encode(s)).toString();

/// What a guardian signs for the carried keys: sha256 of the JSON of the
/// list, sorted (by UTF-16 code unit, as JavaScript sorts).
String recoveryCarryKeysHash(List<String> carryKeys) =>
    recoverySha256(al.canonicalJson([...carryKeys]..sort()));

String _requireRecoveryId(String value, String what) {
  if (!_recoveryIdPattern.hasMatch(value)) {
    throw validationError(
      '$what must be a Varnir identity or stream id (64 lower-case hex).',
    );
  }
  return value;
}

/// The guardian set the contract accepts, checked before anything is signed:
/// 3 to 10 distinct identity ids, none the owner's own, and a threshold from
/// 2 to the count minus 1. The contract checks all of this again, and that
/// each guardian is an existing, eligible identity.
List<String> _guardianSet(
  String method,
  String owner,
  List<String> guardians,
  int threshold,
) {
  if (guardians.length < recoveryMinGuardians ||
      guardians.length > recoveryMaxGuardians) {
    throw validationError(
      '$method needs $recoveryMinGuardians to $recoveryMaxGuardians guardians.',
    );
  }
  for (var i = 0; i < guardians.length; i++) {
    final g = guardians[i];
    _requireRecoveryId(g, '$method: each guardian');
    if (guardians.indexOf(g) != i) {
      throw validationError('$method: guardian $g is listed twice.');
    }
    if (g == owner) {
      throw validationError('$method: an identity cannot be its own guardian.');
    }
  }
  if (threshold < recoveryMinThreshold || threshold > guardians.length - 1) {
    throw validationError(
      '$method: the threshold must be a whole number from '
      '$recoveryMinThreshold to ${guardians.length - 1} (the guardian count '
      'minus 1).',
    );
  }
  return [...guardians];
}

/// The payer and the identity being recovered: both identity ids, and never
/// the same one (the contract refuses it too).
void _requirePayerAndTarget(String method, String payer, String target) {
  _requireRecoveryId(target, '$method: the identity being recovered');
  _requireRecoveryId(payer, '$method: the payer');
  if (payer == target) {
    throw validationError(
      '$method: the payer must be a different identity from the one being '
      'recovered.',
    );
  }
}

/// One entry's `$i` and `$o`.
typedef RecoveryIo = ({Json i, Json o});

/// `setup`, signed by the owner's single stake-100 key.
Json recoverySetupInput(
  String owner, {
  required List<String> guardians,
  required int threshold,
}) {
  final set = _guardianSet('setupRecovery', owner, guardians, threshold);
  return {
    'owner': {
      r'$stream': owner,
      'scheme': recoveryScheme,
      'guardians': set,
      'threshold': threshold,
    },
  };
}

/// `update`, signed by the owner: a new guardian set (applied after 48
/// hours), or [revert] to drop a staged one.
Json recoveryUpdateInput(
  String owner, {
  List<String>? guardians,
  int? threshold,
  bool revert = false,
}) {
  if (revert) {
    if (guardians != null || threshold != null) {
      throw validationError(
        'updateRecovery: a revert carries only {revert: true}.',
      );
    }
    return {
      'owner': {r'$stream': owner, 'revert': true},
    };
  }
  if (guardians == null || threshold == null) {
    throw validationError(
      'updateRecovery needs guardians and threshold, or revert: true.',
    );
  }
  final set = _guardianSet('updateRecovery', owner, guardians, threshold);
  return {
    'owner': {
      r'$stream': owner,
      'scheme': recoveryScheme,
      'guardians': set,
      'threshold': threshold,
    },
  };
}

/// `disable`, signed by the owner: turns recovery off after 48 hours.
Json recoveryDisableInput(String owner) => {
  'owner': {r'$stream': owner},
};

/// `acknowledge`, signed by the guardian: bound to the owner's config
/// version and the umid of the setup or update that made it.
RecoveryIo recoveryAcknowledgeInput(
  String guardian,
  String owner,
  int configVersion,
  String setupUmid,
) => (
  i: {
    'guardian': {
      r'$stream': guardian,
      'domain': RecoveryDomains.acknowledge,
      'owner': owner,
      'configVersion': configVersion,
      'setupUmid': setupUmid,
    },
  },
  o: {
    'owner': {r'$stream': owner},
  },
);

/// `bond`, signed by the payer: holds [credits] (the bond in force) for a
/// recovery of [target] by the key whose on-wire public key is
/// [newPublicKey] (the hold is bound to its sha256). `notAfter` is 55
/// minutes from [now], inside the contract's 1-hour limit.
Json recoveryBondInput(
  String payer,
  String newPublicKey,
  String target,
  int credits,
  int now,
) {
  _requirePayerAndTarget('bondRecovery', payer, target);
  if (credits < recoveryBondMinCredits || credits > recoveryBondMaxCredits) {
    throw validationError(
      'bondRecovery: the bond must be a whole number of credits from '
      '$recoveryBondMinCredits to $recoveryBondMaxCredits; got $credits.',
    );
  }
  if (newPublicKey.isEmpty) {
    throw validationError("bondRecovery: give the recovery's new public key.");
  }
  return {
    'payer': {
      r'$stream': payer,
      'domain': RecoveryDomains.bond,
      'keyHash': recoverySha256(newPublicKey),
      'target': target,
      'credits': credits,
      'notAfter': now + recoveryBondHoldMs - 5 * 60 * 1000,
    },
  };
}

/// `releaseBond`, signed by the payer: gives an untaken bond hold back.
Json recoveryReleaseBondInput(String payer) => {
  'payer': {r'$stream': payer},
};

/// `start`, self-signed by the new key (`$selfsign`, signature under `otk`),
/// naming the payer whose hold it takes.
RecoveryIo recoveryStartInput(
  String newPublicKey,
  String type,
  String target,
  String payer, [
  List<String> carryKeys = const [],
]) {
  _requirePayerAndTarget('startRecovery', payer, target);
  return (
    i: {
      'otk': {
        'publicKey': newPublicKey,
        'type': type,
        'target': target,
        'carryKeys': [...carryKeys],
      },
    },
    o: {
      'target': {r'$stream': target},
      'payer': {r'$stream': payer},
    },
  );
}

/// `approve`, signed by the guardian: the statement, and `body`, the hash
/// the contract stores for this approval and a later withdraw must name.
/// [newPublicKey] is the record's `newKey.public`, [carryKeys] its
/// `carryKeys`, [epoch] the guardian's withdraw count on the record
/// ([recoveryEpochOf]); the statement expires [recoveryStatementTtlMs] after
/// [now].
({Json i, Json o, String body}) recoveryApproveInput({
  required String guardian,
  required String record,
  required String newPublicKey,
  required String target,
  List<String> carryKeys = const [],
  required int epoch,
  required int now,
}) {
  final newKey = recoverySha256(newPublicKey);
  final carry = recoveryCarryKeysHash(carryKeys);
  final expiresAt = _recoveryIso(now + recoveryStatementTtlMs);
  final statement = <String, Object?>{
    r'$stream': guardian,
    'domain': RecoveryDomains.approve,
    'record': record,
    'newKey': newKey,
    'target': target,
    'carryKeys': carry,
    'epoch': epoch,
    'expiresAt': expiresAt,
  };
  final body = recoverySha256(
    al.canonicalJson([
      guardian,
      RecoveryDomains.approve,
      record,
      newKey,
      target,
      carry,
      epoch,
      expiresAt,
    ]),
  );
  return (
    i: {'guardian': statement},
    o: {
      'record': {r'$stream': record},
      'target': {r'$stream': target},
    },
    body: body,
  );
}

/// `cancel` (the owner's veto), signed by the target's single stake-100 key.
RecoveryIo recoveryCancelInput(String owner, String record) => (
  i: {
    'owner': {r'$stream': owner},
  },
  o: {
    'record': {r'$stream': record},
  },
);

/// `finalize`, signed by the new key on the record stream, once `finalAt`
/// has passed.
RecoveryIo recoveryFinalizeInput(String record, String target) => (
  i: {
    'record': {r'$stream': record},
  },
  o: {
    'target': {r'$stream': target},
  },
);

/// `expire`, signed by the new key on the record stream, once a record still
/// awaiting approvals is past `expiresAt`.
RecoveryIo recoveryExpireInput(String record, String target) => (
  i: {
    'record': {r'$stream': record},
  },
  o: {
    'target': {r'$stream': target},
  },
);

/// One unsigned Varnir.Recovery transaction body, fields in the order the
/// drill sends them. [contract] is `<id>@<version>`.
Json recoveryTxBody(
  String contract,
  String namespace,
  String entry,
  Json i,
  Json? o,
  int expire,
) => {
  r'$namespace': namespace,
  r'$contract': contract,
  r'$entry': entry,
  r'$expire': expire,
  r'$i': i,
  r'$o': ?o,
};

// ---- What the ledger stores -------------------------------------------------

/// The `recovery` block on an identity's state, as stored ([raw]), with
/// typed views of its fields.
class RecoveryConfig {
  const RecoveryConfig(this.raw);

  /// The block as stored.
  final Map<String, dynamic> raw;

  /// `identity-v1` for a configuration of the current contract; absent for
  /// an old emailed-code one or a disabled one.
  String? get scheme => _string(raw['scheme']);

  /// Guardian identity ids.
  List<String>? get guardians => raw['guardians'] is List
      ? (raw['guardians'] as List).cast<String>()
      : null;
  int? get threshold => _int(raw['threshold']);
  int? get guardianCount => _int(raw['guardianCount']);
  int? get version => _int(raw['version']);

  /// The umid of the setup or update that made this version: an
  /// acknowledgement names it.
  String? get setupUmid => _string(raw['setupUmid']);

  /// Guardian id to the config version it acknowledged.
  Map<String, dynamic> get acks => raw['acks'] is Map
      ? (raw['acks'] as Map).cast<String, dynamic>()
      : const {};

  /// A change staged by updateRecovery or disableRecovery
  /// (`{guardians?, threshold?, guardianCount?, disable?, effectiveAt, umid?}`),
  /// applied once `effectiveAt` passes (frozen while a recovery is active).
  Map<String, dynamic>? get pending => raw['pending'] is Map
      ? (raw['pending'] as Map).cast<String, dynamic>()
      : null;

  /// The open recovery record's id.
  String? get active => _string(raw['active']);

  /// True while a recovery has met its threshold and is in its 48-hour wait.
  bool get frozen => raw['frozen'] == true;
  String? get lastClosedAt => _string(raw['lastClosedAt']);

  /// Set only on an old emailed-code configuration, which the contract no
  /// longer accepts.
  bool get enabled => raw['enabled'] == true;

  Map<String, dynamic> toJson() => raw;
}

/// One guardian's approval on a record.
class RecoveryApproval {
  const RecoveryApproval(this.raw);
  final Map<String, dynamic> raw;
  String? get at => _string(raw['at']);
  String? get umid => _string(raw['umid']);

  /// The hash of the key that signed it.
  String? get key => _string(raw['key']);

  /// What a withdraw must name.
  String? get body => _string(raw['body']);
  String? get expiresAt => _string(raw['expiresAt']);
  Map<String, dynamic> toJson() => raw;
}

/// A recovery record: the stream startRecovery creates, owned by the new key.
/// [raw] is its state as stored (without `_id`/`_rev`).
class RecoveryRecord {
  const RecoveryRecord(this.id, this.raw);

  /// The record's stream id.
  final String id;

  /// The record as stored, without `_id` and `_rev`.
  final Map<String, dynamic> raw;

  String get scheme => raw['scheme'] as String;

  /// The identity being recovered.
  String get target => raw['target'] as String;

  /// The new key, as stored: `{public, type}`.
  ({String? public, String? type}) get newKey {
    final k = raw['newKey'];
    return k is Map
        ? (public: _string(k['public']), type: _string(k['type']))
        : (public: null, type: null);
  }

  String? get newIdentity => _string(raw['newIdentity']);
  List<String> get carryKeys => raw['carryKeys'] is List
      ? (raw['carryKeys'] as List).whereType<String>().toList()
      : const [];

  /// awaiting-approvals, waiting, completed, cancelled or expired.
  String? get status => _string(raw['status']);
  String? get startedAt => _string(raw['startedAt']);
  String? get expiresAt => _string(raw['expiresAt']);
  String? get thresholdMetAt => _string(raw['thresholdMetAt']);

  /// When the 48-hour wait ends and finalizeRecovery may run.
  String? get finalAt => _string(raw['finalAt']);
  List<String> get guardians =>
      (raw['guardians'] as List).whereType<String>().toList();
  int? get threshold => _int(raw['threshold']);
  int? get guardianCount => _int(raw['guardianCount']);
  int? get configVersion => _int(raw['configVersion']);

  /// Guardian id to its approval.
  Map<String, RecoveryApproval> get approvals => {
    if (raw['approvals'] is Map)
      for (final e in (raw['approvals'] as Map).entries)
        if (e.key is String && e.value is Map)
          e.key as String: RecoveryApproval(
            (e.value as Map).cast<String, dynamic>(),
          ),
  };

  /// Guardian id to its withdraw count: the epoch its next approval must
  /// name.
  Map<String, dynamic> get withdrawals => raw['withdrawals'] is Map
      ? (raw['withdrawals'] as Map).cast<String, dynamic>()
      : const {};

  /// `{payer, credits, keyHash, holdUmid, takenAt, outcome?, burnt?,
  /// refunded?}`.
  Map<String, dynamic>? get bond =>
      raw['bond'] is Map ? (raw['bond'] as Map).cast<String, dynamic>() : null;
  String? get closedAt => _string(raw['closedAt']);
  String? get closedReason => _string(raw['closedReason']);

  /// The reference's shape: `{...record, id}`.
  Map<String, dynamic> toJson() => {...raw, 'id': id};
}

int? _int(Object? v) => _isWholeNumber(v) ? (v as num).toInt() : null;

/// Whether [config] is a guardian configuration the current contract accepts.
bool isRecoveryConfigured(RecoveryConfig? config) =>
    config != null &&
    config.raw['scheme'] == recoveryScheme &&
    config.raw['guardians'] is List;

bool _truthy(Object? v) =>
    v != null &&
    v != false &&
    v != '' &&
    !(v is num && (v == 0 || (v is double && v.isNaN)));

/// The configuration in force at [now] (ms), as the contract's `effective()`
/// reads it: a staged change whose `effectiveAt` has passed is applied
/// (unless a recovery is active), starting a new version with no
/// acknowledgements. An acknowledgement must name this version and its
/// `setupUmid`, even before the next owner transaction writes it.
RecoveryConfig? effectiveRecoveryConfig(RecoveryConfig? config, int now) {
  if (config == null) return null;
  final raw = config.raw;
  if (!isRecoveryConfigured(config) ||
      !_truthy(raw['pending']) ||
      _truthy(raw['active'])) {
    return config;
  }
  final pending = raw['pending'] is Map
      ? (raw['pending'] as Map).cast<String, dynamic>()
      : const <String, dynamic>{};
  final effectiveAt = pending['effectiveAt'] is String
      ? DateTime.tryParse(pending['effectiveAt'] as String)
      : null;
  // JavaScript's `now < NaN` is false: an unreadable effectiveAt applies.
  if (effectiveAt != null && now < effectiveAt.millisecondsSinceEpoch) {
    return config;
  }
  final version = raw['version'];
  final base = <String, dynamic>{
    'version': (_truthy(version) && version is num ? version : 0) + 1,
    if (_truthy(raw['lastClosedAt'])) 'lastClosedAt': raw['lastClosedAt'],
  };
  if (pending['disable'] == true) return RecoveryConfig(base);
  if (pending['guardians'] is! List || !_isWholeNumber(pending['threshold'])) {
    return RecoveryConfig({...raw}..remove('pending'));
  }
  final guardians = [...(pending['guardians'] as List)];
  return RecoveryConfig({
    ...base,
    'scheme': recoveryScheme,
    'guardians': guardians,
    'threshold': pending['threshold'],
    'guardianCount': guardians.length,
    if (pending.containsKey('umid')) 'setupUmid': pending['umid'],
    'acks': <String, dynamic>{},
  });
}

/// Guardians that acknowledged the configuration's current version. A wallet
/// shows the identity as protected only once at least `threshold` of them
/// have: acknowledging is not required for approvals to count, but it shows
/// the guardian's key works and that it agreed.
List<String> acknowledgedGuardians(RecoveryConfig? config) {
  if (!isRecoveryConfigured(config)) return const [];
  final acks = config!.raw['acks'] is Map
      ? config.raw['acks'] as Map
      : const {};
  final version = config.raw['version'];
  return [
    for (final g in config.raw['guardians'] as List)
      if (g is String && acks.containsKey(g) && acks[g] == version) g,
  ];
}

/// Whether at least `threshold` guardians acknowledged the current version
/// (see [acknowledgedGuardians]).
bool isRecoveryProtected(RecoveryConfig? config) {
  if (!isRecoveryConfigured(config)) return false;
  final threshold = config!.raw['threshold'];
  return threshold is num && acknowledgedGuardians(config).length >= threshold;
}

/// The epoch a guardian's next approval must name: its withdraw count on the
/// record (`withdrawals[guardian]`), absent or malformed = 0.
int recoveryEpochOf(Map<String, dynamic>? record, String guardian) {
  final withdrawals = record?['withdrawals'];
  final n = withdrawals is Map ? withdrawals[guardian] : null;
  return _isWholeNumber(n) && (n as num) > 0 ? n.toInt() : 0;
}

/// How a bond of [credits] is split when the recovery completes: `refund` is
/// added to the recovered account, `burnt` is destroyed.
({int refund, int burnt}) recoveryBondSplit(int credits) {
  final refund = (credits * recoveryBondRefundPercent / 100).floor();
  return (refund: refund, burnt: credits - refund);
}

// ---- The contract's refusals, in plain words --------------------------------

/// One kind of Varnir.Recovery refusal: the contract texts that identify it
/// (substrings of the refusal) and the reason to show a person.
typedef RecoveryRefusalKind = ({
  String kind,
  List<String> match,
  String reason,
});

/// Every kind, in the order [recoveryRefusal] tries them (the reference's
/// RECOVERY_REFUSALS, verbatim; recovery-guardian.json pins it).
const List<RecoveryRefusalKind> recoveryRefusals = [
  (
    kind: 'alreadySetUp',
    match: ['Recovery setup - already set up'],
    reason:
        'Recovery is already set up on this identity. Change the guardians with an update instead.',
  ),
  (
    kind: 'notSetUp',
    match: ['recovery is not set up'],
    reason: 'Recovery is not set up on this identity.',
  ),
  (
    kind: 'emailedCodeConfig',
    match: ['emailed-code guardians are no longer supported'],
    reason:
        'This identity still has the old email guardians, which no longer work. The owner must set up guardian identities.',
  ),
  (
    kind: 'emailRefused',
    match: ['email fields are refused'],
    reason:
        'Guardians are Varnir identities. An email address is never accepted.',
  ),
  (
    kind: 'invalidGuardianSet',
    match: [
      'Recovery setup - between',
      'Recovery setup - each guardian',
      'Recovery setup - duplicate guardian',
      'Recovery setup - the owner cannot guard itself',
      'Recovery setup - threshold must be',
      'Recovery setup - scheme must be',
      'Recovery setup - unknown field',
    ],
    reason:
        'Choose 3 to 10 different guardian identities, not your own, and a threshold from 2 to the number of guardians minus 1.',
  ),
  (
    kind: 'guardianNotEligible',
    match: ['Recovery - guardian '],
    reason:
        'One of the guardians cannot act as a guardian (not an ordinary identity with one owner key, recovered, frozen or a Varnir service). Choose another.',
  ),
  (
    kind: 'guardianKey',
    match: ['a guardian signs with its single stake-100 owner key alone'],
    reason:
        "A guardian must sign with its own owner key. Agent, scoped and co-sign keys can't.",
  ),
  (
    kind: 'ownerKey',
    match: [
      "Recovery cancel - requires the identity's single live stake-100 owner key",
      "Recovery - requires the identity's stake-100 owner key",
    ],
    reason: "Only the identity's owner key can do this.",
  ),
  (
    kind: 'recoveryActive',
    match: [
      'a recovery is already active on this identity',
      'refused while a recovery is active',
    ],
    reason: 'A recovery is already in progress on this identity.',
  ),
  (
    kind: 'cooldown',
    match: ['cooldown: wait 24h'],
    reason:
        'A recovery closed less than 24 hours ago. Try again after the 24-hour cooldown.',
  ),
  (
    kind: 'frozen',
    match: ['Identity frozen - a social recovery is in its 48h waiting period'],
    reason: 'This identity is frozen while a recovery is in its 48-hour wait.',
  ),
  (
    kind: 'configChanged',
    match: [
      'Recovery acknowledge - the configuration is now version',
      'Recovery acknowledge - setupUmid does not name',
    ],
    reason:
        "The owner's guardian list has changed. Read it again and acknowledge the current version.",
  ),
  (
    kind: 'alreadyAcknowledged',
    match: ['already acknowledged at this version'],
    reason: 'You have already acknowledged this guardian list.',
  ),
  (
    kind: 'notGuardian',
    match: [
      'Recovery approve - not a guardian of this recovery',
      'Recovery acknowledge - not a guardian of this identity',
    ],
    reason: 'This identity is not one of the guardians.',
  ),
  (
    kind: 'noBondConfigured',
    match: [
      'Recovery bond - no bond amount is configured',
      'Recovery start - recovery is not configured (no bond amount)',
    ],
    reason: 'Recovery is not open on this network yet: no bond amount is set.',
  ),
  (
    kind: 'bondAmountChanged',
    match: [
      'Recovery bond - the bond in force is',
      "Recovery start - the payer's bond is not the",
    ],
    reason:
        'The bond amount has changed. Read it again; release the old hold if there is one, then bond again.',
  ),
  (
    kind: 'bondRequestExpired',
    match: [
      'Recovery bond - the signed request has expired',
      'Recovery bond - notAfter is too far ahead',
    ],
    reason:
        'The bond request expired before it reached the ledger. Sign it again.',
  ),
  (
    kind: 'bondHoldOpen',
    match: ['a bond hold is already open'],
    reason:
        'The payer already holds a bond. Release it before holding another.',
  ),
  (
    kind: 'bondKeyUsed',
    match: ['a recovery already took a bond for that key'],
    reason: 'A recovery already used a bond for this key. Make a fresh key.',
  ),
  (
    kind: 'noBondHold',
    match: [
      'the payer holds no recovery bond',
      'Recovery releaseBond - no bond hold is open',
    ],
    reason:
        'The payer holds no bond. The payer must hold the bond before the recovery starts.',
  ),
  (
    kind: 'bondMismatch',
    match: [
      "the payer's bond is bound to another key",
      "the payer's bond is bound to another target",
    ],
    reason:
        "The payer's bond is for another key or another identity. Release it and bond again.",
  ),
  (
    kind: 'bondHoldExpired',
    match: ["the payer's bond hold has expired"],
    reason:
        "The payer's bond hold has expired (it lasts one hour). Release it and bond again.",
  ),
  (
    kind: 'payerIsTarget',
    match: ['the payer cannot be the identity being recovered'],
    reason:
        'The payer must be a different identity from the one being recovered.',
  ),
  (
    kind: 'memberPayer',
    match: [
      'the payer belongs to a tenancy; only a hub identity can pay a recovery bond',
    ],
    reason:
        'The payer belongs to a tenancy. Only a Varnir identity outside a tenancy can pay a recovery bond.',
  ),
  (
    kind: 'notEnoughCredits',
    match: ['Credits - not enough credits'],
    reason: 'The payer does not have enough credits for the bond.',
  ),
  (
    kind: 'keyHasIdentity',
    match: ['that key already has an identity'],
    reason:
        'This key already has an identity. Make a fresh key for the recovery and never onboard it.',
  ),
  (
    kind: 'carryKeys',
    match: ['Recovery start - carryKeys'],
    reason:
        "The keys to carry over are not valid: name only the identity's own non-owner keys, including every co-sign key and the treasury key.",
  ),
  (
    kind: 'statementExpired',
    match: [
      'the signed statement has expired',
      'expiresAt is more than 1 hour ahead',
      'expiresAt must be an ISO time',
    ],
    reason:
        'The signed statement expired before it reached the ledger. Sign it again.',
  ),
  (
    kind: 'alreadyApproved',
    match: ['Recovery approve - this guardian already approved'],
    reason: 'This guardian has already approved this recovery.',
  ),
  (
    kind: 'sameSigningKey',
    match: ['that signing key already approved for another guardian'],
    reason:
        'The same key already approved as another guardian. Each guardian must use its own key.',
  ),
  (
    kind: 'oldEpoch',
    match: ['Recovery approve - the statement names epoch'],
    reason:
        'This approval was signed before the guardian withdrew. Sign a new approval.',
  ),
  (
    kind: 'statementMismatch',
    match: [
      'the statement names another record',
      'the statement or \$o.target names another target',
      'the statement names another new key',
      'the statement names other carried keys',
      'the statement names another approval',
      '\$o.owner is not the identity named in the statement',
    ],
    reason:
        'The signed statement does not match the recovery on the ledger. Read the recovery again and sign afresh.',
  ),
  (
    kind: 'notAwaiting',
    match: [
      "the threshold is met; only the owner's cancel can stop this recovery now",
    ],
    reason:
        'Enough guardians have approved. Only the owner can stop this recovery now.',
  ),
  (
    kind: 'noApproval',
    match: ['this guardian has no approval to withdraw'],
    reason: 'This guardian has no approval to withdraw.',
  ),
  (
    kind: 'sessionExpired',
    match: ['session expired; submit an expire transaction'],
    reason:
        'This recovery has passed its 7 days and can only be closed as expired.',
  ),
  (
    kind: 'notExpired',
    match: ['Recovery expire - not expired'],
    reason: 'This recovery has not expired yet.',
  ),
  (
    kind: 'notWaiting',
    match: ['Recovery finalize - record is not waiting'],
    reason:
        'This recovery is not in its waiting period, so it cannot be completed.',
  ),
  (
    kind: 'finalAtNotReached',
    match: ['Recovery finalize - finalAt has not been reached'],
    reason: 'The 48-hour wait has not ended yet.',
  ),
  (
    kind: 'recordNotOpen',
    match: [
      'record is not open',
      'is not a guardian-key recovery record',
      "Recovery - not this identity's active recovery",
    ],
    reason:
        'This recovery is closed or is not the active recovery of that identity.',
  ),
  (
    kind: 'removedEntry',
    match: ['was removed with the emailed codes'],
    reason:
        'Emailed recovery codes are gone. Guardians approve with their own Varnir keys.',
  ),
];

/// A Varnir.Recovery refusal in plain words.
class RecoveryRefusal {
  const RecoveryRefusal(this.kind, this.reason, this.message);

  /// A [recoveryRefusals] kind.
  final String kind;

  /// The reason to show a person.
  final String reason;

  /// The refusal as the ledger worded it.
  final String message;

  Map<String, Object?> toJson() => {
    'kind': kind,
    'reason': reason,
    'message': message,
  };
}

/// The plain reason for a Varnir.Recovery refusal, or null when [error] is
/// not one. Takes the error the client threw (a [VarnirError]) or its
/// message. The first matching kind wins, in [recoveryRefusals] order.
RecoveryRefusal? recoveryRefusal(Object? error) {
  final message = error is String
      ? error
      : error is VarnirError
      ? error.message
      : '';
  if (message.isEmpty) return null;
  for (final r in recoveryRefusals) {
    if (r.match.any(message.contains)) {
      return RecoveryRefusal(r.kind, r.reason, message);
    }
  }
  return null;
}

// ---- The client --------------------------------------------------------------

extension VarnirRecovery on VarnirClient {
  /// The Varnir.Recovery contract as a transaction names it, or VALIDATION
  /// naming the option to set.
  String _requireRecoveryContract(String action) {
    final id = recoveryContract;
    if (id == null || id.isEmpty) {
      throw validationError(
        "$action needs the Varnir.Recovery contract id, which this client "
        'was not given. Pass VarnirClientOptions.recoveryContract',
      );
    }
    return VarnirClient.contractRef(id);
  }

  void _requireRecoveryNodes(String action) {
    if (ledgerNodes.isEmpty) {
      throw validationError(
        '$action goes straight to the ledger nodes: pass '
        'VarnirClientOptions.ledgerNodes (the public node URLs, in node '
        'order).',
      );
    }
  }

  /// Posts [envelope] (`{$tx, $sigs}`, or `{$selfsign, $tx, $sigs}`) to the
  /// ledger nodes, serialised as the reference serialises it.
  Future<String> _sendRecoveryEnvelope(String action, Json envelope) async {
    _requireRecoveryNodes(action);
    final String body;
    try {
      body = al.canonicalJson(envelope);
    } on ArgumentError catch (e) {
      throw validationError(
        'The transaction cannot be serialised: ${e.message}',
      );
    }
    final result = await transport.submitBody(body, via: ledgerNodes);
    if (result.umid.isEmpty) {
      throw StateError(
        'The ledger accepted the $action but returned no transaction id to '
        'track it by.',
      );
    }
    return result.umid;
  }

  /// Signs a Varnir.Recovery transaction with this client's key, keyed by
  /// this identity, and sends it to the ledger nodes as `{$tx, $sigs}`.
  Future<String> _sendRecoveryTx(
    String action,
    String entry,
    Json i, [
    Json? o,
  ]) {
    final tx = recoveryTxBody(
      _requireRecoveryContract(action),
      namespace,
      entry,
      i,
      o,
      recoveryNowMs() + expireAfter.inMilliseconds,
    );
    return _sendRecoveryEnvelope(action, {
      r'$tx': tx,
      r'$sigs': {identity: _sign(tx)},
    });
  }

  /// Agreeing ledger nodes a recovery read needs: at least 2, with no
  /// testnet exception, and never the gateway fallback. Only
  /// [VarnirClientOptions.allowSingleNodeRecoveryReads] (a private dev/test
  /// ledger) lowers it to [VarnirClientOptions.nodeReadQuorum].
  ///
  /// It covers the epoch a guardian signs, the record fields it signs, the
  /// owner's config version and setupUmid, the acknowledgements, the active
  /// recovery and the bond in force: one lying node cannot set any of them.
  int get _recoveryQuorum => allowSingleNodeRecoveryReads
      ? nodeReadQuorum
      : (nodeReadQuorum < 2 ? 2 : nodeReadQuorum);

  /// One stream's state from [_recoveryQuorum] agreeing ledger nodes, or
  /// null when they agree it does not exist. A read that failed or on which
  /// the nodes disagree is a retryable NODE_UNREACHABLE (nothing has been
  /// signed or sent); too few nodes configured is VALIDATION.
  Future<Map<String, dynamic>?> _readRecoveryStream(
    String action,
    String id,
  ) async {
    final need = _recoveryQuorum;
    final have = ledgerNodes.length;
    if (have < need) {
      throw validationError(
        '$action: give at least $need ledger nodes (recovery reads need '
        '$need agreeing nodes; allowSingleNodeRecoveryReads: true is only for '
        'a private dev/test ledger). Got $have.',
      );
    }
    final Map<String, NodeReadResult> reads;
    try {
      reads = await readStreamsFromNodes(
        transport.httpClient,
        ledgerNodes,
        [id],
        quorum: need,
        timeout: nodeReadTimeout,
      );
    } on ArgumentError catch (e) {
      throw validationError('$action: ${e.message}');
    }
    final r = reads[id]!;
    if (r.ok) return r.doc;
    throw VarnirError(
      VarnirErrorCode.nodeUnreachable,
      '$action could not read $id from $need agreeing ledger nodes, so '
      'nothing was sent: ${r.reason}',
    );
  }

  /// A recovery record of the current contract, or null for anything else
  /// (a missing stream, an emailed-code record, no target).
  static RecoveryRecord? _asRecoveryRecord(
    String id,
    Map<String, dynamic>? doc,
  ) {
    if (doc == null ||
        doc['scheme'] != recoveryScheme ||
        doc['target'] is! String ||
        (doc['target'] as String).isEmpty ||
        doc['guardians'] is! List) {
      return null;
    }
    return RecoveryRecord(
      id,
      Map.of(doc)
        ..remove('_id')
        ..remove('_rev'),
    );
  }

  /// The record [action] acts on, read from the ledger nodes: NOT_FOUND when
  /// it is not one, NODE_UNREACHABLE when the read failed.
  Future<RecoveryRecord> _requireRecoveryRecord(
    String action,
    String recordId,
  ) async {
    final record = _asRecoveryRecord(
      recordId,
      await _readRecoveryStream(action, recordId),
    );
    if (record == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$action: $recordId is not a guardian-key recovery record on the '
        'ledger.',
      );
    }
    return record;
  }

  /// Turns social recovery on for this identity, at once: 3 to 10 guardian
  /// identity ids and a threshold from 2 to the guardian count minus 1.
  /// Signed with this identity's owner key. Refused by the contract when
  /// recovery is already set up (use [updateRecovery]) or a recovery is
  /// active. Each guardian should then acknowledge ([acknowledgeGuardian]);
  /// a wallet shows the identity as protected only once `threshold` of them
  /// have ([isRecoveryProtected]).
  Future<String> setupRecovery({
    required List<String> guardians,
    required int threshold,
  }) async => _sendRecoveryTx(
    'setupRecovery',
    'setup',
    recoverySetupInput(identity, guardians: guardians, threshold: threshold),
  );

  /// Stages a new guardian set, applied 48 hours later
  /// ([RecoveryConfig.pending]), or with [revert] drops a staged change. The
  /// new version needs fresh acknowledgements. Refused while a recovery is
  /// active; a recovery already started keeps the guardians it started with.
  Future<String> updateRecovery({
    List<String>? guardians,
    int? threshold,
    bool revert = false,
  }) async => _sendRecoveryTx(
    'updateRecovery',
    'update',
    recoveryUpdateInput(
      identity,
      guardians: guardians,
      threshold: threshold,
      revert: revert,
    ),
  );

  /// Stages turning recovery off, applied 48 hours later. Refused while a
  /// recovery is active.
  Future<String> disableRecovery() async => _sendRecoveryTx(
    'disableRecovery',
    'disable',
    recoveryDisableInput(identity),
  );

  /// The owner's veto: cancels this identity's active recovery at any point
  /// while it is open, during the 48-hour wait too. The bond is burnt. Needs
  /// this identity's single live owner key.
  Future<String> cancelRecovery(String recordId) async {
    final c = recoveryCancelInput(identity, recordId);
    return _sendRecoveryTx('cancelRecovery', 'cancel', c.i, c.o);
  }

  /// As a guardian of [owner]: "I agree to guard this identity at its
  /// current guardian list". Reads the owner's configuration in force from
  /// the ledger nodes and signs its version and the umid of the setup or
  /// update that made it. [expected] is the version a person was shown: a
  /// list that changed since is refused (VALIDATION) rather than
  /// acknowledged unseen. NOT_FOUND when [owner] has no guardian
  /// configuration, VALIDATION when this identity is not one of its
  /// guardians.
  Future<String> acknowledgeGuardian(
    String owner, {
    ({int version, String setupUmid})? expected,
  }) async {
    final doc = await _readRecoveryStream('acknowledgeGuardian', owner);
    final block = doc?['recovery'];
    final config = effectiveRecoveryConfig(
      block is Map ? RecoveryConfig(block.cast<String, dynamic>()) : null,
      recoveryNowMs(),
    );
    final version = config?.raw['version'];
    final setupUmid = config?.raw['setupUmid'];
    if (!isRecoveryConfigured(config) ||
        setupUmid is! String ||
        !_isWholeNumber(version)) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'acknowledgeGuardian: $owner has no guardian configuration on the '
        'ledger.',
      );
    }
    final v = (version as num).toInt();
    if (!(config!.raw['guardians'] as List).contains(identity)) {
      throw validationError(
        'acknowledgeGuardian: $identity is not a guardian of $owner.',
      );
    }
    if (expected != null &&
        (expected.version != v || expected.setupUmid != setupUmid)) {
      throw validationError(
        "acknowledgeGuardian: $owner's guardian list changed since it was "
        'shown (now version $v); nothing was sent. Review it again.',
      );
    }
    final a = recoveryAcknowledgeInput(identity, owner, v, setupUmid);
    return _sendRecoveryTx('acknowledgeGuardian', 'acknowledge', a.i, a.o);
  }

  /// The bond in force (credits) from Varnir.Recovery's contract data, read
  /// from every configured ledger node: the answer MORE THAN HALF of them
  /// give (an amount, or "none set"). null means more than half agree no
  /// amount is set (recovery not open on this network). When no answer has
  /// that majority it throws a retryable NODE_UNREACHABLE; one node's answer
  /// is never enough on its own.
  Future<int?> getRecoveryBond() async {
    _requireRecoveryContract('getRecoveryBond');
    final dataId = '$recoveryContract:data';
    final replies = await askEachNode(
      transport.httpClient,
      ledgerNodes,
      jsonEncode({
        r'$streams': [dataId],
      }),
      timeout: nodeReadTimeout,
    );
    final votes = <int?, int>{};
    for (final reply in replies) {
      if (reply is! List) continue;
      Object? n;
      for (final d in reply) {
        if (d is Map && d['_id'] == dataId) {
          final data = d['data'];
          n = data is Map ? data['bondCredits'] : null;
          break;
        }
      }
      final answer = _isWholeNumber(n) ? (n as num).toInt() : null;
      votes[answer] = (votes[answer] ?? 0) + 1;
    }
    for (final e in votes.entries) {
      if (e.value * 2 > ledgerNodes.length) return e.key;
    }
    throw VarnirError(
      VarnirErrorCode.nodeUnreachable,
      'getRecoveryBond: no answer from more than half of the '
      '${ledgerNodes.length} ledger nodes '
      '(${jsonEncode([
        for (final e in votes.entries) [e.key, e.value],
      ])}).',
    );
  }

  /// As the PAYER (this identity, a hub identity holding the credits): holds
  /// the bond for a recovery of [target] by the key [newPublicKey] (the
  /// recovery's new public key; the hold is bound to its hash). [credits]
  /// defaults to the bond in force ([getRecoveryBond]). The hold lasts one
  /// hour; startRecovery naming this payer takes it. The whole bond is lost
  /// if the owner cancels or the recovery expires; 90% comes back to the
  /// recovered account if it completes. Needs this identity's single owner
  /// key.
  Future<String> bondRecovery({
    required String newPublicKey,
    required String target,
    int? credits,
  }) async {
    var amount = credits;
    if (amount == null) {
      final inForce = await getRecoveryBond();
      if (inForce == null) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'bondRecovery: no recovery bond amount is set on this network, so '
          'nothing was sent.',
        );
      }
      amount = inForce;
    }
    final wire = onWirePublicKey(newPublicKey).publicKey;
    return _sendRecoveryTx(
      'bondRecovery',
      'bond',
      recoveryBondInput(identity, wire, target, amount, recoveryNowMs()),
    );
  }

  /// As the payer: gives an untaken bond hold back to this identity's
  /// credits.
  Future<String> releaseRecoveryBond() async => _sendRecoveryTx(
    'releaseRecoveryBond',
    'releaseBond',
    recoveryReleaseBondInput(identity),
  );

  /// The `recovery` block on an identity's state, as stored
  /// ([effectiveRecoveryConfig] applies a due staged change), read from 2
  /// agreeing ledger nodes. Defaults to this client's own identity. null
  /// means the nodes agree there is none (or no such identity). A read that
  /// failed or on which the nodes disagree THROWS a retryable
  /// NODE_UNREACHABLE: "could not read" is never reported as "no recovery",
  /// so an owner cannot miss an active recovery.
  Future<RecoveryConfig?> getRecoveryConfig([String? identity]) async {
    final doc = await _readRecoveryStream(
      'getRecoveryConfig',
      identity ?? this.identity,
    );
    final recovery = doc?['recovery'];
    return recovery is Map
        ? RecoveryConfig(recovery.cast<String, dynamic>())
        : null;
  }

  /// As a guardian (this identity): approves recovery [recordId]. Reads the
  /// record from the ledger nodes and signs a statement naming the record,
  /// the hash of its new key, the target, the carried keys and this
  /// guardian's epoch (its withdraw count on the record); the statement
  /// expires 50 minutes after signing. Only approve after checking the new
  /// key's fingerprint with the person by phone or in person. Needs this
  /// identity's single owner key.
  Future<String> approveRecovery(String recordId) async {
    final record = await _requireRecoveryRecord('approveRecovery', recordId);
    if (!record.guardians.contains(identity)) {
      throw validationError(
        'approveRecovery: $identity is not a guardian of recovery $recordId.',
      );
    }
    final newPublicKey = record.newKey.public;
    if (newPublicKey == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'approveRecovery: $recordId is not a guardian-key recovery record on '
        'the ledger.',
      );
    }
    final a = recoveryApproveInput(
      guardian: identity,
      record: recordId,
      newPublicKey: newPublicKey,
      target: record.target,
      carryKeys: record.carryKeys,
      epoch: recoveryEpochOf(record.raw, identity),
      now: recoveryNowMs(),
    );
    return _sendRecoveryTx('approveRecovery', 'approve', a.i, a.o);
  }

  /// Completes the recovery once the 48-hour wait ([RecoveryRecord.finalAt])
  /// has passed: the account moves to the new identity derived from the new
  /// key, which also gets 90% of the bond, and the old identity is
  /// tombstoned. Called on the client [VarnirClient.startRecovery] returned
  /// (or one built with the record id as its identity and the same key).
  /// Work then continues from `newIdentity`, not from this client.
  Future<String> finalizeRecovery() async {
    final record = await _requireOwnRecovery('finalizeRecovery');
    final f = recoveryFinalizeInput(identity, record.target);
    return _sendRecoveryTx('finalizeRecovery', 'finalize', f.i, f.o);
  }

  /// Closes this recovery as expired once its 7-day session has passed
  /// without enough approvals. The bond is burnt. Called on the session
  /// client.
  Future<String> expireRecovery() async {
    final record = await _requireOwnRecovery('expireRecovery');
    final e = recoveryExpireInput(identity, record.target);
    return _sendRecoveryTx('expireRecovery', 'expire', e.i, e.o);
  }

  /// A recovery record from 2 agreeing ledger nodes. null means the nodes
  /// agree [recordId] is not a guardian-key recovery record. A read that
  /// failed or on which the nodes disagree THROWS a retryable
  /// NODE_UNREACHABLE, never null. Defaults to this client's own identity,
  /// the record id for a client built by [VarnirClient.startRecovery].
  Future<RecoveryRecord?> getRecovery([String? recordId]) async {
    final id = recordId ?? identity;
    return _asRecoveryRecord(id, await _readRecoveryStream('getRecovery', id));
  }

  /// The record this session client acts on (finalize, expire): NOT_FOUND
  /// when missing, NODE_UNREACHABLE when the read failed.
  Future<RecoveryRecord> _requireOwnRecovery(String action) async {
    final record = _asRecoveryRecord(
      identity,
      await _readRecoveryStream(action, identity),
    );
    if (record == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'No recovery record found for $identity - was this client built '
        'from startRecovery?',
      );
    }
    return record;
  }
}
