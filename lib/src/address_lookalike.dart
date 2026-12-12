// Address poisoning: is a destination a LOOKALIKE of one the user already
// pays? Ported from the reference's address-lookalike.ts, the one rule every
// client uses (the address-poisoning design).
//
// TRUSTED means addresses the user has PAID or SAVED, plus their own wallets.
// NEVER pass addresses that have only sent TO the user: that is exactly where
// the attacker's dust address lives. A null result means "no lookalike" ONLY
// if the candidate parsed, so validate the exact string you will send first
// (l1AddressProblem) and pass that same string here.
//
// STRONG: the first 3 and last 4 compared characters match. WEAK: the first 2
// and last 2, or 6 or more at one end alone.
import 'networks.dart';

/// The STRONG threshold: matching characters at the start and the end.
const ({int start, int end}) lookalikeStrong = (start: 3, end: 4);

/// The WEAK threshold.
const ({int start, int end}) lookalikeWeak = (start: 2, end: 2);

/// Matching characters at one end alone that make a weak lookalike.
const int lookalikeOneEnd = 6;

/// A trusted address a candidate resembles.
class Lookalike {
  const Lookalike({
    required this.of,
    required this.level,
    required this.start,
    required this.end,
  });

  /// The trusted address (as given) the candidate resembles.
  final String of;

  /// "strong" or "weak".
  final String level;

  /// How many leading and trailing characters of the compared part match.
  final int start;
  final int end;

  Map<String, Object> toJson() => {
    'of': of,
    'level': level,
    'start': start,
    'end': end,
  };
}

const String _base58 = '[1-9A-HJ-NP-Za-km-z]';
final RegExp _evm = RegExp(r'^0x[0-9a-fA-F]{40}$');
final RegExp _tron = RegExp('^T$_base58{33}\$');
final RegExp _bech32 = RegExp(
  r'^(?:bc|tb|bcrt)1[a-z0-9]{10,}$',
  caseSensitive: false,
);
final RegExp _legacyBtc = RegExp('^[123mn]$_base58{25,34}\$');

/// The part of an address that is compared, normalised, tagged with its kind
/// so different kinds never meet. Null for anything not compared (an unknown
/// network, a malformed or empty string).
({String kind, String part, String full})? comparablePart(
  String network,
  String address,
) {
  final family = networkFamily(network);
  if (family == null) return null;
  final a = address.trim();
  switch (family) {
    case 'evm':
      return _evm.hasMatch(a)
          ? (
              kind: 'evm',
              part: a.substring(2).toLowerCase(),
              full: a.toLowerCase(),
            )
          : null;
    case 'tron':
      return _tron.hasMatch(a)
          ? (kind: 'tron', part: a.substring(1), full: a)
          : null;
    case 'bitcoin':
      // bech32 / bech32m: one case only; drop hrp + "1" + the witness letter.
      if (_bech32.hasMatch(a) &&
          (a == a.toLowerCase() || a == a.toUpperCase())) {
        final lower = a.toLowerCase();
        final hrp = lower.startsWith('bcrt') ? 4 : 2;
        return (kind: 'bech32', part: lower.substring(hrp + 2), full: lower);
      }
      // Legacy base58: drop the version character; case matters.
      return _legacyBtc.hasMatch(a)
          ? (kind: 'base58', part: a.substring(1), full: a)
          : null;
    default:
      return null;
  }
}

int _sharedPrefix(String a, String b) {
  final max = a.length < b.length ? a.length : b.length;
  var i = 0;
  while (i < max && a[i] == b[i]) {
    i++;
  }
  return i;
}

int _sharedSuffix(String a, String b, int limit) {
  var max = a.length < b.length ? a.length : b.length;
  if (limit < max) max = limit;
  var i = 0;
  while (i < max && a[a.length - 1 - i] == b[b.length - 1 - i]) {
    i++;
  }
  return i;
}

/// True when both are the same address on [network] (the case rules above).
bool sameL1Address(String network, String a, String b) {
  final x = comparablePart(network, a);
  final y = comparablePart(network, b);
  return x != null && y != null && x.kind == y.kind && x.full == y.full;
}

/// The trusted address [candidate] most resembles, or null. A candidate
/// equal to a trusted address is known, not a lookalike.
Lookalike? findLookalike(
  String network,
  String candidate,
  List<String> trusted,
) {
  final c = comparablePart(network, candidate);
  if (c == null) return null;
  // Base58 kinds are matched ignoring case at the ends; equality stays exact.
  final folded = c.kind == 'tron' || c.kind == 'base58';
  String cmp(String part) => folded ? part.toLowerCase() : part;
  final cPart = cmp(c.part);
  Lookalike? best;
  var bestScore = -1;
  for (final k in trusted) {
    final p = comparablePart(network, k);
    if (p == null || p.kind != c.kind) continue;
    if (p.full == c.full) return null;
    final pPart = cmp(p.part);
    // The same compared part but a different prefix or only a different
    // case: not the same address, and as close as it gets.
    if (pPart == cPart) {
      final score = 2000 + cPart.length;
      if (score > bestScore) {
        bestScore = score;
        best = Lookalike(of: k, level: 'strong', start: cPart.length, end: 0);
      }
      continue;
    }
    final start = _sharedPrefix(cPart, pPart);
    // The suffix counts only what the prefix has not already covered.
    final shorter = cPart.length < pPart.length ? cPart.length : pPart.length;
    final end = _sharedSuffix(cPart, pPart, shorter - start);
    final String? level;
    if (start >= lookalikeStrong.start && end >= lookalikeStrong.end) {
      level = 'strong';
    } else if ((start >= lookalikeWeak.start && end >= lookalikeWeak.end) ||
        start >= lookalikeOneEnd ||
        end >= lookalikeOneEnd) {
      level = 'weak';
    } else {
      level = null;
    }
    if (level == null) continue;
    final score = (level == 'strong' ? 1000 : 0) + start + end;
    if (score > bestScore) {
      bestScore = score;
      best = Lookalike(of: k, level: level, start: start, end: end);
    }
  }
  return best;
}
