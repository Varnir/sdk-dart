part of 'client.dart';

/// Key roles, derived from an authority's stake and label.
abstract final class KeyRole {
  static const String owner = 'owner';
  static const String offledger = 'offledger';
  static const String dual = 'dual';
  static const String verifier = 'verifier';
  static const String readonly = 'readonly';
  static const String proposer = 'proposer';
}

/// One authority attached to this identity, as the ledger stores it.
class LedgerKey {
  const LedgerKey({
    required this.publicKey,
    required this.type,
    required this.stake,
    this.label,
    this.umid,
    required this.role,
    required this.isOwner,
    required this.scopes,
    this.policy,
    this.expire,
    required this.isExpired,
  });

  /// The UNTAGGED on-wire value the ledger holds.
  final String publicKey;
  final String type;

  /// Consensus weight: an owner key is exactly 100, a treasury key
  /// typically 80, a legacy read-only key 9000.
  final int stake;
  final String? label;

  /// The transaction that attached this key, when known.
  final String? umid;

  /// Derived - see [KeyRole].
  final String role;

  /// True only for the stake-100 onboarding key.
  final bool isOwner;

  /// Off-ledger REST permissions.
  final List<String> scopes;

  /// The on-ledger spend policy, verbatim.
  final Map<String, dynamic>? policy;

  /// The authority's own lifetime, or null for one that never expires.
  final String? expire;

  /// FAILS OPEN - an absent or unparseable expire leaves the key usable,
  /// which is the engine's own rule and what actually decides whether it can
  /// sign. The OPPOSITE of [TransferProposal.isExpired].
  final bool isExpired;
}

/// An authority's `expire`: an absolute ISO 8601 instant with an explicit
/// zone - Varnir.Keys' own AUTHORITY_EXPIRE_ISO.
final RegExp _authorityExpireIso = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?(Z|[+-]\d{2}:\d{2})$',
);

/// One asset's spend rule, keyed in [SpendPolicy.rules] by
/// `<network>:<token>`. Raw on-chain-unit strings.
class AssetRule {
  const AssetRule({
    this.perTxMax,
    this.periodCap,
    this.windowMs,
    this.coSignOver,
  });

  /// Raw units; omit for no per-transaction ceiling.
  final String? perTxMax;

  /// Raw units spendable per rolling window; needs [windowMs].
  final String? periodCap;

  /// The rolling window, ms. Required when [periodCap] is set.
  final int? windowMs;

  /// Raw units over which a spend routes to co-sign; "-1" never. THIS is
  /// where a co-sign threshold belongs: raw units only mean something next
  /// to the asset whose decimals they are in.
  final String? coSignOver;

  Json toJson() => {
    'perTxMax': ?perTxMax,
    'periodCap': ?periodCap,
    'windowMs': ?windowMs,
    'coSignOver': ?coSignOver,
  };
}

/// An on-ledger spend policy, written into a key's restrictions. Field
/// order is the signed order.
class SpendPolicy {
  const SpendPolicy({
    this.coSignOver,
    this.rules,
    this.recipients,
    this.assetsAllowlisted,
  });

  /// DEPRECATED, scale-ambiguous: one integer compared against every asset.
  /// Prefer [AssetRule.coSignOver].
  final String? coSignOver;

  /// Per-asset caps, keyed `<network>:<token>` e.g. "TRX-NILE:#native".
  final Map<String, AssetRule>? rules;

  /// Recipient allowlist (identity or address); absent = no restriction.
  final List<String>? recipients;

  /// True: only assets present in [rules] may be moved.
  final bool? assetsAllowlisted;

  Json toJson() => {
    'version': 1,
    'coSignOver': ?coSignOver,
    if (rules != null)
      'rules': {for (final r in rules!.entries) r.key: r.value.toJson()},
    'recipients': ?recipients,
    'assetsAllowlisted': ?assetsAllowlisted,
  };
}

bool _authorityExpired(String? expire) {
  if (expire == null || expire.isEmpty) return false;
  final at = DateTime.tryParse(expire);
  if (at == null) return false;
  return !DateTime.now().isBefore(at);
}

/// A key's role from its label, with stake bands underneath as a fail-safe
/// for authorities attached before labels existed.
///
/// Owner first, on an EXACT stake of 100 and never >=: the contract writes
/// the read-only role at stake 9000.
String _deriveKeyRole(int stake, String? label) {
  if (stake == 100) return KeyRole.owner;
  switch (label) {
    case 'offledger':
      return KeyRole.offledger;
    case 'treasury':
      return KeyRole.dual;
    case 'verifier':
      return KeyRole.verifier;
    case 'read':
      return KeyRole.readonly;
  }
  if (stake >= 9000) return KeyRole.readonly;
  if (stake >= 80) return KeyRole.dual;
  return KeyRole.proposer;
}

