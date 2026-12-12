// One entry node per shared stream.
//
// A port of the TypeScript reference's entry-node.ts. When several
// transactions that write the SAME stream enter through DIFFERENT ledger
// nodes at once, none commits (each node locks the stream for its own entry
// transaction and votes the others down). So a tenant-tagged transfer, which
// writes the tenant's shard, enters at the node chosen from the tenant's
// label - the same node on every gateway, minigate and SDK.
//
// The choice is rendezvous hashing over the POSITIONS of the configured
// nodes, not their URLs, so every client must list the same nodes in the
// same order (node1, node2, node3, node4).
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:activeledger/activeledger.dart' as al;
import 'package:crypto/crypto.dart' show sha256;

import 'errors.dart';
import 'transport.dart';

/// The label every tenant-scoped write is routed by: the tenant id, lower
/// case.
String tenantEntryLabel(String tenantId) => tenantId.toLowerCase();

/// [nodes] in rendezvous order for [streamId]: the first is the stream's
/// entry node, and each next one is where every client goes when the ones
/// before it are unreachable.
List<T> entryNodeOrder<T>(List<T> nodes, String streamId) {
  final scored = [
    for (var i = 0; i < nodes.length; i++)
      (
        node: nodes[i],
        i: i,
        score: sha256.convert(utf8.encode('$streamId#$i')).toString(),
      ),
  ];
  scored.sort((a, b) {
    final c = b.score.compareTo(a.score);
    return c != 0 ? c : a.i.compareTo(b.i);
  });
  return [for (final s in scored) s.node];
}

final RegExp _lockRefusal = RegExp('Busy Locks|IBL01');

/// A refusal because the stream was locked by another transaction ("Busy
/// Locks", status 100, or a peer's IBL01).
bool isLockRefusal(String message) => _lockRefusal.hasMatch(message);

/// The wait before retry [attempt] (1-based) after a lock refusal: doubling
/// from [base], jittered to 50-100% by [random] (0 to 1).
Duration lockRetryDelay(int attempt, Duration base, double random) => Duration(
  milliseconds: (base.inMilliseconds * pow(2, attempt - 1) * (0.5 + random / 2))
      .round(),
);

/// Submits [transaction] entering at the node chosen by [label].
///
/// Failover is [Transport.submit]'s own (only a node that did not answer
/// moves on, here to the next node in the label's order). A lock refusal is
/// the one rejection retried: the identical signed transaction is sent again
/// after a jittered wait, at most [attempts] times, then the refusal is
/// thrown as it is. Resending is safe: a refused transaction did not commit,
/// and the ledger dedupes a resend of one that did by umid. A refusal after a
/// transport failure is never retried.
Future<SubmitResult> sendToStreamNode(
  Transport transport,
  List<String> nodes,
  al.Transaction transaction,
  String label, {
  int attempts = 4,
  Duration baseDelay = const Duration(milliseconds: 250),
  Random? random,
  Future<void> Function(Duration)? sleep,
}) async {
  final ordered = entryNodeOrder(nodes, label);
  final rng = random ?? Random();
  final wait = sleep ?? (Duration d) => Future<void>.delayed(d);
  for (var attempt = 1; ; attempt++) {
    try {
      return await transport.submit(transaction, via: ordered);
    } on VarnirError catch (e) {
      final rejection = e.code != VarnirErrorCode.nodeUnreachable;
      // On a resend, "Transaction Exists" means an earlier send of these exact
      // bytes is on the ledger: it may have committed after all. Never a
      // clean refusal the caller may edit and send again (it could pay
      // twice), so it is marked an unknown outcome.
      if (attempt > 1 &&
          rejection &&
          e.message.contains('Transaction Exists')) {
        throw VarnirError.rejection(e.message, afterTransportFailure: true);
      }
      final retry =
          rejection &&
          !e.afterTransportFailure &&
          isLockRefusal(e.message) &&
          attempt < attempts;
      if (!retry) rethrow;
      await wait(lockRetryDelay(attempt, baseDelay, rng.nextDouble()));
    }
  }
}
