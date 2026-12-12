/// The Varnir SDK for Dart: identities, transfers, ledger keys, wallets,
/// invoices and the exchange, on an Activeledger backend.
///
/// Signing and key handling come from the upstream `activeledger` package;
/// this library builds Varnir's transactions and reads on top of it.
library;

// The envelope buildSwap returns and signSwap/submitSwap take.
export 'package:activeledger/activeledger.dart' show Transaction;

export 'src/address.dart'
    show assertValidL1Address, isValidL1Address, l1AddressProblem;
export 'src/address_lookalike.dart';
export 'src/amounts.dart';
export 'src/bitcoin.dart';
export 'src/client.dart'
    hide
        KnownHolds,
        claimedWalletReadDelays,
        createdStreamRetryDelays,
        invoiceNodeReadOverride,
        invoiceNowMs,
        invoiceRegisterRetries,
        invoiceRegisterRetryDelay,
        invoiceWalletRetryDelay,
        knownHoldsCap,
        knownHoldsOf,
        recoveryNowMs,
        walletCheckRetryDelay,
        withdrawalSpeedRetryDelay;
export 'src/entry_node.dart';
export 'src/errors.dart';
export 'src/invoice_tenancy.dart';
export 'src/invoices.dart' hide invoiceIntOf;
export 'src/keys.dart';
export 'src/markets_access.dart';
export 'src/networks.dart';
export 'src/node_read.dart' hide askEachNode;
export 'src/order_proposals.dart';
export 'src/payout_status.dart';
export 'src/plan_limits.dart';
export 'src/signed_message.dart';
export 'src/tenant_tag.dart';
export 'src/transactions.dart';
export 'src/transport.dart';
export 'src/wallet_check.dart';
export 'src/webhooks.dart';
export 'src/withdrawal_hold.dart';