/// Whether a key could CONFIRM a treasury proposal: stake >= 80 and not
/// read-only or off-ledger. Keyed off role, because a legacy read-only key
/// carries stake 9000 and the contract refuses it anyway.
bool _hasTreasuryAuthority(LedgerKey? key) =>
    key != null &&
    key.stake >= 80 &&
    key.role != KeyRole.readonly &&
    key.role != KeyRole.offledger;

/// The authority's own hash, else sha256 of its public key - the slot
/// Varnir.Keys writes restrictions under.
String _keyHash(String? hash, String public) => hash != null && hash.isNotEmpty
    ? hash
    : sha256.convert(utf8.encode(public)).toString();

extension VarnirLedgerKeys on VarnirClient {
  /// Attaches an authority to this identity and gives it a [role] - how a
  /// process gets spending powers without being given the identity. Owner
  /// key only: Varnir.Keys refuses a key change signed by anything else.
  ///
  /// - [KeyRole.proposer] (the default): signs, and its sends over the
  ///   identity's threshold are held for a confirming key.
  /// - [KeyRole.verifier] / [KeyRole.dual]: can confirm (dual can also
  ///   raise). Adding one ARMS approval for the whole identity, at
  ///   [approvalThreshold] (default "0", every send) or per asset with
  ///   [approvalThresholdPerAsset] (keyed `<network>.<token>`).
  /// - [KeyRole.readonly]: reads only.
  /// - [KeyRole.offledger]: off-ledger REST [scopes] only, never moves funds.
  ///
  /// [scopes] and [policy] are written to the key's restrictions. [expire]
  /// gives the key a lifetime: an ABSOLUTE ISO 8601 instant with an
  /// explicit zone ("2030-01-01T00:00:00Z"); omitted, the key never expires.
  /// [keyType] may be left out and is inferred; one that disagrees is
  /// refused.
  ///
  /// NOT PINNED: [expire] (requests.json normalises it away) and the
  /// client-side VALIDATION refusals below, which are transcribed from the
  /// reference and tested in client_test.dart.
  Future<String> addKey(
    String publicKey, {
    String role = KeyRole.proposer,
    String? keyType,
    List<String>? scopes,
    SpendPolicy? policy,
    String? approvalThreshold,
    Map<String, String>? approvalThresholdPerAsset,
    String? expire,
  }) async {
    final contract = _requireContract('addKey', keysContract, 'keysContract');
    final wire = onWirePublicKey(publicKey);
    if (keyType != null && keyType.isNotEmpty && keyType != wire.type) {
      throw validationError(
        'addKey: type "$keyType" does not match the key\'s actual type "${wire.type}"',
      );
    }
    if (approvalThreshold != null && approvalThresholdPerAsset != null) {
      throw validationError(
        'addKey: give approvalThreshold or approvalThresholdPerAsset, not both',
      );
    }
    final threshold = approvalThresholdPerAsset != null
        ? Map<String, String>.of(approvalThresholdPerAsset)
        : approvalThreshold;
    // A cap with no window to be a cap OVER is stored verbatim and then
    // never limits anything - refused rather than signed.
    for (final rule in (policy?.rules ?? const <String, AssetRule>{}).entries) {
      if (rule.value.periodCap != null && rule.value.windowMs == null) {
        throw validationError(
          "addKey: policy rule '${rule.key}' sets periodCap without windowMs. "
          'A rolling-window cap needs its window length, or the rule is '
          'stored on-ledger and never limits anything.',
        );
      }
    }
    final add = <String, Object?>{'public': wire.publicKey, 'type': wire.type};
    if (expire != null) {
      await _checkKeyExpire(expire, wire.publicKey);
      add['expire'] = expire;
    }
    final restrictions = scopes != null || policy != null
        ? {
            'version': 1,
            'scopes': ?scopes,
            if (policy != null) 'policy': policy.toJson(),
          }
        : null;
    final Json input;
    switch (role) {
      case KeyRole.offledger:
        if (threshold != null) {
          throw validationError(
            'approvalThreshold applies to a confirming key (verifier or '
            'dual), not an offledger key.',
          );
        }
        input = {
          'add': add,
          'offledger': true,
          'scopes': scopes ?? const <String>[],
          'restrictions': ?restrictions,
        };
      case KeyRole.dual || KeyRole.verifier:
        input = {
          // Always a string: Varnir.Keys gates on truthiness, so a numeric 0
          // would leave the identity ungated.
          'treasury': threshold ?? '0',
          if (role == KeyRole.verifier) 'verifyOnly': true,
          'add': add,
          'restrictions': ?restrictions,
        };
      case KeyRole.readonly:
        input = {'read': true, 'add': add, 'restrictions': ?restrictions};
      case KeyRole.proposer:
        if (threshold != null) {
          throw validationError(
            'approvalThreshold applies to a key that can confirm (verifier '
            'or dual), not a proposer. The threshold is a property of the '
            'identity, set when a confirming key is added.',
          );
        }
        input = {'add': add, 'restrictions': ?restrictions};
      default:
        throw validationError(
          "addKey: unknown role '$role' (offledger, proposer, verifier, "
          'dual or readonly)',
        );
    }
    return _submit({
      r'$contract': contract,
      r'$namespace': namespace,
      r'$i': {
        'owner': {r'$stream': identity, ...input},
      },
      r'$expire': _expire(),
    });
  }

