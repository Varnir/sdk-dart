// Stream reads straight from the public ledger nodes, accepted only when
// enough nodes agree.
//
// A port of the TypeScript reference's node-read.ts (the tenant-tag
// and node-reads port spec, sections 1 and 2).
//
// The request: every Activeledger node serves `POST /a/stream` with the body
// `{"$streams": [id, ...]}` (`GET /a/stream/<id>` is 403). The reply is a
// JSON array in no promised order: the state document, the `<id>:stream`
// meta document (its `umid` is the last transaction that wrote the stream),
// a `{"_id": id, "locked": true}` marker while a transaction is writing it,
// and nothing at all for an id the node does not hold.
//
// Default (quorum 1): nodes are asked one at a time in the configured order;
// the first usable answer for an id is believed as sent (absent counts as an
// answer), and only unanswered ids go to the next node. Strict mode (quorum
// >= 2) is described below.
//
// The strict rule: a node's answer for an id is its STATE - the state `_rev`, the
// meta `umid` and the state document itself (canonical JSON). The read
// succeeds when the largest group of agreeing nodes has at least `quorum`
// members and no other group is as large. A node that times out, refuses,
// sends something that is not an array, or reports the stream locked gives
// no answer for that id. One node alone is never trusted: the reply is
// unsigned.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Default read rule: 1 = the first node that gives a usable answer is
/// believed; 2 or more = that many nodes must return the same state.
const int defaultNodeReadQuorum = 1;

/// Default per-node wait for a `POST /a/stream` answer.
const Duration defaultNodeReadTimeout = Duration(seconds: 10);

/// What the nodes see as this client's User-Agent. The testnet nodes sit
/// behind Cloudflare, which refuses a request with a default library agent
/// (error 1010 for Python's urllib); a named product agent is sent so the
/// request never depends on the HTTP stack's default.
const String nodeReadUserAgent =
    'varnir-sdk-dart/0.10.0 (+https://varnir.site)';

/// One id's outcome: [ok] with the agreed [doc] (null when a quorum agrees
/// the stream does not exist), or not [ok] with a [reason].
class NodeReadResult {
  const NodeReadResult.ok(this.doc) : ok = true, reason = '';
  const NodeReadResult.failed(this.reason) : ok = false, doc = null;

  final bool ok;
  final Map<String, dynamic>? doc;
  final String reason;
}

/// JSON with object keys sorted (by UTF-16 code unit) at every level, no
/// whitespace: the same document gives the same string on every node.
///
/// Throws [FormatException] for nesting deeper than 512 levels or a number
/// JSON cannot carry (a literal like 1e400 decodes to infinity); the node
/// read treats that as the node giving no answer.
String nodeReadCanonicalJson(Object? value) => _canon(value, 0);

const int _maxDepth = 512;

String _canon(Object? value, int depth) {
  if (depth > _maxDepth) throw const FormatException('JSON nested too deeply');
  if (value is List) {
    return '[${value.map((v) => _canon(v, depth + 1)).join(',')}]';
  }
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${_canon(value[k], depth + 1)}').join(',')}}';
  }
  if (value is double && !value.isFinite) {
    throw const FormatException('number out of range');
  }
  if (value is int) {
    // The Dart VM keeps int64 exact; the reference parses every number to one
    // IEEE double, so 9007199254740993 and 9007199254740992 are one value.
    return _canon(value.toDouble(), depth);
  }
  if (value is double) {
    // 1, 1.0 and 1e0 are one value: JSON.parse in the reference makes them
    // all the number 1, so an integral double is written as an integer.
    if (value == 0) return '0';
    if (value == value.truncateToDouble() && value.abs() < 1e21) {
      return BigInt.from(value).toString();
    }
  }
  return jsonEncode(value);
}

String _baseUrl(String node) {
  var n = node;
  while (n.endsWith('/')) {
    n = n.substring(0, n.length - 1);
  }
  return n;
}

