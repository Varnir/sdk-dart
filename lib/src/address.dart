// L1 destination validation, run by send() before anything is looked up,
// signed or sent (core contract section 5.2).
//
// One rule per address family, chosen by the NETWORK's registry family:
//  - evm: 0x + 40 hex. A mixed-case address must carry a valid EIP-55
//    checksum; all-lower or all-upper carries none and is accepted.
//  - tron: a base58check T-address (21 bytes, version byte 0x41).
//  - bitcoin: btc-core's rules for the network (decodeBtcAddress).
//
// Any other family FAILS CLOSED: it is refused, naming the family. Pinned by test/vectors/addresses.json,
// generated from the TypeScript reference. Keccak-256 (EIP-55 uses the
// original Keccak padding, not NIST SHA-3) comes from pointycastle's
// KeccakDigest, a hash and not signing.
import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/digests/keccak.dart';

import 'bitcoin.dart';
import 'errors.dart';
import 'networks.dart';

/// Ethereum's Keccak-256 (original padding).
Uint8List keccak256(List<int> data) =>
    KeccakDigest(256).process(Uint8List.fromList(data));

final _evmShape = RegExp(r'^0x[0-9a-fA-F]{40}$');

bool _evmChecksumOk(String address) {
  final body = address.substring(2);
  if (body == body.toLowerCase() || body == body.toUpperCase()) return true;
  final lower = body.toLowerCase();
  final digest = keccak256(ascii.encode(lower));
  final expected = StringBuffer();
  for (var i = 0; i < lower.length; i++) {
    final nibble = i.isEven ? digest[i ~/ 2] >> 4 : digest[i ~/ 2] & 0x0f;
    expected.write(nibble >= 8 ? lower[i].toUpperCase() : lower[i]);
  }
  return expected.toString() == body;
}

bool _tronOk(String address) {
  try {
    final payload = base58checkDecode(address);
    return payload.length == 21 && payload[0] == 0x41 && address.length == 34;
  } on VarnirError {
    return false;
  }
}

/// Why [address] is not a valid destination on [network] (any registry code
/// or alias, enabled or not), or null when it is. An unknown network is
/// itself a problem.
String? l1AddressProblem(String network, String address) {
  final entry = registryEntry(network);
  if (entry == null) return 'unknown chain "$network"';
  if (address.isEmpty) return 'the address is empty';
  final canonical = entry['canonical'] as String;
  switch (entry['family']) {
    case 'evm':
      if (!_evmShape.hasMatch(address)) {
        return '$address is not an EVM address (0x and 40 hex characters) '
            'for $canonical';
      }
      return _evmChecksumOk(address)
          ? null
          : '$address fails its EIP-55 checksum';
    case 'tron':
      return _tronOk(address)
          ? null
          : '$address is not a valid Tron address (base58check, starts with T) '
                'for $canonical';
    case 'bitcoin':
      try {
        decodeBtcAddress(canonical, address);
        return null;
      } on VarnirError catch (e) {
        return '$address is not a valid Bitcoin address for $canonical: '
            '${e.message}';
      }
    default:
      return "$canonical is in the '${entry['family']}' address family, which has "
          'no destination rules; refusing rather than send unchecked';
  }
}

/// Whether [address] is a valid destination on [network].
bool isValidL1Address(String network, String address) =>
    l1AddressProblem(network, address) == null;

/// Throws a [VarnirError] with [VarnirErrorCode.validation] naming the
/// problem; returns when the address is valid.
void assertValidL1Address(String network, String address) {
  final problem = l1AddressProblem(network, address);
  if (problem != null) throw validationError(problem);
}
