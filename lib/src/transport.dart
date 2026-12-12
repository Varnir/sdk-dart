import 'dart:async';
import 'dart:convert';

import 'package:activeledger/activeledger.dart' as al;
import 'package:http/http.dart' as http;

import 'errors.dart';

/// What the ledger did with a submitted transaction.
class SubmitResult {
  const SubmitResult({
    required this.umid,
    required this.createdStreams,
    this.responses = const [],
  });

  final String umid;

  /// What the contract handed back with `returnToRemote` (`$responses`):
  /// how a held payment, a hold's new state or a learnt count is reported.
  final List<Object?> responses;

  /// The stream ids this transaction brought into existence, in the order
  /// the ledger reported them.
  ///
  /// LOAD-BEARING, not informational. A treasury-gated transfer succeeds
  /// without sending: the contract writes the request to a new stream
  /// instead, and from out here the two outcomes are otherwise the same
  /// shape of success with the same umid.
  final List<String> createdStreams;
}

/// A single gateway GET answering with a non-2xx status, from
/// [Transport.getChecked] only - so a caller can tell "this gateway said 404"
/// from any other failure.
class GatewayHttpError implements Exception {
  const GatewayHttpError(this.status, this.message);

  /// The HTTP status the LAST-tried gateway answered with.
  final int status;
  final String message;

  @override
  String toString() => message;
}

