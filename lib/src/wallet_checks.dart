part of 'client.dart';

/// How long checkWallet waits between "hold placed" and "the backend sees
/// it" retries. Mutable only so tests can shorten it; not exported.
Duration walletCheckRetryDelay = const Duration(milliseconds: 1500);

extension VarnirWalletChecks on VarnirClient {
  /// The flow's view of this client. Checks are owner-only: the hold is a
  /// Varnir.Plans owner entry, so it and every check request are signed with
  /// this identity's own key - never a key attached with useApiKey.
  wc.WalletCheckContext _walletCheckContext(String method) =>
      wc.WalletCheckContext(
        identity: identity,
        retryDelay: walletCheckRetryDelay,
        request: (verb, path, {bodyText}) => transport.apiCall(
          method,
          verb,
          path,
          bodyText: bodyText,
          headers: {
            if (bodyText != null) 'content-type': 'application/json',
            // Signed over this request's own method, path and query, so a
            // signature cannot be replayed against another report or read.
            ..._apiAuthHeaders('$verb $path', bodyText ?? '', ownKey: true),
          },
        ),
        submitHold: (owner) async {
          final result = await _submitTracked({
            r'$contract': VarnirClient.contractRef(plansContract!),
            r'$namespace': namespace,
            r'$entry': 'holdService',
            // Exactly what Varnir.Plans runHoldService reads off $i.owner.
            r'$i': {
              'owner': {r'$stream': identity, ...owner},
            },
            r'$o': <String, Object?>{},
            r'$r': {'config': plansConfig!},
            r'$expire': _expire(),
          }, 'credit hold');
          return result.umid;
        },
      );

  /// Checks a TRON wallet before you pay it: reads its recent history from
  /// this host (TronGrid, keyless, paced; the scanner's signed proxy when
  /// TronGrid rate-limits), pays with a Varnir.Plans credit hold signed by
  /// this identity's own key, and returns the report with its Safety Score.
  ///
  /// IDEMPOTENT BY `ref`: every error after the quote carries `ref`, and
  /// checkWallet(CheckWalletOptions(address: ..., ref: err.ref)) resumes that
  /// same check and never charges twice.
  ///
  /// Errors are [wc.WalletCheckError] subclasses with retry guidance;
  /// VALIDATION for bad options, before anything is sent; a cancelled check
  /// throws [wc.WalletCheckCancelled]. CHECK_NOT_ENABLED before anything is
  /// sent when [VarnirClientOptions.plansContract] and
  /// [VarnirClientOptions.plansConfig] are not both set.
  ///
  /// The Safety Score is an internal indicator, not a regulated risk rating
  /// or financial advice; show the result's `disclaimer` with it.
  ///
  /// NOT PINNED past its first request (the quote): see wallet_check.dart.
  Future<WalletCheckResult> checkWallet(CheckWalletOptions options) async {
    if (options.cancellation?.isCancelled ?? false) {
      throw const wc.WalletCheckCancelled();
    }
    if (!wc.plansConfigured(plansContract, plansConfig)) {
      throw WalletCheckNotEnabledError(
        'Wallet checks are not set up for this network: '
        'VarnirClientOptions.plansContract and plansConfig (Varnir.Plans and '
        'its config stream) are needed.',
      );
    }
    return wc.runWalletCheck(
      _walletCheckContext('checkWallet'),
      options,
      defaultFetch: transport.getUrl,
    );
  }

  /// The price of a check and its ref, without reading the chain or holding
  /// anything. Owner-signed, so it says whether the check would be free.
  /// [size], [multisig] and [premium] are Deep dive options.
  Future<WalletCheckQuote> quoteWalletCheck({
    String depth = 'basic',
    String size = 'small',
    bool multisig = false,
    bool premium = false,
  }) => wc.quoteWalletCheck(
    _walletCheckContext('quoteWalletCheck'),
    depth: depth,
    size: size,
    multisig: multisig,
    premium: premium,
  );

  /// "My checks", newest first, without report bodies. Page with
  /// `nextCursor`. [limit] is 1 to 50.
  Future<WalletCheckPage> listWalletChecks({int limit = 20, String? cursor}) =>
      wc.listWalletChecks(
        _walletCheckContext('listWalletChecks'),
        limit: limit,
        cursor: cursor,
      );

  /// One of this identity's checks with its report, or null when there is
  /// none (another identity's check is null too).
  Future<WalletCheckResult?> getWalletCheck(String id) =>
      wc.getWalletCheck(_walletCheckContext('getWalletCheck'), id);

  /// Turns a check's share link on (a new link replaces the old). The token
  /// is returned once. Only verified, complete reports can be shared.
  Future<WalletCheckShare> shareWalletCheck(String id) =>
      wc.shareWalletCheck(_walletCheckContext('shareWalletCheck'), id);

  /// Turns a check's share link off.
  Future<void> revokeWalletCheckShare(String id) => wc.revokeWalletCheckShare(
    _walletCheckContext('revokeWalletCheckShare'),
    id,
  );
}
