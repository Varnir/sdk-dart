import 'dart:convert';

import 'networks_json.dart';

/// One network Varnir settles on, as the ledger names it.
class Chain {
  const Chain({
    required this.alias,
    required this.ledgerCode,
    required this.nativeDecimals,
    required this.nativeSymbol,
    required this.poolSymbol,
    required this.nativeSendGasReserve,
  });

  /// The short name a caller passes ("niles", "sep", "tbnb").
  final String alias;

  /// What the ledger and the contracts use. Case is significant and NOT
  /// uniform - "TRX-NILE" is upper, "tBNB" is mixed - so it is stored rather
  /// than derived from the alias.
  final String ledgerCode;

  /// Scales the chain's own currency.
  final int nativeDecimals;

  /// Display only.
  final String nativeSymbol;

  /// The pregenerated-wallet pool this chain claims from. The KEY FAMILY, not
  /// the chain: every EVM chain is "eth", because one secp256k1 keypair
  /// serves them all.
  final String poolSymbol;

  /// Held back from a native-asset send so the L1 transaction can pay for
  /// itself, in smallest units.
  final String nativeSendGasReserve;

  @override
  bool operator ==(Object other) =>
      other is Chain &&
      other.alias == alias &&
      other.ledgerCode == ledgerCode &&
      other.nativeDecimals == nativeDecimals &&
      other.nativeSymbol == nativeSymbol &&
      other.poolSymbol == poolSymbol &&
      other.nativeSendGasReserve == nativeSendGasReserve;

  @override
  int get hashCode => Object.hash(
    alias,
    ledgerCode,
    nativeDecimals,
    nativeSymbol,
    poolSymbol,
    nativeSendGasReserve,
  );

  @override
  String toString() => 'Chain($alias, $ledgerCode)';
}

/// Builds the chain table from a network registry document: every enabled
/// testnet entry with a pregen pool, keyed by alias - generate.ts's rule, and
/// the TypeScript reference's.
Map<String, Chain> chainsFromRegistry(String registryJson) {
  final doc = jsonDecode(registryJson) as Map<String, dynamic>;
  final out = <String, Chain>{};
  for (final entry in doc['networks'] as List<dynamic>) {
    final n = entry as Map<String, dynamic>;
    final pool = n['pool'];
    if (n['enabled'] != true || pool is! Map || n['environment'] != 'testnet') {
      continue;
    }
    final alias = n['canonical'] as String;
    out[alias] = Chain(
      alias: alias,
      ledgerCode: n['ledger'] as String,
      nativeDecimals: n['nativeDecimals'] as int,
      nativeSymbol: n['nativeSymbol'] as String,
      poolSymbol: pool['symbol'] as String,
      nativeSendGasReserve: n['nativeGasReserve'] as String,
    );
  }
  return out;
}

/// The chain table, read from the embedded network registry rather than
/// written out by hand, and gated by the shared golden vectors - which is
/// what stops it drifting into another spelling of the same table.
final Map<String, Chain> chains = Map.unmodifiable(
  chainsFromRegistry(networksJson),
);

/// ANY registry network, enabled or not, by canonical code, ledger code or
/// alias (case-insensitive): its decoded entry, or null when not carried.
Map<String, dynamic>? registryEntry(String nameOrCode) {
  final want = nameOrCode.trim().toLowerCase();
  final doc = jsonDecode(networksJson) as Map<String, dynamic>;
  for (final entry in doc['networks'] as List<dynamic>) {
    final n = entry as Map<String, dynamic>;
    final names = [
      n['canonical'] as String,
      n['ledger'] as String,
      ...((n['aliases'] as List<dynamic>?) ?? const []).cast<String>(),
    ];
    if (names.any((name) => name.toLowerCase() == want)) return n;
  }
  return null;
}

/// The family of ANY registry network, enabled or not: `evm`, `tron`,
/// `solana` or `bitcoin`; null for a code the registry does not carry. Unlike
/// [chainConfig] it reads the whole registry, so a disabled network such as
/// `btc-testnet4` still answers.
String? networkFamily(String nameOrCode) =>
    registryEntry(nameOrCode)?['family'] as String?;

/// The chain for an alias or a ledger code, either case, or null.
Chain? chainConfig(String nameOrCode) {
  final key = nameOrCode.trim();
  final direct = chains[key] ?? chains[key.toLowerCase()];
  if (direct != null) return direct;
  final upper = key.toUpperCase();
  for (final chain in chains.values) {
    if (chain.ledgerCode.toUpperCase() == upper) return chain;
  }
  return null;
}

/// The chain alias a LEDGER code names ("TRX-NILE" -> "niles"), either case,
/// or null. Unlike [chainConfig], an alias is not accepted: this reads the
/// network keys of an identity's `layer2`, which are ledger codes.
String? chainForLedgerCode(String ledgerCode) {
  final wanted = ledgerCode.trim().toUpperCase();
  for (final chain in chains.values) {
    if (chain.ledgerCode.toUpperCase() == wanted) return chain.alias;
  }
  return null;
}

/// Maps an alias or a ledger code to the ledger's own spelling.
///
/// An unknown value is UPPER-CASED and returned rather than rejected, like
/// every other Varnir SDK: a network the table has not learned yet should
/// reach the ledger and be refused there, by the component that knows what
/// exists, rather than be blocked here by a stale table.
String toLedgerCode(String nameOrCode) =>
    chainConfig(nameOrCode)?.ledgerCode ?? nameOrCode.trim().toUpperCase();

/// Renders an L1 contract address the way the registry and the L2 partition
/// key store it: lowercase, with no 0x (EVM) or 41 (Tron hex) prefix.
///
/// A shared spelling, not a cosmetic tidy-up: if this and minigate ever
/// disagreed, every deposit of that token would miss its registry entry.
String normaliseTokenAddress(String address) {
  final n = address.trim().toLowerCase();
  if (n.startsWith('0x')) return n.substring(2);
  if (n.startsWith('41') && n.length == 42) return n.substring(2);
  return n;
}
