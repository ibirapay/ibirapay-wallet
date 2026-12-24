import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'base58.dart';
import 'wallet_seed.dart';

/// The SecretStore key of the 12 words: what makes a wallet exist on this device.
const walletWordsKey = 'wallet.words';

/// The Spark credential the app stores when its wallet was derived from the 12 words: `entropy:` + 64 hex. An older till
/// (or one that typed its own Spark seed) stores the words themselves.
const sparkEntropyPrefix = 'entropy:';

/// What ONE 12-word wallet gives the app: the Spark key, and the PUBLIC Polygon, Solana and Liquid addresses.
/// The USDT/USDC keys are derived to read the addresses and dropped; they are never stored. The Liquid address is
/// the same string the till shows and ops pins at DePix (docs/LIQUID-ADDRESS.md in ~/src/ibirapay-pdv) — the shop
/// has ONE receiving address per rail, derived from the same words everywhere.
class DerivedWallet {
  const DerivedWallet({required this.sparkCredential, required this.polygon, required this.solana, required this.liquid});
  final String sparkCredential;
  final String polygon;
  final String solana;
  final String liquid;
}

Future<DerivedWallet> deriveWallet(List<String> words) async {
  final seed = mnemonicToSeed(words);
  Uint8List? solKey;
  Uint8List? spark;
  try {
    final evm = deriveEvm(seed); // m/44'/60'/0'/0/0: the address MetaMask shows for these words
    solKey = slip10Ed25519(seed, const [44, 501, 0, 0]); // the address Phantom shows
    final pub = await (await Ed25519().newKeyPairFromSeed(solKey)).extractPublicKey();
    spark = sparkEntropy(seed);
    return DerivedWallet(
      sparkCredential: '$sparkEntropyPrefix${_hex(spark)}',
      polygon: evm.address,
      solana: base58Encode(pub.bytes),
      liquid: liquidAddress(seed), // m/84'/1776'/0'/0/0 + SLIP-0077: what DePix pays and the till shows
    );
  } finally {
    wipe(seed);
    if (solKey != null) wipe(solKey);
    if (spark != null) wipe(spark);
  }
}

/// The 32 key bytes of an `entropy:` credential, or null when [credential] is not one (or is malformed).
Uint8List? sparkEntropyFromCredential(String credential) {
  if (!credential.startsWith(sparkEntropyPrefix)) return null;
  final h = credential.substring(sparkEntropyPrefix.length);
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(h)) return null;
  return Uint8List.fromList([for (var i = 0; i < 64; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
}

String _hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