  /// Client-side fail-fast for [addKey]'s `expire`, mirroring Varnir.Keys'
  /// own checkKeyExpire. A convenience, not the enforcement: the contract
  /// re-checks all four refusals.
  Future<void> _checkKeyExpire(String expire, String wirePublicKey) async {
    if (!_authorityExpireIso.hasMatch(expire)) {
      throw validationError(
        "addKey: expire must be an absolute ISO 8601 instant with an explicit "
        "zone, e.g. '2030-01-01T00:00:00Z' - got ${jsonEncode(expire)}. It is "
        "a deadline, not a TTL, and a zone-less value would be read as each "
        "node's own local time.",
      );
    }
    final at = DateTime.tryParse(expire);
    if (at == null) {
      throw validationError(
        "addKey: expire '$expire' is ISO-shaped but not a real date.",
      );
    }
    if (!at.isAfter(DateTime.now())) {
      throw validationError(
        "addKey: expire '$expire' is already in the past. A key that expires "
        'on arrival can never sign anything.',
      );
    }
    if (keys.computeIdentity(wirePublicKey) == identity) {
      throw validationError(
        "addKey: that is this identity's own stake-100 owner key, which "
        'cannot be given an expiry. Re-keying is owner-signed, so once the '
        'owner key lapsed nothing could ever re-key the identity.',
      );
    }
    // At least one authority must keep NO expire at all. A read that fails
    // or comes back empty is not evidence of a lockout: the contract makes
    // the same check against its own read.
    List<LedgerKey> all;
    try {
      all = await listLedgerKeys();
    } catch (_) {
      return;
    }
    if (all.isEmpty) return;
    final surviving = all.where(
      (k) => !samePublicKey(k.publicKey, wirePublicKey),
    );
    if (!surviving.any((k) => k.expire == null)) {
      throw validationError(
        "addKey: this is the only key on '$identity' with no expiry, so "
        'giving it one would leave every authority expiring and lock the '
        'identity out on a timer. At least one key must have no expiry at '
        'all - a far-future date does not count.',
      );
    }
  }

  /// Detaches an authority and its restrictions.
  ///
  /// The owner's own key cannot be removed, and the contract says so by
  /// doing NOTHING rather than rejecting - so without the check below this
  /// would hand back a real umid for a transaction that changed nothing. An
  /// identity IS the hash of its owner key, so recomputing it from the
  /// argument is the precise test.
  Future<String> removeKey(String publicKey) async {
    final contract = _requireContract(
      'removeKey',
      keysContract,
      'keysContract',
    );
    final onWire = onWirePublicKey(publicKey).publicKey;
    if (keys.computeIdentity(onWire) == identity) {
      throw validationError(
        "removeKey: that is this identity's own stake-100 owner key, which "
        'Varnir.Keys will not remove - the transaction would resolve without '
        'changing anything. An identity cannot remove the key that owns it',
      );
    }
    return _submit(
      removeKeyTx(
        identity: identity,
        publicKey: onWire,
        contract: contract,
        namespace: namespace,
        expire: _expire(),
      ),
    );
  }

  /// Changes when a co-signature is required. [threshold] is a string of
  /// smallest units, or "-1" to suspend approval without removing the key.
  Future<String> setApprovalThreshold(String threshold) async {
    final contract = _requireContract(
      'setApprovalThreshold',
      keysContract,
      'keysContract',
    );
    if (threshold.trim().isEmpty) {
      throw validationError(
        'setApprovalThreshold: the threshold is a string of smallest units, '
        'e.g. "1000000", or "-1" to suspend approval',
      );
    }
    return _submit(
      setApprovalThresholdTx(
        identity: identity,
        threshold: threshold,
        contract: contract,
        namespace: namespace,
        expire: _expire(),
      ),
    );
  }