/// The largest reply body read from one node: 8 MB. A longer body is no
/// answer and reading stops there.
const int nodeReadMaxBodyBytes = 8 * 1024 * 1024;

/// One node's reply array, or a short reason it gave none.
///
/// ONE deadline covers connect, headers and the whole body. At the deadline
/// the exchange is torn down, not just abandoned: the request is aborted
/// (closing the socket before headers) and the body subscription cancelled
/// (closing it mid-body), so an endless-body node cannot grow memory or
/// sockets across repeated reads. The body is also read through an 8 MB cap.
Future<Object> _askNode(
  http.Client client,
  String node,
  String body,
  Duration timeout,
) async {
  final abort = Completer<void>();
  final result = Completer<Object>();
  StreamSubscription<List<int>>? sub;
  void finish(Object r) {
    if (!result.isCompleted) result.complete(r);
  }

  final timer = Timer(timeout, () {
    finish('timed out after ${timeout.inMilliseconds} ms');
    if (!abort.isCompleted) abort.complete();
    sub?.cancel();
  });
  try {
    final request =
        http.AbortableRequest(
            'POST',
            Uri.parse('${_baseUrl(node)}/a/stream'),
            abortTrigger: abort.future,
          )
          ..headers['content-type'] = 'application/json'
          ..headers['accept'] = 'application/json'
          ..headers['user-agent'] = nodeReadUserAgent
          ..bodyBytes = utf8.encode(body);
    // Raced against the deadline: a transport that ignores the abort must
    // still not hold this read past it.
    final streamed = await Future.any([client.send(request), result.future])
        .then<http.StreamedResponse?>(
          (r) => r is http.StreamedResponse ? r : null,
        );
    if (streamed == null) return await result.future;
    if (result.isCompleted) {
      // The deadline passed while the headers were arriving.
      streamed.stream.listen((_) {}, onError: (_) {}).cancel();
      return await result.future;
    }
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      finish('HTTP ${streamed.statusCode}');
      streamed.stream.listen((_) {}, onError: (_) {}).cancel();
    } else {
      final bytes = BytesBuilder(copy: false);
      sub = streamed.stream.listen(
        (chunk) {
          bytes.add(chunk);
          if (bytes.length > nodeReadMaxBodyBytes) {
            finish('reply over ${nodeReadMaxBodyBytes ~/ (1024 * 1024)} MB');
            sub?.cancel();
            if (!abort.isCompleted) abort.complete();
          }
        },
        onError: (Object e) => finish('unreachable ($e)'),
        onDone: () => finish(_parseReply(bytes.takeBytes())),
        cancelOnError: true,
      );
    }
    return await result.future;
  } catch (e) {
    return 'unreachable ($e)';
  } finally {
    timer.cancel();
    if (!abort.isCompleted) abort.complete();
    await sub?.cancel();
  }
}

/// The most values (scalars, containers and object keys) one node reply may
/// hold. An honest state is a few thousand; this bounds the parsed tree.
const int nodeReadMaxValues = 1000000;

/// True if [bytes] hold more than [nodeReadMaxValues] JSON values. A cheap,
/// allocation-free token scan: every string (key or value), container open and
/// bare literal/number counts one. Safe on UTF-8 bytes, as multi-byte
/// sequences never contain ASCII quote or backslash bytes. Malformed input is
/// not judged here; jsonDecode rejects it afterwards.
bool _exceedsValueBudget(List<int> bytes) {
  var count = 0;
  var inString = false;
  var inToken = false;
  for (var i = 0; i < bytes.length; i++) {
    final c = bytes[i];
    if (inString) {
      if (c == 0x5C) {
        i++;
      } else if (c == 0x22) {
        inString = false;
      }
      continue;
    }
    if (c == 0x22) {
      inString = true;
      inToken = false;
      count++;
    } else if (c == 0x5B || c == 0x7B) {
      inToken = false;
      count++;
    } else if (c == 0x2C ||
        c == 0x3A ||
        c == 0x5D ||
        c == 0x7D ||
        c == 0x20 ||
        c == 0x0A ||
        c == 0x0D ||
        c == 0x09) {
      inToken = false;
    } else if (!inToken) {
      inToken = true;
      count++;
    }
    if (count > nodeReadMaxValues) return true;
  }
  return false;
}

