// The README's quick start, kept compiling by `dart analyze`.
import 'package:varnir/varnir.dart';

Future<void> main() async {
  // A new identity: generate a key and onboard it. Keep privateKey secret -
  // it never leaves this process.
  final key = generateKey(); // ml-dsa-65
  final client = await VarnirClient.onboard(
    VarnirClientOptions(
      privateKey: key.privateKey,
      gateways: ['https://gateway.example'],
      onboardContract: '<onboard contract id>',
      transferContract: '<transfer contract id>',
      tokenRegistryStream: '<token registry stream id>',
    ),
  );
  print('identity ${client.identity}');

  // Send 1.5 TRX. To a Varnir identity or wallet this settles on the ledger
  // instantly and gas-free; to any other address it is an L1 withdrawal.
  final sent = await client.send(
    chain: 'niles',
    to: '<address or identity>',
    amount: '1.5',
  );
  if (sent.held) {
    print('held for a co-signature: proposal ${sent.proposalId}');
  } else {
    print('settled on ${sent.settledOn}: ${sent.umid}');
  }
}
