// The fake transport the request, failover and read-back vectors share.
//
// It is an http.Client (package:http's MockClient), not a seam in the SDK:
// the URL building, headers and body serialisation under test are the REAL
// ones, and only the socket is replaced.
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:varnir/varnir.dart';

const vecIdentity =
    '3518a21e0e856e212dd79ab6e381d598388794c9b76f05258845fd2f07b4d256';
const vecOther =
    '9a1d4c0f7b23e8d6a5c4b3920e1f8d7c6b5a49382716f0e9d8c7b6a5948372f1';
const vecPrivateKey =
    '0xe01fea8a48e2854fdd0255c12b1d704967d9401f11c3f4980006ced8977574dc';
const vecPublicKey =
    '0x02a1633cafcc01ebfb6d78e39f687a1f0995c62fc95f51ead10a02ee0be551b5dc';
const vecGateway = 'https://gateway.test';
const vecApiBase = 'https://api.test';
const vecRegistryStream =
    'cfc6d4133fbe5ea99762c7b8dd9925074b158bf3ad24dc88cd2c5113f2dc02c0';
const vecTransferContract =
    '088067b4445fe980865ae3c7fcf20564580abe0ca3f08bf123719c4a75611d1f';
const vecKeysContract =
    'b6270b7200a7deefdd568a2cb174f5658af5756b021adc67a6dd7e958e8994c1';
const vecSwapContract =
    '0a1bfa700f4d0798442c985c6b677a2819e3c67250fda438bca377c4fb7dff29';
const vecAssignContract = 'assignownercontract';
const vecAddress = 'TLyqzVGLV1srkB7dToTAEqgDSfPtXRJZYH';
const vecVarnirAddress = 'TLa2f6VPqDgRE67v1736s7bJ8Ray5wYjU7';
const vecOrderExpire = 1800000000000;
const vecSpeedUmid =
    'c0ffee0000000000000000000000000000000000000000000000000000000000';
// vecPrivateKey's own on-wire public key, the authority a confirm checks.
const vecOwnWireKey =
    '0x02a7451395735369f2ecdfc829c0f774e88ef1303dfe5b2f04dbaab30a535dfdd6';

// The contracts the reference's testnet config carries, which the parity
// wave 0 vectors were recorded against, and the tenants placeholder the
// vectors pass as an endpoints override.
const vecRecoveryContract =
    '23e033bbba208de4a7ce51f27a23ee299909847ff0f5f4f4eb5445c379f2ce79';
const vecPlansContract =
    '76f193e869e21934868647c20411a7bf168eda74da82e4635e677e479ec35420';
const vecPlansConfig =
    '838429b38548b2847e0cc8e2f574c7cff0ef3af065e9289dc928851384dc08ab';
final vecTenantsContract = 'd' * 64;

/// The separate API key the useApiKey vectors attach.
final vecApiPrivateKey = '0x${'11' * 32}';

/// As a response fixture, answers that path 404 - how the gateway says an
/// address is not a Varnir wallet's.
const notFoundFixture = '__404__';

/// As a response fixture, records the request and then fails it at the
/// socket - the reference recorder's refusal, for a method whose vector
/// stops at a read.
const deadFixture = '__dead__';

/// The testnet ledger nodes the reference's default client reads.
const vecLedgerNodes = [
  'https://node1-testnet.varnir.site',
  'https://node2-testnet.varnir.site',
  'https://node3-testnet.varnir.site',
  'https://node4-testnet.varnir.site',
];