/// The reply array, or "not an array" for anything that is not a JSON text
/// holding one. dart:convert's parser is strict: NaN, Infinity, +1, .5, 1.,
/// 01, trailing commas and extra text are all errors, so the whole reply is
/// silenced; a repeated key keeps the last value and a lone surrogate escape
/// is kept, as JSON.parse does.
Object _parseReply(List<int> bytes) {
  // Parsed-size budget (spec rule 8): the byte cap does not bound the memory
  // of the parsed tree (`1,1,1,...` is 2 bytes a value). jsonDecode builds the
  // whole tree, so count values with a token scan BEFORE building anything.
  if (_exceedsValueBudget(bytes)) {
    return 'reply holds more than $nodeReadMaxValues values';
  }
  final Object? parsed;
  try {
    parsed = jsonDecode(utf8.decode(bytes, allowMalformed: true));
  } catch (_) {
    return 'not an array';
  }
  return parsed is List ? parsed : 'not an array';
}

class _Answer {
  _Answer.some(this.node, this.key, this.label, this.doc) : none = null;
  _Answer.none(this.node, this.none) : key = null, label = '', doc = null;

  final int node;
  final String? key;
  final String label;
  final Map<String, dynamic>? doc;
  final String? none;
}

_Answer _answerFor(int node, Object reply, String id) {
  if (reply is String) return _Answer.none(node, reply);
  final docs = [
    for (final d in reply as List)
      if (d is Map) d.cast<String, dynamic>(),
  ];
  Map<String, dynamic>? find(String wanted) {
    for (final d in docs) {
      if (d['_id'] == wanted) return d;
    }
    return null;
  }

  final state = find(id);
  final meta = find('$id:stream');
  bool lockedMarker(Map<String, dynamic>? d) =>
      d != null && d['locked'] == true && !d.containsKey('_rev');
  if (lockedMarker(state) || lockedMarker(meta)) {
    return _Answer.none(node, 'locked');
  }
  if (state == null) return _Answer.some(node, 'absent', 'not found', null);
  final rev = state['_rev'];
  if (rev is! String) return _Answer.none(node, 'no _rev');
  final metaUmid = meta?['umid'];
  final umid = metaUmid is String ? metaUmid : null;
  final key = nodeReadCanonicalJson([rev, umid, state]);
  // The returned document is the AGREED form, not the node's raw parse: the
  // key reduced every number to one double, so the document is read back from
  // the key. Otherwise a value past 2^53 (exact in the Dart VM) could come
  // back different from what the quorum agreed on.
  final agreed = (jsonDecode(key) as List)[2] as Map<String, dynamic>;
  return _Answer.some(node, key, '_rev $rev umid ${umid ?? 'none'}', agreed);
}

/// One node's answer, or no answer if processing it throws anything at all
/// (hostile JSON: out-of-range numbers, absurd nesting).
_Answer _safeAnswer(int node, Object reply, String id) {
  try {
    return _answerFor(node, reply, id);
  } catch (_) {
    return _Answer.none(node, 'unusable answer');
  }
}