/// Talks to Varnir's two services.
///
/// The minigate gateways are a LIST, walked in order: a single unreachable
/// node must not look like a rejected transaction or a missing identity.
/// scanner-web's API is ONE origin, everything under /api/. They are
/// different hosts with different auth, and a port that models one base URL
/// sends /api reads to a gateway and gets a 404 that looks like an empty
/// account.
class Transport {
  Transport(
    this.nodes, {
    this.apiBaseUrl,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 30),
  }) : httpClient = httpClient ?? http.Client();

  /// The gateways, tried in order.
  final List<String> nodes;

  /// scanner-web's origin. Null is legitimate - a client that never touches
  /// an /api route needs none - so the API methods refuse by name rather
  /// than aiming a request at "/api/..." on whichever gateway answered.
  final String? apiBaseUrl;

  final http.Client httpClient;

  /// Bounds each single request.
  final Duration timeout;

  // ---- Ledger --------------------------------------------------------------

  /// Posts a signed transaction and reports what the ledger did.
  ///
  /// The envelope is upstream's [al.Transaction], serialised by its own
  /// canonical JSON, so the `$tx` a node receives is the bytes that were
  /// signed.
  ///
  /// COMMIT DECIDES SUCCESS, NOT ERRORS. `$summary.errors` can be non-empty
  /// on a transaction that committed perfectly well - a node that voted late
  /// still lands in it. Reading it as the failure test makes a successful
  /// payment look failed, and the natural next move is to send it again.
  ///
  /// A node that answers with any status AND a parseable body has ANSWERED:
  /// the walk stops there, so the same rejected bytes are never offered to
  /// another node. Only no answer, or an unreadable one, moves on - and marks
  /// a later rejection [VarnirError.afterTransportFailure].
  ///
  /// [via] replaces the gateway list for this one call - the direct-to-node
  /// send of a tenant-tagged transfer, which enters at a chosen ledger node.
  Future<SubmitResult> submit(
    al.Transaction transaction, {
    List<String>? via,
  }) async {
    final String body;
    try {
      body = transaction.toString();
    } on ArgumentError catch (e) {
      throw validationError(
        'The transaction cannot be serialised: ${e.message}',
      );
    }
    return submitBody(body, via: via);
  }

  /// [submit] for an envelope already serialised to [body] - for a caller
  /// whose request bytes must match the reference's own envelope order
  /// (`{$tx, $sigs}`, social recovery), which upstream's
  /// [al.Transaction.toString] (`{$sigs, $tx}`) does not.
  Future<SubmitResult> submitBody(String body, {List<String>? via}) async {
    final targets = via ?? nodes;

    Object? lastError;
    var hadTransportFailure = false;
    for (final node in targets) {
      final al.LedgerResponse response;
      try {
        response = await _postLedger(node, body);
      } catch (e) {
        lastError = e;
        hadTransportFailure = true;
        continue;
      }

      // Not upstream's `committed`, which also requires no errors - see
      // above for why that is the wrong test here.
      final commit = response.summary.commit;
      if (commit != null && commit > 0) {
        return SubmitResult(
          umid: response.umid ?? '',
          createdStreams: [
            for (final stream in response.streams.created)
              if (stream.id.isNotEmpty) stream.id,
          ],
          responses: response.responses,
        );
      }

      // Committed nothing. NOW the errors array is the explanation.
      var message = response.errors.join('; ');
      if (message.isEmpty) {
        message = 'the ledger committed nothing and gave no reason';
      }
      throw VarnirError.rejection(
        message,
        afterTransportFailure: hadTransportFailure,
      );
    }

    throw VarnirError(
      VarnirErrorCode.nodeUnreachable,
      'no ledger node answered (tried ${targets.length}): $lastError - this is '
      'a transport failure, NOT a rejected transaction, and the transaction '
      'may or may not have landed',
      cause: lastError,
    );
  }

  /// One node's reply, read through upstream's [al.LedgerResponse].
  ///
  /// Not upstream's `Connection.sendTransaction`: that is one node, and it
  /// throws away the body of a non-2xx reply - which here is still an
  /// answer, and must stop the walk rather than be replayed to the next node.
  Future<al.LedgerResponse> _postLedger(String node, String body) async {
    final response = await _send(
      'POST',
      Uri.parse(node),
      body: body,
      headers: {'content-type': 'application/json'},
    );
    final Object? parsed;
    try {
      parsed = jsonDecode(_text(response));
    } on FormatException catch (e) {
      throw FormatException(
        '$node returned unreadable JSON (status ${response.statusCode}): ${e.message}',
      );
    }
    if (parsed is! Map) {
      throw FormatException(
        '$node returned JSON that is not a ledger response (status ${response.statusCode})',
      );
    }
    return al.LedgerResponse(parsed.cast<String, Object?>());
  }

  // ---- Gateway reads -------------------------------------------------------

  /// Reads a path from the first gateway that answers, as text.
  ///
  /// Text, not parsed, because minigate does not consistently answer in
  /// JSON: `/receipt/*` sends the bare text `Invalid UMID` with a 200.
  ///
  /// A 404 is an answer every gateway will repeat, so it stops the walk as a
  /// NOT_FOUND [VarnirError]. Anything else that fails moves on.
  Future<String> getRaw(String path) async {
    Object? lastError;
    for (final node in nodes) {
      try {
        return await getFrom(node, path);
      } on VarnirError catch (e) {
        if (e.code == VarnirErrorCode.notFound) rethrow;
        lastError = e;
      } catch (e) {
        lastError = e;
      }
    }
    throw VarnirError(
      VarnirErrorCode.nodeUnreachable,
      'no gateway answered for $path (tried ${nodes.length}): $lastError',
      cause: lastError,
    );
  }

  /// Reads a path from ONE named gateway - for the node-local routes (a pool
  /// claim, a deposit lookup) where "this gateway says no" is not the
  /// network's answer.
  Future<String> getFrom(String node, String path) async {
    final response = await _send('GET', _join(node, path));
    if (response.statusCode == 404) {
      throw VarnirError(VarnirErrorCode.notFound, '$path returned 404');
    }
    if (response.statusCode >= 400) {
      throw http.ClientException(
        '${_join(node, path)} returned ${response.statusCode}',
      );
    }
    return _text(response);
  }

  /// Reads a JSON document from the first gateway that answers.
  Future<Object?> getJson(String path) async {
    final raw = await getRaw(path);
    try {
      return jsonDecode(raw);
    } on FormatException catch (e) {
      throw validationError('$path returned unreadable JSON: ${e.message}');
    }
  }

  /// Reads a path, moving to the NEXT gateway on ANY non-2xx status too -
  /// unlike [getRaw], which stops at the first gateway that answers at all.
  ///
  /// Matches the reference's `gatewayGet`: a 2xx from any gateway wins; once
  /// every gateway has failed, the LAST one's outcome is reported - a
  /// [GatewayHttpError] carrying its status when it answered, or
  /// NODE_UNREACHABLE when it did not. So a 500-then-404 reads as 404 ("not
  /// found"), and a real outage after an earlier status still reads as an
  /// outage.
  ///
  /// Used only where the STATUS is the answer: `send`'s address lookup, where
  /// a 404 means "not a Varnir address".
  Future<String> getChecked(String path) async {
    final suffix = path.startsWith('/') ? path : '/$path';
    int? lastStatus;
    Object? lastError;
    for (final node in nodes) {
      try {
        final response = await _send('GET', _join(node, suffix));
        if (response.statusCode >= 200 && response.statusCode < 300) {
          return _text(response);
        }
        lastStatus = response.statusCode;
        lastError = 'gateway $suffix responded ${response.statusCode}';
      } catch (e) {
        lastStatus = null;
        lastError = e;
      }
    }
    if (lastStatus != null) {
      throw GatewayHttpError(
        lastStatus,
        'none of the ${nodes.length} gateways answered $suffix with success - '
        'the last responded $lastStatus',
      );
    }
    throw VarnirError(
      VarnirErrorCode.nodeUnreachable,
      'no gateway answered $suffix (tried ${nodes.length}): $lastError',
      cause: lastError,
    );
  }

  // ---- Gateway writes ------------------------------------------------------

  /// Posts [bodyText] to the first gateway that accepts it and returns the
  /// parsed answer - the write-side twin of [getRaw], for the gateway's own
  /// routes rather than the ledger's.
  Future<Object?> postJson(String path, String bodyText) async {
    Object? lastError;
    for (final node in nodes) {
      final String raw;
      try {
        raw = await _postTo(_join(node, path), bodyText);
      } catch (e) {
        lastError = e;
        continue;
      }
      try {
        return raw.isEmpty ? null : jsonDecode(raw);
      } on FormatException catch (e) {
        throw validationError('$path returned unreadable JSON: ${e.message}');
      }
    }
    throw VarnirError(
      VarnirErrorCode.nodeUnreachable,
      'no gateway answered for $path (tried ${nodes.length}): $lastError',
      cause: lastError,
    );
  }

  /// Posts the same body to EVERY gateway, succeeding if at least one
  /// accepts it.
  ///
  /// A resting order wants to reach every matcher, because whichever gateway
  /// ends up pairing it has to already hold it.
  Future<void> postAll(String path, String bodyText) async {
    Object? lastError;
    var accepted = false;
    for (final node in nodes) {
      try {
        await _postTo(_join(node, path), bodyText);
        accepted = true;
      } catch (e) {
        lastError = e;
      }
    }
    if (!accepted) {
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'no gateway accepted $path (tried ${nodes.length}): $lastError',
        cause: lastError,
      );
    }
  }

  Future<String> _postTo(Uri url, String bodyText) async {
    final response = await _send(
      'POST',
      url,
      body: bodyText,
      headers: {'content-type': 'application/json'},
    );
    if (response.statusCode >= 400) {
      throw http.ClientException('$url returned ${response.statusCode}', url);
    }
    return _text(response);
  }

  // ---- The API origin ------------------------------------------------------

  String _requireApiBase(String action) {
    final base = apiBaseUrl;
    if (base == null || base.isEmpty) {
      throw validationError(
        '$action talks to the Varnir API, but this client was built without '
        'one. Pass VarnirClientOptions.apiBaseUrl (scanner-web\'s origin) to '
        'use it',
      );
    }
    return base.endsWith('/') ? base.substring(0, base.length - 1) : base;
  }

  /// The API origin as a caller-facing prefix (no trailing slash).
  String apiOrigin(String action) => _requireApiBase(action);

  /// Issues one request against the API origin and returns its parsed JSON.
  ///
  /// [bodyText] is sent BYTE FOR BYTE as given: the signature covers this
  /// exact string, and a re-serialised object is not guaranteed to
  /// reproduce it. The mismatch would come back as a 401 that reads like a
  /// bad key.
  ///
  /// An unsigned GET sends NO HEADERS AT ALL, which keeps it a CORS "simple
  /// request"; a content-type alone would turn it into a preflight the route
  /// does not answer.
  Future<Object?> apiRequest(
    String action,
    String method,
    String path, {
    String? bodyText,
    Map<String, String> headers = const {},
  }) async {
    final base = _requireApiBase(action);
    final http.Response response;
    try {
      response = await _send(
        method,
        Uri.parse('$base$path'),
        body: bodyText,
        headers: headers,
      );
    } catch (e) {
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        '$method $path did not answer: $e',
        cause: e,
      );
    }
    if (response.statusCode >= 400) {
      // The server's own message carries the reason, and these routes are
      // scope-gated - so it is classified rather than wrapped, and a
      // permission refusal surfaces as SCOPE_DENIED.
      var message = _apiErrorMessage(_text(response));
      if (message.isEmpty) {
        message = '$method $path failed (HTTP ${response.statusCode})';
      }
      throw VarnirError.rejection(message);
    }
    if (_text(response).isEmpty) return null;
    try {
      return jsonDecode(_text(response));
    } on FormatException catch (e) {
      throw validationError(
        '$method $path returned unreadable JSON: ${e.message}',
      );
    }
  }

  /// POSTs [bodyText] to an API route and reports only the HTTP status, for
  /// a caller that decides by status. A network failure or timeout is a
  /// NODE_UNREACHABLE [VarnirError]; a missing API base is VALIDATION.
  Future<int> apiPostStatus(
    String action,
    String path,
    String bodyText,
    Map<String, String> headers, {
    Duration? timeout,
  }) async {
    final base = _requireApiBase(action);
    try {
      final response = await _send(
        'POST',
        Uri.parse('$base$path'),
        body: bodyText,
        headers: headers,
        timeout: timeout,
      );
      return response.statusCode;
    } catch (e) {
      throw VarnirError(
        VarnirErrorCode.nodeUnreachable,
        'POST $path did not answer: $e',
        cause: e,
      );
    }
  }

  static String _apiErrorMessage(String body) {
    try {
      final parsed = jsonDecode(body);
      if (parsed is Map && parsed['error'] is String) {
        return parsed['error'] as String;
      }
    } on FormatException {
      // Not JSON: no server message to classify.
    }
    return '';
  }

  /// One request against the API origin that reports what came back - the
  /// status, the body parsed as JSON (null when it is not JSON) and the
  /// `retry-after` header - whatever the status. A network failure throws
  /// as it came; a missing API base is VALIDATION.
  Future<({int status, Object? body, int? retryAfterMs})> apiCall(
    String action,
    String method,
    String path, {
    String? bodyText,
    Map<String, String> headers = const {},
  }) async {
    final base = _requireApiBase(action);
    final response = await _send(
      method,
      Uri.parse('$base$path'),
      body: bodyText,
      headers: headers,
    );
    Object? body;
    try {
      body = jsonDecode(_text(response));
    } on FormatException {
      body = null;
    }
    final retryAfter = num.tryParse(response.headers['retry-after'] ?? '');
    return (
      status: response.statusCode,
      body: body,
      retryAfterMs: retryAfter != null && retryAfter > 0
          ? (retryAfter * 1000).round()
          : null,
    );
  }

  /// Posts [bodyText] to ONE gateway and returns its answer, failing on a
  /// non-2xx status or no answer - for a write fanned out to every gateway
  /// whose answers each matter.
  Future<String> postTo(String node, String path, String bodyText) =>
      _postTo(_join(node, path), bodyText);

  /// GETs any absolute URL through this transport's HTTP client: the status,
  /// and the body parsed as JSON on a 2xx (else null). For reads of other
  /// hosts (TronGrid). A network failure throws.
  Future<({int status, Object? body})> getUrl(String url) async {
    final response = await _send('GET', Uri.parse(url));
    Object? body;
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        body = jsonDecode(_text(response));
      } on FormatException {
        body = null;
      }
    }
    return (status: response.statusCode, body: body);
  }

  // ---- The socket ----------------------------------------------------------

  Future<http.Response> _send(
    String method,
    Uri url, {
    String? body,
    Map<String, String> headers = const {},
    Duration? timeout,
  }) async {
    final request = http.Request(method, url);
    request.headers.addAll(headers);
    // bodyBytes, not body: the `body` setter appends "; charset=utf-8" to a
    // content-type, and would ADD one to a request that sent none.
    if (body != null) request.bodyBytes = utf8.encode(body);
    final streamed = await httpClient
        .send(request)
        .timeout(timeout ?? this.timeout);
    return http.Response.fromStream(streamed).timeout(timeout ?? this.timeout);
  }

  /// The body as UTF-8 whatever the content-type says: package:http falls
  /// back to latin-1 when no charset is named, which garbles any non-ASCII
  /// JSON.
  static String _text(http.Response response) =>
      utf8.decode(response.bodyBytes, allowMalformed: true);

  static Uri _join(String node, String path) {
    final base = node.endsWith('/') ? node.substring(0, node.length - 1) : node;
    return Uri.parse('$base$path');
  }
}

/// Percent-encodes a path segment exactly as JavaScript's
/// `encodeURIComponent` does.
///
/// Not `Uri.encodeComponent`'s cousins that leave ':' alone - and ':' is what
/// is at stake: the identity meta document is read at `<identity>:stream`,
/// the reference sends `%3Astream`, and the recorded vectors pin that.
String encodePathSegment(String value) {
  const unreserved =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*\'()';
  final out = StringBuffer();
  for (final byte in utf8.encode(value)) {
    final char = String.fromCharCode(byte);
    if (byte < 0x80 && unreserved.contains(char)) {
      out.write(char);
    } else {
      out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}
