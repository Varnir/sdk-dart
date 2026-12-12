part of 'client.dart';

// The new-recipient withdrawal hold (the new-recipient hold design): the
// holdrelease / holdcancel / holdconfig / holdlearn entries of
// Varnir.CryptoTransfer, signed by this identity - `$i.owner` first, the
// acted-on hold stream on `$o.hold`, `$r` last. The contract is inert until
// its kill switch is on.

/// What [VarnirHolds.speedUpTransfer] did.
typedef SpeedUpResult = ({String umid, bool released, int attemptsLeft});

/// What [VarnirHolds.learnKnownAddresses] did.
typedef LearnResult = ({String umid, List<String> umids, int added});

final RegExp _hex64Id = RegExp(r'^[0-9a-fA-F]{64}$');

/// The most holds a client remembers at once; past it the oldest goes.
const int knownHoldsCap = 1000;

/// The holds a client's own sends reported, by umid.
///
/// Bounded, for a long-running client: an entry goes when
/// [VarnirHolds.waitForTransfer] sees its hold released, when the hold is
/// cancelled or sped up through this client, once it is older than a hold
/// lasts ([holdMs]: the hold has ended by then), and oldest first past
/// [knownHoldsCap]. A cancelled entry is kept until then, so a repeat wait on
/// a hold cancelled elsewhere still rejects at once. Insertion order is age
/// order (a Dart map keeps it). The hold-id -> umid map makes forgetting one
/// a direct lookup.
class KnownHolds {
  final Map<String, ({TransferHold hold, int at})> _byUmid = {};
  final Map<String, String> _umidOfHold = {};

  int get length => _byUmid.length;

  /// How many hold ids map back to a umid (always [length]).
  int get holdIdCount => _umidOfHold.length;

  TransferHold? operator [](String umid) => _byUmid[umid]?.hold;

  bool containsUmid(String umid) => _byUmid.containsKey(umid);

  bool containsHold(String holdId) => _umidOfHold.containsKey(holdId);

  /// Remembers [hold] for [umid] as the newest entry, first evicting (from
  /// the oldest) every entry at least [holdMs] old, then any past the cap.
  void remember(String umid, TransferHold hold, {int? now}) {
    final at = now ?? DateTime.now().millisecondsSinceEpoch;
    while (_byUmid.isNotEmpty) {
      final oldest = _byUmid.entries.first;
      if (at - oldest.value.at < holdMs) break;
      _forgetUmid(oldest.key);
    }
    _forgetUmid(umid); // re-inserted at the end, as the newest
    _byUmid[umid] = (hold: hold, at: at);
    _umidOfHold[hold.id] = umid;
    while (_byUmid.length > knownHoldsCap) {
      _forgetUmid(_byUmid.keys.first);
    }
  }

  void forgetHold(String holdId) {
    final umid = _umidOfHold[holdId];
    if (umid != null) _forgetUmid(umid);
  }

  void _forgetUmid(String umid) {
    final entry = _byUmid.remove(umid);
    if (entry == null) return;
    if (_umidOfHold[entry.hold.id] == umid) _umidOfHold.remove(entry.hold.id);
  }
}

/// [client]'s known holds, for tests (not exported).
KnownHolds knownHoldsOf(VarnirClient client) => client._knownHolds;

extension VarnirHolds on VarnirClient {
  /// A held payment by its hold id ([SendResult.hold]'s `id`), or null when
  /// that stream carries no hold. `state` reads `released` once `until` has
  /// passed, even though the ledger's own record still says held.
  Future<TransferHold?> getTransferHold(String id) async {
    final doc = await _readStreamDoc(id);
    if (doc == null || !_truthyJson(doc['hold'])) return null;
    return parseTransferHold(doc['hold'], id: id, kind: holdKindOfDoc(doc));
  }