/// Reads [ids] (bare stream ids, no `:` suffix) from [nodes].
///
/// [quorum] 1 (the default): nodes are tried one at a time in order; each
/// request names only the ids still unanswered; a node's usable answer
/// (including "absent") is believed as sent. [quorum] >= 2: every node is
/// asked at once and the state at least [quorum] nodes agree on is returned.
///
/// Never throws for a node failure: a read no node answers (strict: that
/// reaches no quorum) comes back not-ok. Throws [ArgumentError] only for a bad
/// id or a bad quorum.
Future<Map<String, NodeReadResult>> readStreamsFromNodes(
  http.Client client,
  List<String> nodes,
  List<String> ids, {
  int quorum = defaultNodeReadQuorum,
  Duration timeout = defaultNodeReadTimeout,
}) async {
  if (quorum < 1) {
    throw ArgumentError(
      'nodeReadQuorum must be a whole number of at least 1 (1 = one node, 2 '
      'or more = that many nodes must agree); got $quorum.',
    );
  }
  for (final id in ids) {
    if (id.isEmpty || id.contains(':')) {
      throw ArgumentError(
        "A node read takes bare stream ids (no ':' suffix); got '$id'.",
      );
    }
  }
  String bodyFor(List<String> want) => jsonEncode({
    r'$streams': [
      for (final id in want) ...[id, '$id:stream'],
    ],
  });
  final results = <String, NodeReadResult>{};

  if (quorum == 1) {
    final seen = {for (final id in ids) id: <String>[]};
    var pending = [...ids];
    for (var i = 0; i < nodes.length && pending.isNotEmpty; i++) {
      final reply = await _askNode(client, nodes[i], bodyFor(pending), timeout);
      for (final id in pending) {
        final a = _safeAnswer(i, reply, id);
        if (a.key != null) {
          results[id] = NodeReadResult.ok(a.doc);
        } else {
          seen[id]!.add('node ${i + 1}: ${a.none}');
        }
      }
      pending = [
        for (final id in pending)
          if (!results.containsKey(id)) id,
      ];
    }
    for (final id in pending) {
      results[id] = NodeReadResult.failed(
        'none of the ${nodes.length} ledger nodes gave a usable answer '
        '(${seen[id]!.join('; ')})',
      );
    }
    return results;
  }

  final body = bodyFor(ids);
  final replies = await Future.wait([
    for (final node in nodes) _askNode(client, node, body, timeout),
  ]);

  for (final id in ids) {
    final answers = [
      for (var i = 0; i < replies.length; i++) _safeAnswer(i, replies[i], id),
    ];
    final groups = <String, List<_Answer>>{};
    for (final a in answers) {
      final key = a.key;
      if (key != null) (groups[key] ??= []).add(a);
    }
    final sorted = groups.values.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    if (sorted.isNotEmpty &&
        sorted[0].length >= quorum &&
        (sorted.length < 2 || sorted[1].length < sorted[0].length)) {
      results[id] = NodeReadResult.ok(sorted[0][0].doc);
      continue;
    }
    final seen = [
      for (final a in answers)
        'node ${a.node + 1}: ${a.key != null ? a.label : a.none}',
    ].join('; ');
    results[id] = NodeReadResult.failed(
      '$quorum of ${nodes.length} ledger nodes must return the same state, '
      'and they did not ($seen)',
    );
  }
  return results;
}

/// Each node's raw reply to one `POST /a/stream` [body], every node asked at
/// once with a read's deadline and caps, in [nodes] order: the reply array,
/// or a short reason (a String) for a node that gave none. For a caller that
/// judges the replies itself (the recovery bond in force). Never throws.
Future<List<Object>> askEachNode(
  http.Client client,
  List<String> nodes,
  String body, {
  Duration timeout = defaultNodeReadTimeout,
}) => Future.wait([
  for (final node in nodes)
    _askNode(client, node, body, timeout).catchError((Object _) => 'error'),
]);

