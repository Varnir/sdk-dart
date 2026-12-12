// Bitcoin address validation: bech32/bech32m and base58check.
//
// A port of the btc-core package's address.ts (decodeAddress /
// normaliseBtcAddress), pinned by test/vectors/bitcoin.json, which is generated
// FROM btc-core. We pay P2PKH, P2SH, P2WPKH, P2WSH and P2TR; witness versions
// 2-16 and v1 programs that are not 32 bytes are refused (fail closed), and so
// is an address for another Bitcoin network.
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'errors.dart';

/// A decoded Bitcoin address.
class BtcAddress {
  const BtcAddress(this.type, this.hash, this.address);

  /// `p2pkh`, `p2sh`, `p2wpkh`, `p2wsh` or `p2tr`.
  final String type;

  /// The hash or witness program the address commits to.
  final Uint8List hash;

  /// The canonical form (bech32 lower-case, base58 as given).
  final String address;
}

const _charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
const _b58 = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';
const _generator = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
const _bech32 = 1;
const _bech32m = 0x2bc830a3;

// btc-core's BTC_NETWORKS: code -> (hrp, p2pkh version, p2sh version).
const _networks = {
  'btc': ('bc', 0x00, 0x05),
  'btc-testnet4': ('tb', 0x6f, 0xc4),
  'btc-signet': ('tb', 0x6f, 0xc4),
  'btc-regtest': ('bcrt', 0x6f, 0xc4),
};

int _polymod(List<int> values) {
  var chk = 1;
  for (final v in values) {
    final top = chk >> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (var i = 0; i < 5; i++) {
      if (((top >> i) & 1) == 1) chk ^= _generator[i];
    }
  }
  return chk;
}

List<int> _hrpExpand(String hrp) => [
  for (final c in hrp.codeUnits) c >> 5,
  0,
  for (final c in hrp.codeUnits) c & 31,
];

(String, List<int>, int) _bech32Decode(String s) {
  if (s.length > 90) throw validationError('Bech32 string too long');
  var hasLower = false;
  var hasUpper = false;
  for (final c in s.codeUnits) {
    if (c < 33 || c > 126) {
      throw validationError('Bech32 character out of range');
    }
    if (c >= 97 && c <= 122) hasLower = true;
    if (c >= 65 && c <= 90) hasUpper = true;
  }
  if (hasLower && hasUpper) throw validationError('Bech32 mixed case');
  final lower = s.toLowerCase();
  final pos = lower.lastIndexOf('1');
  if (pos < 1) {
    throw validationError('Bech32 missing or empty human-readable part');
  }
  if (pos + 7 > lower.length) {
    throw validationError('Bech32 checksum too short');
  }
  final hrp = lower.substring(0, pos);
  final data = <int>[];
  for (final ch in lower.substring(pos + 1).split('')) {
    final d = _charset.indexOf(ch);
    if (d == -1) throw validationError('Bech32 invalid data character');
    data.add(d);
  }
  final check = _polymod([..._hrpExpand(hrp), ...data]);
  if (check != _bech32 && check != _bech32m) {
    throw validationError('Bech32 invalid checksum');
  }
  return (hrp, data.sublist(0, data.length - 6), check);
}

List<int> _bits5to8(List<int> data) {
  var acc = 0;
  var bits = 0;
  final out = <int>[];
  for (final v in data) {
    acc = (acc << 5) | v;
    bits += 5;
    while (bits >= 8) {
      bits -= 8;
      out.add((acc >> bits) & 0xff);
    }
    acc &= (1 << bits) - 1;
  }
  if (bits >= 5 || acc != 0) throw validationError('Invalid padding');
  return out;
}