  /// Reads a hold for an action on it, refusing a missing or finished one
  /// with a typed error before anything is signed.
  Future<TransferHold> _requireActiveHold(String holdId, String action) async {
    final hold = await getTransferHold(holdId);
    if (hold == null) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        '$holdId is not a held payment on this network.',
      );
    }
    if (hold.state != TransferHoldState.held) {
      throw VarnirError(
        VarnirErrorCode.holdNotActive,
        '$action: hold $holdId is no longer active - it was '
        '${hold.state == TransferHoldState.cancelled ? 'cancelled' : 'released'}.',
      );
    }
    return hold;
  }

  /// Whether this client's key is the identity's OWNER key (stake 100). An
  /// owner key hashes to its identity, which answers without a read;
  /// otherwise the authority list is checked.
  ///
  /// NOT PINNED: the no-read path (the vectors' key does not hash to their
  /// identity, so they only exercise the read).
  Future<bool> _signsWithOwnerKey() async {
    final wire = onWirePublicKey(publicKey).publicKey;
    try {
      if (keys.computeIdentity(wire) == identity.toLowerCase()) return true;
    } catch (_) {
      // Not hashable as a key: fall through to the authority list.
    }
    List<LedgerKey> all;
    try {
      all = await listLedgerKeys();
    } catch (_) {
      all = const [];
    }
    for (final key in all) {
      if (samePublicKey(key.publicKey, wire)) {
        return key.stake == 100;
      }
    }
    return false;
  }

  /// Signs and submits one hold entry against Varnir.CryptoTransfer.
  /// [entryTenant]: the entry writes a tenant's shard (a release naming
  /// `$o.tenant`), so it enters at that tenant family's node like every
  /// tenant write.
  Future<SubmitResult> _submitHoldTx(
    String entry,
    String action,
    Json body, {
    String? entryTenant,
  }) async {
    final contract = _requireContract(
      action,
      transferContract,
      'transferContract',
    );
    final tx = <String, Object?>{
      r'$contract': contract,
      r'$namespace': namespace,
      r'$entry': entry,
      ...body,
      r'$expire': _expire(),
    };
    if (entryTenant == null) return _submitTracked(tx, action);
    final result = await sendToStreamNode(
      transport,
      ledgerNodes,
      _signed(tx),
      tenantEntryLabel(entryTenant),
    );
    if (result.umid.isEmpty) {
      throw StateError(
        'The ledger accepted the $action but returned no transaction id to '
        'track it by.',
      );
    }
    return result;
  }

  /// Releases a held payment now, with the speed-up code from the hold
  /// email. Needs the identity's OWNER key (stake 100) as well as the code -
  /// an agent or treasury key is refused (HOLD_OWNER_KEY_REQUIRED).
  ///
  /// A wrong code is not an error: the ledger counts it, and this resolves
  /// `released: false` with the attempts left. At 0, speed-up is locked
  /// (HOLD_SPEEDUP_LOCKED). A code that is not even the right shape (16
  /// characters, no 0, 1, I, L or O) is refused here with HOLD_CODE_INVALID
  /// and costs no attempt.
  ///
  /// NOT PINNED by requests.json: an l2 hold's stream is read twice (the
  /// active check, then `to` for `$o.recipient`); results.json shows both.
  Future<SpeedUpResult> speedUpTransfer(String holdId, String code) async {
    if (!isPlausibleHoldCode(code)) {
      throw VarnirError(
        VarnirErrorCode.holdCodeInvalid,
        'That is not a speed-up code: it is 16 letters and digits (no 0, 1, '
        'I, L or O), exactly as in the hold email. Nothing was sent, so no '
        'attempt was used.',
      );
    }
    if (!await _signsWithOwnerKey()) {
      throw VarnirError(
        VarnirErrorCode.holdOwnerKeyRequired,
        "Speeding up a held payment needs the identity's owner key (stake "
        '100) as well as the code. This client signs with another key. Wait '
        'for the hold to end, or use the owner key.',
      );
    }
    final hold = await _requireActiveHold(holdId, 'speedUpTransfer');
    if (hold.attemptsLeft <= 0) {
      throw VarnirError(
        VarnirErrorCode.holdSpeedupLocked,
        'Speed-up is locked for hold $holdId after too many wrong codes. It '
        'will be released at ${hold.until}, or can still be cancelled.',
      );
    }
    // A ledger hold credits its recipient on release, so the contract needs
    // that identity as an output - read off the hold stream.
    String? recipient;
    // Decision D3: a hold still holding the payer's tenancy fee (`tenantFee`,
    // state "held") pays it to the payer's shard on release, so the release
    // names that shard as `$o.tenant` and enters at that tenancy family's
    // node (the parent's for a sub-tenancy, read from the shard's copy).
    String? feeShard;
    String? entryTenant;
    if (hold.kind == 'l2') {
      final doc = await _readStreamDoc(holdId);
      final tf = doc?['tenantFee'];
      final hex64 = RegExp(r'^[0-9a-f]{64}$');
      if (tf is Map &&
          tf['state'] == 'held' &&
          tf['shard'] is String &&
          hex64.hasMatch(tf['shard'] as String) &&
          tf['tenantId'] is String &&
          hex64.hasMatch(tf['tenantId'] as String)) {
        feeShard = tf['shard'] as String;
        entryTenant = tf['tenantId'] as String;
        Object? parent;
        try {
          final copy = (await _readStreamDoc(feeShard))?['copy'];
          parent = copy is Map ? copy['parentId'] : null;
        } catch (_) {
          parent = null;
        }
        if (parent is String && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(parent)) {
          entryTenant = parent.toLowerCase();
        }
      }
      // A held payment of an invoice (payinvoice) is released with the
      // invoice's streams as outputs ($o.wallet, $o.invoice,
      // $o.invoiceTenant); this call does not name them, so refuse before an
      // attempt is spent.
      if (heldInvoiceWallet(doc) != null) {
        throw VarnirError(
          VarnirErrorCode.validation,
          'Hold $holdId is a payment of an invoice, and speedUpTransfer '
          'cannot release one. Nothing was sent, so no attempt was used. '
          'Wait for the hold to end, or cancel it with cancelHeldTransfer.',
        );
      }
      final to = doc?['to'];
      recipient = to is String && to.isNotEmpty ? to : null;
      if (recipient == null) {
        throw VarnirError(
          VarnirErrorCode.notFound,
          'Hold $holdId does not name its recipient.',
        );
      }
    }
    final result = await _submitHoldTx('holdrelease', 'speedUpTransfer', {
      // Normalised the way Varnir.Recovery normalises a guardian code (the
      // contract normalises again).
      r'$i': {
        'owner': {r'$stream': identity, 'code': normaliseHoldCode(code)},
      },
      r'$o': {
        'hold': {r'$stream': holdId},
        if (recipient != null) 'recipient': {r'$stream': recipient},
        if (recipient != null && feeShard != null)
          'tenant': {r'$stream': feeShard},
      },
      r'$r': <String, Object?>{},
    }, entryTenant: entryTenant);
    // The outcome from $responses (the contract returns `{hold}`, a wrong
    // code included); otherwise the hold read back.
    TransferHold? after = holdFromResponses(result.responses, hold.kind);
    if (after == null) {
      try {
        after = await getTransferHold(holdId);
      } catch (_) {
        after = null;
      }
    }
    if (after != null && after.id == holdId) {
      final released =
          after.state == TransferHoldState.releasedEarly ||
          after.state == TransferHoldState.released;
      if (released) _forgetHold(holdId);
      return (
        umid: result.umid,
        released: released,
        attemptsLeft: after.attemptsLeft,
      );
    }
    // The read-back failed: the attempt is on the ledger either way.
    return (
      umid: result.umid,
      released: false,
      attemptsLeft: hold.attemptsLeft > 0 ? hold.attemptsLeft - 1 : 0,
    );
  }

  /// Cancels a held payment: the amount (and a native withdrawal's gas
  /// hold) goes back to this identity's balance and nothing is sent. Any key
  /// that can move funds may cancel.
  ///
  /// A held ledger payment of an invoice (`payinvoice`) reserves the
  /// invoice's wallet entry; the cancel then names that wallet as
  /// `$o.wallet` (read off the hold stream), which the contract requires so
  /// the reservation is cleared. Not yet proven live.
  Future<String> cancelHeldTransfer(String holdId) async {
    final hold = await _requireActiveHold(holdId, 'cancelHeldTransfer');
    final invoiceWallet = hold.kind == 'l2'
        ? heldInvoiceWallet(await _readStreamDoc(holdId))
        : null;
    final result = await _submitHoldTx('holdcancel', 'cancelHeldTransfer', {
      r'$i': {
        'owner': {r'$stream': identity},
      },
      r'$o': {
        'hold': {r'$stream': holdId},
        if (invoiceWallet != null) 'wallet': {r'$stream': invoiceWallet},
      },
      r'$r': <String, Object?>{},
    });
    _forgetHold(holdId);
    return result.umid;
  }

  void _forgetHold(String holdId) => _knownHolds.forgetHold(holdId);

  /// This identity's new-recipient protection setting, off its own stream.
  Future<WithdrawalHoldSetting> getWithdrawalHoldSetting() async {
    final stream = await getIdentityStream();
    if (_truthyJson(stream['notFound']) || _truthyJson(stream['error'])) {
      throw VarnirError(
        VarnirErrorCode.notFound,
        "getWithdrawalHoldSetting: the stream state for '$identity' could "
        'not be read: ${_string(stream['error']) ?? 'the gateway reported it as not found'}.',
      );
    }
    return readWithdrawalHoldSetting(stream);
  }

  /// Turns new-recipient protection on or off, and says when that takes
  /// effect (an ISO instant). Off until the owner turns it on. On takes
  /// effect at once with any fund-authority key. Off needs the OWNER key and
  /// takes effect 24 hours later.
  ///
  /// NOT PINNED: `effectiveAt` when turning it on is the submit time, and a
  /// turn-off whose `$responses` and read-back both fail is estimated as the
  /// submit time plus 24 hours.
  Future<({String umid, String effectiveAt})> setWithdrawalHold(
    bool enabled,
  ) async {
    if (!enabled && !await _signsWithOwnerKey()) {
      throw VarnirError(
        VarnirErrorCode.holdOwnerKeyRequired,
        "Turning new-recipient protection off needs the identity's owner key "
        '(stake 100). This client signs with another key.',
      );
    }
    final submittedAt = DateTime.now().toUtc();
    final result = await _submitHoldTx('holdconfig', 'setWithdrawalHold', {
      r'$i': {
        'owner': {r'$stream': identity, 'enabled': enabled},
      },
      r'$r': <String, Object?>{},
    });
    if (enabled) {
      return (umid: result.umid, effectiveAt: submittedAt.toIso8601String());
    }
    final fromResponses = _disableAtFromResponses(result.responses);
    if (fromResponses != null) {
      return (umid: result.umid, effectiveAt: fromResponses);
    }
    WithdrawalHoldSetting? setting;
    try {
      setting = await getWithdrawalHoldSetting();
    } catch (_) {
      setting = null;
    }
    return (
      umid: result.umid,
      effectiveAt:
          setting?.disableAt ??
          submittedAt
              .add(const Duration(milliseconds: holdDisableDelayMs))
              .toIso8601String(),
    );
  }

  /// Teaches the protection the recipients this identity has already paid,
  /// so paying them again is not held: the `l1.sign` stream ids of past
  /// successful withdrawals, and the umids of past ledger transfers. The
  /// ledger checks each one itself, so a wrong or foreign id is skipped,
  /// never trusted. Sent in batches of [holdLearnBatch]; `added` is how many
  /// new recipients were learned.
  ///
  /// Each id must be 64 hex; they are lower-cased and de-duplicated in
  /// order, and at least one is needed (VALIDATION otherwise).
  Future<LearnResult> learnKnownAddresses(
    List<String> signStreamIds, {
    List<String> ledgerTransferUmids = const [],
  }) async {
    List<String> clean(List<String> ids) {
      final out = <String>[];
      for (final id in ids) {
        if (!_hex64Id.hasMatch(id)) {
          throw validationError(
            'learnKnownAddresses: ${jsonEncode(id)} is not a 64-character hex id.',
          );
        }
        final lower = id.toLowerCase();
        if (!out.contains(lower)) out.add(lower);
      }
      return out;
    }

    final signs = clean(signStreamIds);
    final umidsIn = clean(ledgerTransferUmids);
    if (signs.isEmpty && umidsIn.isEmpty) {
      throw validationError('learnKnownAddresses: pass at least one id.');
    }
    WithdrawalHoldSetting? before;
    try {
      before = await getWithdrawalHoldSetting();
    } catch (_) {
      before = null;
    }
    final items = [
      for (final id in signs) (sign: true, id: id),
      for (final id in umidsIn) (sign: false, id: id),
    ];
    final umids = <String>[];
    var reported = 0;
    var allReported = true;
    for (var i = 0; i < items.length; i += holdLearnBatch) {
      final batch = items.sublist(
        i,
        i + holdLearnBatch > items.length ? items.length : i + holdLearnBatch,
      );
      final batchUmids = [
        for (final b in batch)
          if (!b.sign) b.id,
      ];
      final signIds = [
        for (final b in batch)
          if (b.sign) b.id,
      ];
      final result = await _submitHoldTx('holdlearn', 'learnKnownAddresses', {
        // Past ledger transfers on `$i.owner.umids`, absent when none.
        r'$i': {
          'owner': {
            r'$stream': identity,
            if (batchUmids.isNotEmpty) 'umids': batchUmids,
          },
        },
        // `$r.sign<N>` for l1.sign streams.
        r'$r': {for (var n = 0; n < signIds.length; n++) 'sign$n': signIds[n]},
      });
      umids.add(result.umid);
      final added = _addedFromResponses(result.responses);
      if (added == null) {
        allReported = false;
      } else {
        reported += added;
      }
    }
    var added = reported;
    if (!allReported) {
      WithdrawalHoldSetting? after;
      try {
        after = await getWithdrawalHoldSetting();
      } catch (_) {
        after = null;
      }
      if (before != null && after != null) {
        final grew = after.known.length - before.known.length;
        added = grew > 0 ? grew : 0;
      }
    }
    return (umid: umids.last, umids: umids, added: added);
  }

  /// Polls [VarnirClient.getTransfer] until the transfer reaches a terminal
  /// state, and returns its receipt.
  ///
  /// A payment held by the new-recipient protection is refused AT ONCE with
  /// WITHDRAWAL_HELD (naming the hold) instead of polled: it will not
  /// produce a receipt for up to 24 hours. Only a hold this call can see
  /// counts - [hold], or one this client's own send reported for [umid].
  /// Its state is re-read first; a read that fails falls back to what was
  /// known. A cancelled hold is CONTRACT_REJECTED.
  ///
  /// A receipt with `success: false` (failed on chain and refunded) is
  /// CONTRACT_REJECTED. Running past [timeout] (default 2 minutes) throws a
  /// [TimeoutException], not a VarnirError: the transfer may still finish.
  ///
  /// NOT PINNED: the memory of holds (results.json passes the hold
  /// explicitly), and the default timeout and interval.
  Future<Map<String, dynamic>> waitForTransfer(
    String umid, {
    TransferHold? hold,
    Duration timeout = const Duration(minutes: 2),
    Duration interval = const Duration(seconds: 2),
  }) async {
    final knownHold = hold ?? _knownHolds[umid];
    if (knownHold != null) {
      TransferHold? fresh;
      try {
        fresh = await getTransferHold(knownHold.id);
      } catch (_) {
        fresh = null;
      }
      final current = fresh ?? knownHold;
      // Released is final (a released hold cannot be cancelled), so there is
      // nothing left to remember.
      if (current.state == TransferHoldState.released ||
          current.state == TransferHoldState.releasedEarly) {
        _forgetHold(current.id);
      }
      if (current.state == TransferHoldState.held) {
        throw VarnirError(
          VarnirErrorCode.withdrawalHeld,
          'Transfer $umid is held until ${current.until}: it is the first '
          'payment to this recipient, and new-recipient protection holds it '
          'for 24 hours. Nothing has gone out yet. The owner can cancel it or '
          'speed it up with the emailed code (cancelHeldTransfer / '
          'speedUpTransfer on hold ${current.id}).',
          holdId: current.id,
          holdUntil: current.until,
        );
      }
      if (current.state == TransferHoldState.cancelled) {
        throw VarnirError(
          VarnirErrorCode.contractRejected,
          'Transfer $umid was held and then cancelled (hold ${current.id}); '
          "the full amount went back to the sender's balance.",
        );
      }
      // Released or released early: it now goes through the normal queue.
    }
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      Map<String, dynamic>? receipt;
      try {
        receipt = await getTransfer(umid);
      } on VarnirError catch (e) {
        // No gateway answering is "no receipt yet", as in the reference.
        if (e.code != VarnirErrorCode.nodeUnreachable) rethrow;
        receipt = null;
      }
      if (receipt != null) {
        if (receipt['success'] == false) {
          final confirmed = receipt['confirmed'];
          final gasFee = confirmed is Map ? confirmed['gasFee'] : null;
          final fee = gasFee == null || gasFee == '' || gasFee == 0
              ? ''
              : ' (gas fee $gasFee charged)';
          throw VarnirError(
            VarnirErrorCode.contractRejected,
            'Transfer $umid failed on-chain and was refunded$fee.',
          );
        }
        return receipt;
      }
      await Future<void>.delayed(interval);
    }
    throw TimeoutException(
      'Transfer $umid had not completed after ${timeout.inMilliseconds}ms.',
      timeout,
    );
  }
}

/// holdlearn's `returnToRemote`: an `{added: n}` object among `$responses`.
int? _addedFromResponses(List<Object?> responses) {
  for (final r in responses) {
    if (r is Map && r['added'] is num) return (r['added'] as num).toInt();
  }
  return null;
}

/// holdconfig's `returnToRemote`: `{withdrawHold: {enabled, disableAt?},
/// effectiveAt}`.
String? _disableAtFromResponses(List<Object?> responses) {
  for (final r in responses) {
    if (r is! Map) continue;
    final hold = r['withdrawHold'];
    final value = r['effectiveAt'] ?? (hold is Map ? hold['disableAt'] : null);
    if (value is String && DateTime.tryParse(value) != null) return value;
  }
  return null;
}