// ---- The tag-free switch --------------------------------------------------
//
// Whether tag-free tenancy fees (`tenantFeeFromIdentity` on
// Varnir.CryptoTransfer) are on, read from the public ledger nodes. Port of
// the TypeScript SDK's `src/tag-free-switch.ts` (shared vectors
// `pay-invoice-mb.json` `switchReads`).
//
// The switch is contract data: each node serves `<CryptoTransfer id>:data` to
// `POST /a/stream`, the switch at `data.tenantFeeFromIdentity`; the contract
// reads it as on only when `enabled` is exactly `true`. Contract data is
// node-local and the ledger decides by majority, so this answers ON only when
// MORE THAN HALF of the configured nodes each serve a document with
// `enabled == true`. Anything else is OFF: a node that does not answer, times
// out, answers too much, serves no such document, or reads off; no nodes
// configured; a contract id that is not 64 hex. A node listed twice (the same
// URL) is asked and counted once.

/// How long a tag-free switch answer (ON or OFF) is reused before the nodes
/// are asked again.
const Duration tagFreeSwitchCache = Duration(minutes: 2);

/// How long a switch read that no node answered (OFF) is reused: short, so a
/// recovered node set is read again soon.
const Duration tagFreeSwitchFailedCache = Duration(seconds: 30);

/// Per-node wait for the switch read; the nodes are asked at once, so this
/// bounds the whole read.
const Duration tagFreeSwitchTimeout = Duration(seconds: 5);

final RegExp _switchHex64 = RegExp(r'^[0-9a-f]{64}$');
final Map<String, ({bool on, int until})> _switchCache = {};

/// Forgets every cached tag-free switch answer (tests, or a caller that must
/// read afresh).
void clearTagFreeSwitchCache() => _switchCache.clear();

/// One node's reply: whether it serves the `:data` document with the switch
/// exactly on.
bool _switchReadsOn(Object reply, String dataId) {
  if (reply is! List) return false;
  for (final d in reply) {
    if (d is Map && d['_id'] == dataId) {
      final data = d['data'];
      final sw = data is Map ? data['tenantFeeFromIdentity'] : null;
      return sw is Map && sw['enabled'] == true;
    }
  }
  return false;
}

/// True only when more than half of [nodes] serve `<cryptoTransferId>:data`
/// with `tenantFeeFromIdentity.enabled == true` (see above). Cached per
/// (contract id, node list) for [tagFreeSwitchCache], in memory only; a read
/// no node answered is OFF, cached for [tagFreeSwitchFailedCache] only.
/// [fresh] skips the cached answer and asks the nodes now (a signer's last
/// check before signing); it still fails closed and still stores what it read.
/// Never throws; fails closed (false).
Future<bool> readTagFreeFeesOnFromNodes(
  http.Client client,
  List<String> nodes,
  String cryptoTransferId, {
  Duration timeout = tagFreeSwitchTimeout,
  int Function()? nowMs,
  bool fresh = false,
}) async {
  try {
    // One vote per node: the same URL listed twice is asked once and counted
    // once.
    final unique = nodes.toSet().toList();
    if (!_switchHex64.hasMatch(cryptoTransferId) || unique.isEmpty) {
      return false;
    }
    final now = nowMs ?? () => DateTime.now().millisecondsSinceEpoch;
    final key = '$cryptoTransferId|${unique.join(',')}';
    final hit = _switchCache[key];
    if (hit != null && now() < hit.until && !fresh) return hit.on;
    final dataId = '$cryptoTransferId:data';
    final body = jsonEncode({
      r'$streams': [dataId],
    });
    final replies = await Future.wait([
      for (final node in unique)
        _askNode(client, node, body, timeout).catchError((Object _) => 'error'),
    ]);
    // No node answered at all: OFF, remembered only briefly.
    if (replies.every((r) => r is String)) {
      _switchCache[key] = (
        on: false,
        until: now() + tagFreeSwitchFailedCache.inMilliseconds,
      );
      return false;
    }
    final onVotes = replies.where((r) => _switchReadsOn(r, dataId)).length;
    final on = onVotes * 2 > unique.length;
    _switchCache[key] = (
      on: on,
      until: now() + tagFreeSwitchCache.inMilliseconds,
    );
    return on;
  } catch (_) {
    return false;
  }
}
