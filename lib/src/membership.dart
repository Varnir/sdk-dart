part of 'client.dart';

final RegExp _tenantIdPattern = RegExp(r'^[0-9a-f]{64}$');

extension VarnirMembership on VarnirClient {
  /// Leaves a tenancy: Varnir.Tenants `leave` clears this identity's
  /// membership record (`tm`), whichever tenant wrote it, signed with this
  /// identity's own key and nothing from the tenant - a user never needs the
  /// tenant's help to leave.
  ///
  /// [tenantId] (64 lowercase hex) names the tenant as `$r.tenant`: the
  /// ledger then refuses unless the record is that tenant's.
  ///
  /// `alreadyLeft: true` (umid null) when the ledger answers that this
  /// identity holds no membership record - the outcome of a resend after a
  /// lost reply, or of an identity that never joined. Any other refusal
  /// throws. Leaving does not clear markets eligibility (`el`).
  Future<({String? umid, bool alreadyLeft})> leaveTenant({
    String? tenantId,
  }) async {
    if (tenantId != null && !_tenantIdPattern.hasMatch(tenantId)) {
      throw validationError(
        'leaveTenant: tenantId must be the 64-character lowercase hex id of '
        'the tenant master stream.',
      );
    }
    if (tenantId == identity) {
      throw validationError(
        'leaveTenant: tenantId names this identity, not a tenant master.',
      );
    }
    final contract = tenantsContract;
    if (contract == null || contract.isEmpty) {
      throw validationError(
        "leaveTenant needs the Varnir.Tenants contract id, which this client "
        'was not given. Pass VarnirClientOptions.tenantsContract',
      );
    }
    final SubmitResult result;
    try {
      result = await transport.submit(
        _signed({
          r'$contract': VarnirClient.contractRef(contract),
          r'$namespace': namespace,
          r'$entry': 'leave',
          // The only input: leaving locks this identity's stream and nothing
          // shared.
          r'$i': {
            'owner': {r'$stream': identity},
          },
          // Read-only, and only when the caller names the tenant.
          r'$r': {'tenant': ?tenantId},
          r'$expire': _expire(),
        }),
      );
    } on VarnirError catch (e) {
      // Varnir.Tenants runLeave's exact words for "no record at all".
      if (e.code != VarnirErrorCode.nodeUnreachable &&
          RegExp(
            'holds no membership record: there is nothing to leave',
          ).hasMatch(e.message)) {
        return (umid: null, alreadyLeft: true);
      }
      rethrow;
    }
    if (result.umid.isEmpty) {
      throw VarnirError(
        VarnirErrorCode.outcomeUnknown,
        'The ledger accepted the leave but returned no transaction id to '
        'track it by.',
      );
    }
    return (umid: result.umid, alreadyLeft: false);
  }
}
