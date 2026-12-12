/// The transaction shapes Varnir signs.
///
/// FIELD ORDER IS THE CONTRACT. The signature is over the exact bytes of the
/// serialised transaction, so a field in the wrong place is a different
/// message - and the ledger's answer is "1220 Signature Incorrect", which
/// says nothing about serialisation. Dart map literals keep insertion order
/// and upstream's `canonicalJson` writes them in that order, so each shape
/// below is written in the order it is signed.
///
/// Three rules a port gets wrong by being reasonable:
///
/// - `$expire` is LAST. In the reference it is assigned onto an
///   already-built object, which in JavaScript appends.
/// - onboard and the key changes OMIT `$entry` entirely - absent, not empty.
/// - an unsupplied optional field is ABSENT, never present-and-empty or null.
///   `{"to":""}` and an omitted `to` are different bytes.
library;

typedef Json = Map<String, Object?>;

/// Mints an identity from its first key. `$i` is keyed "otk": no identity
/// exists yet to key by. The ledger takes the key type from this field, so
/// an identity minted as ml-dsa-65 stays signable as one.
Json onboardTx({
  required String publicKey,
  required String keyType,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$i': {
    'otk': {'publicKey': publicKey, 'type': keyType},
  },
  r'$expire': expire,
};

/// A withdrawal out to Layer 1.
///
/// `$entry` is "sign" - what the contract is written to be asked for; its
/// vote() rewrites it to "presign" itself. `ref` and `repeat` are the
/// repeat-payment guard's fields, appended LAST inside owner and `repeat`
/// only when true.
Json sendTx({
  required String identity,
  required String network,
  required String token,
  required String amount,
  String? to,
  String? ref,
  bool repeat = false,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$entry': 'sign',
  r'$i': {
    'owner': {
      r'$stream': identity,
      'network': network,
      'token': token,
      'amount': amount,
      if (to != null && to.isNotEmpty) 'to': to,
      if (ref != null && ref.isNotEmpty) 'ref': ref,
      if (repeat) 'repeat': true,
    },
  },
  r'$r': <String, Object?>{},
  r'$expire': expire,
};

/// An instant, gas-free transfer inside Varnir.
///
/// The recipient rides in `$o`, never as a `to` on the input. [wallet] is
/// the recipient's own wallet stream when [to] was resolved from an L1
/// address - written as `$o.to.wallet`, right after `$stream` - and
/// [toAddress] that address, LAST inside owner before the guard fields.
Json transferOnLedgerTx({
  required String identity,
  required String to,
  required String network,
  required String token,
  required String amount,
  String? wallet,
  String? toAddress,
  String? ref,
  bool repeat = false,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$entry': 'transfer',
  r'$i': {
    'owner': {
      r'$stream': identity,
      'network': network,
      'token': token,
      'amount': amount,
      if (toAddress != null && toAddress.isNotEmpty) 'toAddress': toAddress,
      if (ref != null && ref.isNotEmpty) 'ref': ref,
      if (repeat) 'repeat': true,
    },
  },
  r'$o': {
    'to': {
      r'$stream': to,
      if (wallet != null && wallet.isNotEmpty) 'wallet': wallet,
    },
  },
  r'$expire': expire,
};

/// Attaches an authority. No `$entry`, deliberately.
Json addKeyTx({
  required String identity,
  required String publicKey,
  required String keyType,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$i': {
    'owner': {
      r'$stream': identity,
      'add': {'public': publicKey, 'type': keyType},
    },
  },
  r'$expire': expire,
};

/// Detaches an authority, named by its UNTAGGED on-wire public key.
Json removeKeyTx({
  required String identity,
  required String publicKey,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$i': {
    'owner': {r'$stream': identity, 'remove': publicKey},
  },
  r'$expire': expire,
};

/// Arms, re-arms or suspends co-sign approval.
///
/// [threshold] is a STRING of smallest units, or an ordered map of per-asset
/// strings. Never a number: Varnir.Keys gates the write on
/// `if ($i.owner.treasury)`, so a numeric 0 is falsy and writes nothing.
Json setApprovalThresholdTx({
  required String identity,
  required Object threshold,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$i': {
    'owner': {r'$stream': identity, 'treasury': threshold},
  },
  r'$expire': expire,
};

/// Executes a held proposal.
///
/// `$entry` is "sign", and the restated terms are replaced by the stored
/// ones before the contract acts - a confirmer cannot alter what it
/// confirms. `$o.approved` carries `{$stream: id}`, not the bare id. When
/// the proposal is an on-ledger transfer, [recipientStream] is named on
/// `$o.to`: only a stream the transaction names is loaded for writing, and
/// the contract refuses a confirm naming any other.
Json confirmTransferTx({
  required String identity,
  required String proposalId,
  String? network,
  String? token,
  String? amount,
  String? to,
  String? recipientStream,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$entry': 'sign',
  r'$i': {
    'owner': {
      r'$stream': identity,
      if (network != null && network.isNotEmpty) 'network': network,
      if (token != null && token.isNotEmpty) 'token': token,
      if (amount != null && amount.isNotEmpty) 'amount': amount,
      if (to != null && to.isNotEmpty) 'to': to,
    },
  },
  r'$o': {
    'approved': {r'$stream': proposalId},
    if (recipientStream != null && recipientStream.isNotEmpty)
      'to': {r'$stream': recipientStream},
  },
  r'$r': <String, Object?>{},
  r'$expire': expire,
};

/// Retires a held proposal without executing it. Named on `$o.proposal`,
/// NOT `$o.approved`, so no path can read a void as a confirm.
Json voidTransferTx({
  required String identity,
  required String proposalId,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$entry': 'void',
  r'$i': {
    'owner': {r'$stream': identity},
  },
  r'$o': {
    'proposal': {r'$stream': proposalId},
  },
  r'$r': <String, Object?>{},
  r'$expire': expire,
};

/// Claims a pregenerated L1 wallet. The owner is an INPUT, so the owner's
/// own signature is what authorises the claim.
Json assignOwnerTx({
  required String identity,
  required String walletStream,
  required String contract,
  required String namespace,
  required int expire,
}) => assignOwnerWalletsTx(
  identity: identity,
  walletStreams: [walletStream],
  contract: contract,
  namespace: namespace,
  expire: expire,
);

/// Claims several pregenerated L1 wallets in ONE transaction: AssignOwner
/// assigns every `$o` stream. The first keeps the `wallet` label, the rest
/// are `wallet2`, `wallet3`... in [walletStreams] order. The owner is an
/// INPUT - AssignOwner's vote() reads `$i.owner` - so the owner's own
/// signature is what authorises it.
Json assignOwnerWalletsTx({
  required String identity,
  required List<String> walletStreams,
  required String contract,
  required String namespace,
  required int expire,
}) => {
  r'$contract': contract,
  r'$namespace': namespace,
  r'$i': {
    'owner': {r'$stream': identity, 'personal': true},
  },
  r'$o': {
    for (var i = 0; i < walletStreams.length; i++)
      i == 0 ? 'wallet' : 'wallet${i + 1}': {r'$stream': walletStreams[i]},
  },
  r'$expire': expire,
};