  /// Arms a DIFFERENT co-sign threshold per asset, keyed by a ledger network
  /// code ("TRX-NILE") or `<network>:<token contract address>`. The map's
  /// order is the signed order.
  ///
  /// THIS DOES NOT FAIL CLOSED ON AN OLDER CONTRACT: a Varnir.Keys that
  /// predates per-asset rules ignores them and silently disarms the
  /// threshold. Check what the deployment runs first.
  Future<String> setApprovalThresholdPerAsset(Map<String, String> rules) async {
    final contract = _requireContract(
      'setApprovalThresholdPerAsset',
      keysContract,
      'keysContract',
    );
    if (rules.isEmpty) {
      throw validationError(
        "setApprovalThresholdPerAsset: no rules given. An empty policy is not "
        "'approve nothing' - it writes a threshold object the contract reads as unset",
      );
    }
    for (final rule in rules.entries) {
      if (rule.key.trim().isEmpty || rule.value.trim().isEmpty) {
        throw validationError(
          'setApprovalThresholdPerAsset: every rule needs both an asset and a threshold',
        );
      }
    }
    return _submit(
      setApprovalThresholdTx(
        identity: identity,
        threshold: Map<String, String>.of(rules),
        contract: contract,
        namespace: namespace,
        expire: _expire(),
      ),
    );
  }

  /// Every authority on this identity, the owner key included.
  ///
  /// TWO READS, because the answer lives in two documents: the authorities
  /// on the `:stream` meta doc, the scopes and policy in the state's
  /// `restrictions`, joined on the key hash. The two can be served by
  /// different nodes, so straight after an addKey a key can come back with
  /// no scopes yet - a stale read, not a key attached without its policy.
  Future<List<LedgerKey>> listLedgerKeys() async {
    final meta = await _readStreamMap('$identity:stream');
    if (meta['notFound'] == true ||
        (meta['error'] is String && (meta['error'] as String).isNotEmpty)) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'listLedgerKeys: the authorities for "$identity" could not be read',
      );
    }
    final state = await _readStreamMap(identity);
    if (state['notFound'] == true ||
        (state['error'] is String && (state['error'] as String).isNotEmpty)) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        'listLedgerKeys: the stream state for "$identity" could not be read',
      );
    }
    final restrictions = state['restrictions'] is Map
        ? state['restrictions'] as Map
        : const {};
    final out = <LedgerKey>[];
    final authorities = meta['authorities'];
    if (authorities is! List) return out;
    for (final entry in authorities) {
      if (entry is! Map) continue;
      final public = _string(entry['public']);
      if (public == null || public.isEmpty) continue;
      final stake = entry['stake'] is num ? (entry['stake'] as num).toInt() : 0;
      final label = _string(entry['label']);
      final umid = _string(entry['umid']);
      final expire = _string(entry['expire']);
      final restriction =
          restrictions[_keyHash(_string(entry['hash']), public)];
      final scopes = restriction is Map && restriction['scopes'] is List
          ? (restriction['scopes'] as List).map((s) => '$s').toList()
          : <String>[];
      final policy =
          restriction is Map && restriction['policy'] is Map<String, dynamic>
          ? restriction['policy'] as Map<String, dynamic>
          : null;
      out.add(
        LedgerKey(
          publicKey: public,
          type: _string(entry['type']) ?? 'unknown',
          stake: stake,
          label: label,
          // An umid equal to the public key is a placeholder from before
          // key-change eventing, not a transaction to look up.
          umid: umid != null && umid.isNotEmpty && umid != public ? umid : null,
          role: _deriveKeyRole(stake, label),
          isOwner: stake == 100,
          scopes: scopes,
          policy: policy,
          expire: expire,
          isExpired: _authorityExpired(expire),
        ),
      );
    }
    return out;
  }

  /// This client's own key, hashed as the ledger keys restrictions and
  /// `proposedBy`. MUST be the untagged on-wire key: the ledger hashes that,
  /// so hashing the tagged form silently never matches.
  String _ownKeyHash() => _keyHash(null, onWirePublicKey(publicKey).publicKey);

  /// Refuses before submitting when this key could not act on a proposal -
  /// see [VarnirTransfers.confirmTransfer] for the silent success it stops.
  Future<void> _requireTreasuryAuthority(
    String proposalId,
    String action,
  ) async {
    final onWire = onWirePublicKey(publicKey).publicKey;
    LedgerKey? own;
    for (final key in await listLedgerKeys()) {
      if (samePublicKey(key.publicKey, onWire)) {
        own = key;
        break;
      }
    }
    if (_hasTreasuryAuthority(own)) return;
    final String reason;
    if (own == null) {
      reason = 'is not attached to this identity at all';
    } else if (own.role == KeyRole.readonly || own.role == KeyRole.offledger) {
      reason =
          'has role "${own.role}", which can never act on a treasury proposal regardless of stake';
    } else {
      reason = 'only has stake ${own.stake}';
    }
    throw VarnirError(
      VarnirErrorCode.notOwner,
      'this key cannot $action proposal $proposalId: that needs stake >= 80 '
      'and not a read-only or off-ledger role, and this key $reason',
    );
  }
}
