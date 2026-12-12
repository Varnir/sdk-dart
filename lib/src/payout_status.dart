// THE ONE place a transaction's status is turned into words. Ported from the
// reference's payout-status.ts, so a payout can never read "Confirmed" in one
// client and "Failed" in another.
//
// TWO SEPARATE IDEAS, deliberately not merged: the row's `status` says whether
// the LEDGER transaction committed; a withdrawal's `outcome` says what happened
// to the L1 payout ('sent', 'failed-on-chain', 'failed-before-inclusion'). A
// failed outcome is ALWAYS refunded in full, so it reads "Failed — refunded".

/// The label of every refunded payout failure.
const String failedRefundedLabel = 'Failed — refunded';

/// The label of a payout the network refused, waiting out its refund delay.
const String awaitingRefundLabel = 'Awaiting refund';

const String _refused =
    'The network refused this send to the recipient address (for example, a contract that does not accept coin sends)';

/// Whether [v] is one of Varnir.ConfirmWithdraw's recorded outcomes.
bool isPayoutOutcome(Object? v) =>
    v == 'sent' || v == 'failed-on-chain' || v == 'failed-before-inclusion';

/// What one transaction's status reads as.
class PayoutStatusView {
  const PayoutStatusView({
    required this.tone,
    required this.label,
    this.detail,
    required this.isFinal,
  });

  /// pending, confirmed, failed, held or cancelled.
  final String tone;

  /// The headline badge text.
  final String label;

  /// One plain sentence for a detail page, or null.
  final String? detail;

  /// Nothing about it will change any more (stop polling). `final` in the
  /// reference's JSON.
  final bool isFinal;

  Map<String, Object?> toJson() => {
    'tone': tone,
    'label': label,
    'detail': detail,
    'final': isFinal,
  };
}

/// The words for a transaction: [status] is "pending", "confirmed" or
/// "failed"; [outcome] a withdrawal's recorded outcome; [kind]
/// "withdrawal" makes a bare failure read as refunded; [hold] the
/// new-recipient hold's state ("held", "released", "released-early",
/// "cancelled").
PayoutStatusView payoutStatus({
  required String status,
  String? outcome,
  String? kind,
  String? hold,
  String? refundAt,
}) {
  if (hold == 'held') {
    return const PayoutStatusView(
      tone: 'held',
      label: 'Held',
      detail:
          'The first payment to a new recipient waits 24 hours. Nothing has been sent yet.',
      isFinal: false,
    );
  }
  if (hold == 'cancelled') {
    return const PayoutStatusView(
      tone: 'cancelled',
      label: 'Cancelled',
      detail: 'Cancelled while held. Nothing was sent.',
      isFinal: true,
    );
  }
  // refundAt: the network refused the payout at the gas estimate; when it is
  // refunded, as the reader should see it.
  if (refundAt != null && refundAt.isNotEmpty) {
    if (outcome == 'failed-on-chain' ||
        outcome == 'failed-before-inclusion' ||
        status == 'failed') {
      return const PayoutStatusView(
        tone: 'failed',
        label: failedRefundedLabel,
        detail:
            '$_refused, so the full amount was refunded to your balance and Varnir covered any network fee. Recorded on the ledger.',
        isFinal: true,
      );
    }
    if (status == 'confirmed' || outcome == 'sent') {
      return const PayoutStatusView(
        tone: 'confirmed',
        label: 'Confirmed',
        isFinal: true,
      );
    }
    return PayoutStatusView(
      tone: 'held',
      label: awaitingRefundLabel,
      detail:
          '$_refused. Varnir keeps re-checking it; if it is still refused at $refundAt, the full amount is refunded to your balance automatically.',
      isFinal: false,
    );
  }
  if (outcome == 'failed-on-chain') {
    return const PayoutStatusView(
      tone: 'failed',
      label: failedRefundedLabel,
      detail:
          'The payout was included on chain but failed. The full amount was refunded to your balance and Varnir covered the network fee. Recorded on the ledger.',
      isFinal: true,
    );
  }
  if (outcome == 'failed-before-inclusion') {
    return const PayoutStatusView(
      tone: 'failed',
      label: failedRefundedLabel,
      detail:
          'The payout never made it into a block (cancelled or expired). The full amount was refunded to your balance. Recorded on the ledger.',
      isFinal: true,
    );
  }
  if (status == 'failed') {
    return kind == 'withdrawal'
        ? const PayoutStatusView(
            tone: 'failed',
            label: failedRefundedLabel,
            detail: 'The payout failed and the full amount was refunded.',
            isFinal: true,
          )
        : const PayoutStatusView(
            tone: 'failed',
            label: 'Failed',
            isFinal: true,
          );
  }
  if (status == 'confirmed' || outcome == 'sent') {
    return const PayoutStatusView(
      tone: 'confirmed',
      label: 'Confirmed',
      isFinal: true,
    );
  }
  return const PayoutStatusView(
    tone: 'pending',
    label: 'Pending',
    isFinal: false,
  );
}