(int, List<int>) _decodeSegwit(String expectedHrp, String addr) {
  final (hrp, data, constant) = _bech32Decode(addr);
  if (hrp != expectedHrp) throw validationError('Wrong network prefix');
  if (data.isEmpty) throw validationError('Empty data section');
  final version = data[0];
  if (version > 16) throw validationError('Invalid witness version');
  final program = _bits5to8(data.sublist(1));
  if (program.length < 2 || program.length > 40) {
    throw validationError('Invalid program length');
  }
  if (version == 0 && program.length != 20 && program.length != 32) {
    throw validationError('Invalid program length for witness version 0');
  }
  if ((version == 0) != (constant == _bech32)) {
    throw validationError(
      version == 0
          ? 'Witness v0 must use bech32'
          : 'Witness v1+ must use bech32m',
    );
  }
  return (version, program);
}

/// base58check to its payload; throws a validation [VarnirError] otherwise.
List<int> base58checkDecode(String s) {
  var n = BigInt.zero;
  final fiftyEight = BigInt.from(58);
  for (final ch in s.split('')) {
    final d = _b58.indexOf(ch);
    if (d == -1) throw validationError('Invalid base58 character');
    n = n * fiftyEight + BigInt.from(d);
  }
  final body = <int>[];
  while (n > BigInt.zero) {
    body.insert(0, (n & BigInt.from(0xff)).toInt());
    n >>= 8;
  }
  var zeros = 0;
  while (zeros < s.length && s[zeros] == '1') {
    zeros++;
  }
  final raw = [...List<int>.filled(zeros, 0), ...body];
  if (raw.length < 5) throw validationError('base58check too short');
  final payload = raw.sublist(0, raw.length - 4);
  final check = raw.sublist(raw.length - 4);
  final digest = crypto.sha256.convert(crypto.sha256.convert(payload).bytes);
  for (var i = 0; i < 4; i++) {
    if (digest.bytes[i] != check[i]) {
      throw validationError('Invalid base58check checksum');
    }
  }
  return payload;
}

/// Decodes an address for one network (`btc`, `btc-testnet4`, `btc-signet` or
/// `btc-regtest`). Throws a [VarnirError] with
/// [VarnirErrorCode.validation] on anything malformed, on an address for
/// another network, and on witness versions we refuse to pay.
BtcAddress decodeBtcAddress(String network, String address) {
  final params = _networks[network];
  if (params == null) {
    throw validationError('Unknown Bitcoin network: $network');
  }
  final (hrp, p2pkh, p2sh) = params;
  if (address.isEmpty) throw validationError('Empty address');
  if (address.trim() != address) {
    throw validationError('Address has surrounding whitespace');
  }
  if (address.toLowerCase().startsWith('${hrp}1')) {
    final (version, program) = _decodeSegwit(hrp, address);
    final canonical = address.toLowerCase();
    final hash = Uint8List.fromList(program);
    if (version == 0) {
      return BtcAddress(
        program.length == 20 ? 'p2wpkh' : 'p2wsh',
        hash,
        canonical,
      );
    }
    if (version == 1 && program.length == 32) {
      return BtcAddress('p2tr', hash, canonical);
    }
    throw validationError('Unsupported witness version $version');
  }
  final List<int> payload;
  try {
    payload = base58checkDecode(address);
  } on VarnirError {
    throw validationError('Not a valid Bitcoin address for this network');
  }
  if (payload.length != 21) {
    throw validationError('Invalid base58 address length');
  }
  final hash = Uint8List.fromList(payload.sublist(1));
  if (payload[0] == p2pkh) return BtcAddress('p2pkh', hash, address);
  if (payload[0] == p2sh) return BtcAddress('p2sh', hash, address);
  throw validationError('Address is for a different network');
}

/// The canonical form of a valid address; throws exactly when
/// [decodeBtcAddress] does.
String normaliseBtcAddress(String network, String address) =>
    decodeBtcAddress(network, address).address;

/// Whether [decodeBtcAddress] accepts the address.
bool isValidBtcAddress(String network, String address) {
  try {
    decodeBtcAddress(network, address);
    return true;
  } on VarnirError {
    return false;
  }
}