Map<String, dynamic> loadVectors(String name) {
  // Missing is a hard failure: a conformance suite that silently checks zero
  // cases is worse than none.
  final file = File('test/vectors/$name');
  if (!file.existsSync()) {
    throw StateError('golden vectors missing - run ./copy-vectors.sh');
  }
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

/// One request the SDK actually issued.
class Captured {
  Captured(
    this.verb,
    this.base,
    this.path,
    this.body,
    this.headers, [
    this.headerValues = const {},
  ]);
  final String verb;
  final String base;
  final String path;
  final String body;
  final List<String> headers;

  /// Header values, by lower-cased name.
  final Map<String, String> headerValues;

  @override
  String toString() => '$verb $path';
}

class Recorder {
  Recorder([Map<String, String> overrides = const {}]) {
    responses.addAll(overrides);
  }

  final List<Captured> requests = [];

  /// Answers a request before the fixtures do, when it returns non-null -
  /// for status codes, network failures and per-call ledger answers.
  Future<http.Response?> Function(http.Request request)? intercept;
  final Map<String, String> responses = {
    // A committed ledger answer, so a write reaches the end of its own method.
    '/': r'{"$summary":{"commit":1,"errors":[]},"$umid":"UMID-TEST"}',
    // An empty book: nothing reserved, nothing crosses.
    '/orders': '[]',
  };

  late final http.Client client = MockClient((request) async {
    final hook = intercept;
    if (hook != null) {
      final answer = await hook(request);
      if (answer != null) return answer;
    }
    var path = request.url.path;
    // A bare origin is "/" in JavaScript, which the vectors were recorded
    // through.
    if (path.isEmpty) path = '/';
    if (request.url.hasQuery) path += '?${request.url.query}';
    // The discriminator is the PATH prefix, exactly as the recorder does it.
    final base = path.startsWith('/api/') ? 'api' : 'gateway';
    final names = request.headers.keys.map((k) => k.toLowerCase()).toList()
      ..sort();
    requests.add(
      Captured(
        request.method,
        base,
        path,
        utf8.decode(request.bodyBytes),
        names,
        {for (final h in request.headers.entries) h.key.toLowerCase(): h.value},
      ),
    );

    var answer = respond(path);
    if (answer == deadFixture) {
      throw http.ClientException('recorded', request.url);
    }
    var status = 200;
    if (answer == notFoundFixture) {
      status = 404;
      answer = '{"error":"not found"}';
    }
    return http.Response.bytes(
      utf8.encode(answer),
      status,
      headers: {'content-type': 'application/json'},
    );
  });

  /// Exact path first, then the longest configured prefix. "/" is matched
  /// only exactly, since it prefixes everything.
  String respond(String path) {
    final exact = responses[path];
    if (exact != null) return exact;
    var best = '';
    String? found;
    for (final entry in responses.entries) {
      if (entry.key.length > 1 &&
          path.startsWith(entry.key) &&
          entry.key.length > best.length) {
        best = entry.key;
        found = entry.value;
      }
    }
    return found ?? '{}';
  }

  /// Drops what has been captured so far - for a method that needs another
  /// one to have run first.
  void reset() => requests.clear();
}

VarnirClient vectorClient(
  Recorder rec, {
  String identity = vecIdentity,
  String? apiBaseUrl = vecApiBase,
}) => VarnirClient(
  VarnirClientOptions(
    identity: identity,
    privateKey: vecPrivateKey,
    gateways: const [vecGateway],
    // An on-ledger transfer first reads this identity's own stream from the
    // ledger nodes (tag-free fees, B7), as the reference does.
    ledgerNodes: vecLedgerNodes,
    apiBaseUrl: apiBaseUrl,
    transferContract: vecTransferContract,
    keysContract: vecKeysContract,
    swapContract: vecSwapContract,
    assignOwnerContract: vecAssignContract,
    recoveryContract: vecRecoveryContract,
    tenantsContract: vecTenantsContract,
    plansContract: vecPlansContract,
    plansConfig: vecPlansConfig,
    tokenRegistryStream: vecRegistryStream,
    httpClient: rec.client,
  ),
);

/// Runs [body] and swallows a [VarnirError] - for vectors that only care
/// which requests were issued before the method gave up.
Future<void> tolerate(Future<Object?> Function() body) async {
  try {
    await body();
  } on VarnirError {
    // The request record is what is under test.
  }
}
