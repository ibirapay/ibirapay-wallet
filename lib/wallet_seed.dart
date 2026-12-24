import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'bip39_words.dart';
import 'blech32.dart';

class WalletError implements Exception {
  WalletError(this.message);

  final String message;

  @override
  String toString() => message;
}

final _curve = ECCurve_secp256k1();
final _wordIndexes = {for (var i = 0; i < bip39English.length; i++) bip39English[i]: i};
const _base58Alphabet = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

void wipe(Uint8List b) => b.fillRange(0, b.length, 0);

/// Dart Strings cannot be wiped, so keep the returned words only for display or backup.
List<String> newMnemonic() {
  final random = Random.secure();
  final entropy = Uint8List.fromList(List.generate(16, (_) => random.nextInt(256)));
  try {
    return entropyToMnemonic(entropy);
  } finally {
    wipe(entropy);
  }
}

List<String> entropyToMnemonic(Uint8List entropy) {
  if (entropy.length != 16 && entropy.length != 32) throw WalletError('entropia deve ter 16 ou 32 bytes');
  final checksumBits = entropy.length * 8 ~/ 32;
  final checksum = _sha256(entropy)[0];
  final words = <String>[];
  var value = 0;
  var bits = 0;
  for (final byte in entropy) {
    value = (value << 8) | byte;
    bits += 8;
    if (bits >= 11) {
      bits -= 11;
      words.add(bip39English[(value >> bits) & 0x7ff]);
    }
  }
  value = (value << checksumBits) | (checksum >> (8 - checksumBits));
  bits += checksumBits;
  while (bits >= 11) {
    bits -= 11;
    words.add(bip39English[(value >> bits) & 0x7ff]);
  }
  return words;
}

bool validMnemonic(List<String> words) {
  if (words.length != 12 && words.length != 24) return false;
  var value = 0;
  var bits = 0;
  final bytes = <int>[];
  for (final word in words) {
    final index = _wordIndexes[word];
    if (index == null) return false;
    value = (value << 11) | index;
    bits += 11;
    while (bits >= 8) {
      bits -= 8;
      bytes.add((value >> bits) & 0xff);
    }
  }
  final checksumBits = words.length ~/ 3;
  final entropy = Uint8List.fromList(bytes.take((words.length * 11 - checksumBits) ~/ 8).toList());
  final expected = _sha256(entropy)[0] >> (8 - checksumBits);
  final actual = value & ((1 << checksumBits) - 1);
  wipe(entropy);
  return actual == expected;
}

/// The English BIP39 words are already NFKD ASCII. The passphrase is encoded as supplied.
Uint8List mnemonicToSeed(List<String> words, {String passphrase = ''}) {
  if (!validMnemonic(words)) throw WalletError('frase de recuperação inválida');
  final password = Uint8List.fromList(utf8.encode(words.join(' ')));
  final salt = Uint8List.fromList(utf8.encode('mnemonic$passphrase'));
  try {
    final derivator = PBKDF2KeyDerivator(HMac(SHA512Digest(), 128))..init(Pbkdf2Parameters(salt, 2048, 64));
    return derivator.process(password);
  } finally {
    wipe(password);
    wipe(salt);
  }
}

/// Derives and serializes an xpub. Hardened path components have bit 31 set.
String bip32Xpub(Uint8List seed, List<int> path) {
  var node = _master(seed);
  try {
    for (final index in path) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    return _serializeXpub(node.publicKey, node.chainCode, node.depth, node.parentFingerprint, node.childNumber);
  } finally {
    node.wipeSecrets();
  }
}

({String address, String accountXpub}) deriveEvm(Uint8List seed) {
  var node = _master(seed);
  try {
    for (final index in const [0x8000002c, 0x8000003c, 0x80000000]) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    final accountXpub = _serializeXpub(
      node.publicKey,
      node.chainCode,
      node.depth,
      node.parentFingerprint,
      node.childNumber,
    );
    for (final index in const [0, 0]) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    return (address: evmAddress(node.publicKey), accountXpub: accountXpub);
  } finally {
    node.wipeSecrets();
  }
}

/// The secp256k1 key of m/44'/60'/0'/0/0, the one behind the address [deriveEvm] returns. Only for signing a send: the caller wipes it.
Uint8List deriveEvmPrivateKey(Uint8List seed) {
  var node = _master(seed);
  try {
    for (final index in const [0x8000002c, 0x8000003c, 0x80000000, 0, 0]) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    return Uint8List.fromList(node.privateKey);
  } finally {
    node.wipeSecrets();
  }
}

Uint8List keccak256(Uint8List data) => _keccak(data);

/// SLIP-0010 ed25519 child key (32 bytes) at [path]. Every step is hardened: ed25519 has no public derivation, so a Solana
/// address can be kept on the till but never an xpub.
Uint8List slip10Ed25519(Uint8List seed, List<int> path) {
  var node = _hmacSha512(Uint8List.fromList(utf8.encode('ed25519 seed')), seed);
  try {
    for (final index in path) {
      if (index < 0 || index >= 0x80000000) throw WalletError('índice de derivação inválido');
      final data = Uint8List(37)..setRange(1, 33, node.sublist(0, 32));
      ByteData.sublistView(data).setUint32(33, index | 0x80000000);
      final next = _hmacSha512(node.sublist(32), data);
      wipe(data);
      wipe(node);
      node = next;
    }
    return Uint8List.fromList(node.sublist(0, 32));
  } finally {
    wipe(node);
  }
}

/// The 32 bytes the Spark wallet is built from: HMAC-SHA512 over the BIP39 seed under a fixed domain tag. Another tag
/// gives an unrelated key, so the till can hold this one without holding what derives the USDT/USDC addresses.
Uint8List sparkEntropy(Uint8List seed) {
  final out = _hmacSha512(Uint8List.fromList(utf8.encode('ibirapay/spark/v1')), seed);
  try {
    return Uint8List.fromList(out.sublist(0, 32));
  } finally {
    wipe(out);
  }
}

/// The wallet's Liquid receiving address — the SAME string the till shows in Banco and the one ops pins at DePix.
/// The spec is docs/LIQUID-ADDRESS.md in ~/src/ibirapay-pdv; this is that spec, and the vector in
/// test/wallet_seed_test.dart is the one that spec proved against our own elementsd (importblindingkey accepted the
/// pair; a wrong key is refused with -5). m/84'/1776'/0'/0/0 stays pinned forever: till, wallet app and DePix must
/// derive the same string, and the blech32 encoder is the byte-identical one from the till (lib/blech32.dart).
/// The blinding key is the SLIP-0077 key of the script (owner 2026-11-20), NOT the spending key: the spending key
/// stays the only thing that can move the money, while a viewing server can be handed the blinder alone.
/// [blinder] is the SLIP-0077 private key of index 0's script: the send path blinds its own change output with it
/// (liquid_send_flow.dart). Since app delta #4 it never travels to the gate (the gate opens outputs with the chain's
/// registered master), and the app never shows it or stores it.
({String address, String blinder}) liquidAccount(Uint8List seed) {
  final program = _liquidProgram(seed);
  final script = Uint8List(22)
    ..[0] = 0x00
    ..[1] = 0x14
    ..setRange(2, 22, program);
  final master = _slip77Master(seed);
  try {
    final blinder = _slip77Blinder(master, script);
    try {
      final scalar = _bytesToBigInt(blinder);
      if (scalar == BigInt.zero || scalar >= _curve.n) throw WalletError('derivação SLIP-77 inválida');
      final point = _curve.G * scalar;
      return (address: blech32Encode('lq', 0, point!.getEncoded(true), program), blinder: _hexOf(blinder));
    } finally {
      wipe(blinder);
    }
  } finally {
    wipe(master);
  }
}

String _hexOf(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

String liquidAddress(Uint8List seed) => liquidAccount(seed).address;

/// The xpub of the Liquid ACCOUNT node m/84'/1776'/0' — what the gate's chain registry holds (it derives m/0/index
/// from it). Public material only: it can see the scripts, never move the money.
String liquidAccountXpub(Uint8List seed) => bip32Xpub(seed, const [0x80000054, 0x800006f0, 0x80000000]);

/// An ECDSA signature by the Liquid ACCOUNT key (m/84'/1776'/0', the key of [liquidAccountXpub]) over the 32-byte
/// [digest]: RFC 6979 (deterministic), low-S, strict DER, lowercase hex. It proves to the gate's /chain/register that
/// we hold the xpub's PRIVATE key (anti-squatting), and is checked against the xpub's own key before it is returned.
String liquidAccountSignDerHex(Uint8List seed, Uint8List digest) {
  if (digest.length != 32) throw WalletError('digest inválido');
  var node = _master(seed);
  try {
    for (final index in const [0x80000054, 0x800006f0, 0x80000000]) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    final d = _bytesToBigInt(node.privateKey);
    final key = ECPrivateKey(d, _curve);
    final sig = (ECDSASigner(null, HMac(SHA256Digest(), 64))..init(true, PrivateKeyParameter(key))).generateSignature(digest) as ECSignature;
    final s = sig.s > (_curve.n >> 1) ? _curve.n - sig.s : sig.s;
    final low = ECSignature(sig.r, s);
    final ok = (ECDSASigner(null, HMac(SHA256Digest(), 64))..init(false, PublicKeyParameter(ECPublicKey(_curve.curve.decodePoint(node.publicKey), _curve))))
        .verifySignature(digest, low);
    if (!ok) throw WalletError('assinatura inválida');
    Uint8List derInt(BigInt v) {
      var b = _bigIntBytes(v, (v.bitLength + 7) ~/ 8);
      if (b[0] & 0x80 != 0) b = Uint8List.fromList([0, ...b]);
      return Uint8List.fromList([0x02, b.length, ...b]);
    }

    final body = [...derInt(low.r), ...derInt(low.s)];
    return _hexOf(Uint8List.fromList([0x30, body.length, ...body]));
  } finally {
    node.wipeSecrets();
  }
}

/// The SLIP-0077 master blinding key in lowercase hex (the gate's `mbk`). Whoever holds it can UNBLIND every
/// output of the wallet (see amounts), not spend them: the gate receives it on /chain/register by owner decision.
String slip77MasterHex(Uint8List seed) {
  final m = _slip77Master(seed);
  try {
    return _hexOf(m);
  } finally {
    wipe(m);
  }
}

/// hex(compressed_pubkey(33) || chain_code(32)) of an xpub: the KEY MATERIAL the gate's proofs and keys hash —
/// encoding-independent, the same bytes `LiquidChain::key_material_hex` gives on the gate.
String xpubKeyMaterialHex(String xpub) {
  final node = _parseXpub(xpub);
  try {
    return '${_hexOf(node.publicKey)}${_hexOf(node.chainCode)}';
  } finally {
    node.wipeSecrets();
  }
}

/// The receive address of external index [index] under the account xpub, blinded with the SLIP-0077 key of its
/// own script under [mbkHex]: m/84'/1776'/0'/0/[index]. Index 0 is [liquidAddress] — the app's one receive address
/// (app delta #5: derived here, never asked of the gate).
String liquidAddressAt(String accountXpub, String mbkHex, int index) => liquidAccountAt(accountXpub, mbkHex, index).address;

/// [liquidAddressAt] plus the SLIP-0077 blinder of that address's script, in lowercase hex. Like [liquidAccount]'s
/// blinder: never stored, never shown, never sent. Index 0 is exactly [liquidAccount].
({String address, String blinder}) liquidAccountAt(String accountXpub, String mbkHex, int index) {
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(mbkHex)) throw WalletError('chave de blinding inválida');
  var node = _parseXpub(accountXpub);
  try {
    for (final i in [0, index]) {
      final next = _publicChild(node, i);
      node.wipeSecrets();
      node = next;
    }
    final program = RIPEMD160Digest().process(_sha256(node.publicKey));
    final script = Uint8List(22)
      ..[0] = 0x00
      ..[1] = 0x14
      ..setRange(2, 22, program);
    final master = Uint8List.fromList([for (var i = 0; i < 64; i += 2) int.parse(mbkHex.substring(i, i + 2), radix: 16)]);
    final blinder = _slip77Blinder(master, script);
    try {
      final scalar = _bytesToBigInt(blinder);
      if (scalar == BigInt.zero || scalar >= _curve.n) throw WalletError('derivação SLIP-77 inválida');
      return (address: blech32Encode('lq', 0, (_curve.G * scalar)!.getEncoded(true), program), blinder: _hexOf(blinder));
    } finally {
      wipe(blinder);
      wipe(master);
    }
  } finally {
    node.wipeSecrets();
  }
}

/// The P2WPKH scriptPubKey behind [liquidAddress] — the plan's `script_pubkey` for every input
/// (docs/LIQUID-SEND.md §6: v1 only spends coins sent to the receiving address itself). It is the
/// same 0x00 0x14 + program bytes the blech32 string encodes, so the address and the plan can
/// never disagree about what is being signed for.
String liquidScriptPubKeyHex(Uint8List seed) => '0014${_hexOf(_liquidProgram(seed))}';

/// The WIF of m/84'/1776'/0'/0/0 — the plan's `private_key`, one per input (§6). Prefix 0x80 is
/// Liquid v1's WIF prefix AND the only prefix the crate's WifKey::from_wif accepted in the lab
/// (the regtest `dumpprivkey` dumps are 0x80 too); 0x01 marks the compressed key, which is what
/// the P2WPKH program commits to. A String cannot be wiped: keep it only as long as the plan needs it.
String liquidPrivateKeyWif(Uint8List seed) {
  var node = _master(seed);
  try {
    for (final index in const [0x80000054, 0x800006f0, 0x80000000, 0, 0]) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    final payload = Uint8List(34)
      ..[0] = 0x80
      ..setRange(1, 33, node.privateKey)
      ..[33] = 0x01;
    try {
      return _base58CheckEncode(payload);
    } finally {
      wipe(payload);
    }
  } finally {
    node.wipeSecrets();
  }
}

/// HASH160 of the m/84'/1776'/0'/0/0 key: the P2WPKH witness program, unchanged by the 11-20 blinder switch.
Uint8List _liquidProgram(Uint8List seed) {
  var node = _master(seed);
  try {
    for (final index in const [0x80000054, 0x800006f0, 0x80000000, 0, 0]) {
      final next = _privateChild(node, index);
      node.wipeSecrets();
      node = next;
    }
    final pub = node.publicKey;
    return RIPEMD160Digest().process(_sha256(pub));
  } finally {
    node.wipeSecrets();
  }
}

/// SLIP-0077 master blinding key, verbatim from the spec: an SLIP-0021 node under the label "SLIP-0077", under a
/// root keyed by "Symmetric key seed". The seed is the BIP-39 seed — same 12 words as every other rail.
Uint8List _slip77Master(Uint8List seed) {
  final root = _hmacSha512(Uint8List.fromList(utf8.encode('Symmetric key seed')), seed);
  try {
    final node = _hmacSha512(Uint8List.sublistView(root, 0, 32), Uint8List.fromList([0, ...utf8.encode('SLIP-0077')]));
    try {
      return Uint8List.fromList(Uint8List.sublistView(node, 32));
    } finally {
      wipe(node);
    }
  } finally {
    wipe(root);
  }
}

/// SLIP-0077: blinding_private_key = HMAC-SHA256(key=master, msg=scriptPubKey). The 32-byte scalar must be below the
/// curve order or the derivation FAILS (~1 in 2^32 per script): we raise, never retry — the words are what gets
/// questioned, not the address.
Uint8List _slip77Blinder(Uint8List master, Uint8List scriptPubKey) {
  final hmac = HMac(SHA256Digest(), 64)..init(KeyParameter(master));
  return hmac.process(scriptPubKey);
}

String evmAddressFromXpub(String xpub, int index) {
  if (index < 0 || index >= 0x80000000) throw WalletError('índice público inválido');
  var node = _parseXpub(xpub);
  try {
    for (final childIndex in [0, index]) {
      final next = _publicChild(node, childIndex);
      node.wipeSecrets();
      node = next;
    }
    return evmAddress(node.publicKey);
  } finally {
    node.wipeSecrets();
  }
}

String evmAddress(Uint8List compressedOrUncompressedPubKey) {
  ECPoint? point;
  try {
    point = _curve.curve.decodePoint(compressedOrUncompressedPubKey);
  } catch (_) {
    throw WalletError('chave pública inválida');
  }
  if (point == null || point.isInfinity) throw WalletError('chave pública inválida');
  final encoded = point.getEncoded(false);
  final hash = _keccak(Uint8List.sublistView(encoded, 1));
  return checksumEvmAddress(_hex(Uint8List.sublistView(hash, 12)));
}

String checksumEvmAddress(String address) {
  final lowercase = (address.startsWith('0x') ? address.substring(2) : address).toLowerCase();
  if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(lowercase)) throw WalletError('endereço inválido');
  return _checksumAddress(lowercase);
}

class _PrivateNode {
  _PrivateNode(this.privateKey, this.chainCode, this.depth, this.parentFingerprint, this.childNumber);

  final Uint8List privateKey;
  final Uint8List chainCode;
  final int depth;
  final int parentFingerprint;
  final int childNumber;

  Uint8List get publicKey => (_curve.G * _bytesToBigInt(privateKey))!.getEncoded(true);

  void wipeSecrets() {
    wipe(privateKey);
    wipe(chainCode);
  }
}

class _PublicNode {
  _PublicNode(this.publicKey, this.chainCode, this.depth, this.parentFingerprint, this.childNumber);

  final Uint8List publicKey;
  final Uint8List chainCode;
  final int depth;
  final int parentFingerprint;
  final int childNumber;

  void wipeSecrets() => wipe(chainCode);
}

_PrivateNode _master(Uint8List seed) {
  final digest = _hmacSha512(Uint8List.fromList(utf8.encode('Bitcoin seed')), seed);
  final key = Uint8List.fromList(digest.sublist(0, 32));
  final chain = Uint8List.fromList(digest.sublist(32));
  wipe(digest);
  final scalar = _bytesToBigInt(key);
  if (scalar == BigInt.zero || scalar >= _curve.n) {
    wipe(key);
    wipe(chain);
    throw WalletError('semente BIP32 inválida');
  }
  return _PrivateNode(key, chain, 0, 0, 0);
}

_PrivateNode _privateChild(_PrivateNode parent, int index) {
  if (index < 0 || index > 0xffffffff) throw WalletError('índice BIP32 inválido');
  final data = Uint8List(37);
  if (index >= 0x80000000) {
    data.setRange(1, 33, parent.privateKey);
  } else {
    data.setRange(0, 33, parent.publicKey);
  }
  ByteData.sublistView(data).setUint32(33, index);
  final digest = _hmacSha512(parent.chainCode, data);
  wipe(data);
  final left = _bytesToBigInt(Uint8List.sublistView(digest, 0, 32));
  final child = (left + _bytesToBigInt(parent.privateKey)) % _curve.n;
  if (left >= _curve.n || child == BigInt.zero) {
    wipe(digest);
    throw WalletError('derivação BIP32 inválida');
  }
  final key = _bigIntBytes(child, 32);
  final chain = Uint8List.fromList(digest.sublist(32));
  wipe(digest);
  return _PrivateNode(key, chain, parent.depth + 1, _fingerprint(parent.publicKey), index);
}

_PublicNode _publicChild(_PublicNode parent, int index) {
  if (index < 0 || index >= 0x80000000) throw WalletError('índice público inválido');
  final data = Uint8List(37)..setRange(0, 33, parent.publicKey);
  ByteData.sublistView(data).setUint32(33, index);
  final digest = _hmacSha512(parent.chainCode, data);
  wipe(data);
  final left = _bytesToBigInt(Uint8List.sublistView(digest, 0, 32));
  final parentPoint = _curve.curve.decodePoint(parent.publicKey);
  final childPoint = (_curve.G * left)! + parentPoint;
  if (left >= _curve.n || childPoint == null || childPoint.isInfinity) {
    wipe(digest);
    throw WalletError('derivação BIP32 inválida');
  }
  final chain = Uint8List.fromList(digest.sublist(32));
  wipe(digest);
  return _PublicNode(childPoint.getEncoded(true), chain, parent.depth + 1, _fingerprint(parent.publicKey), index);
}

String _serializeXpub(Uint8List publicKey, Uint8List chainCode, int depth, int fingerprint, int childNumber) {
  final payload = Uint8List(78);
  final data = ByteData.sublistView(payload);
  data.setUint32(0, 0x0488b21e);
  payload[4] = depth;
  data.setUint32(5, fingerprint);
  data.setUint32(9, childNumber);
  payload.setRange(13, 45, chainCode);
  payload.setRange(45, 78, publicKey);
  return _base58CheckEncode(payload);
}

_PublicNode _parseXpub(String xpub) {
  final payload = _base58CheckDecode(xpub);
  if (payload.length != 78 || ByteData.sublistView(payload).getUint32(0) != 0x0488b21e || payload[45] > 3) {
    throw WalletError('xpub inválida');
  }
  final publicKey = Uint8List.fromList(payload.sublist(45));
  try {
    if (_curve.curve.decodePoint(publicKey) == null) throw WalletError('xpub inválida');
  } catch (_) {
    throw WalletError('xpub inválida');
  }
  return _PublicNode(
    publicKey,
    Uint8List.fromList(payload.sublist(13, 45)),
    payload[4],
    ByteData.sublistView(payload).getUint32(5),
    ByteData.sublistView(payload).getUint32(9),
  );
}

int _fingerprint(Uint8List publicKey) {
  final hash = RIPEMD160Digest().process(_sha256(publicKey));
  return ByteData.sublistView(hash).getUint32(0);
}

Uint8List _hmacSha512(Uint8List key, Uint8List data) {
  final hmac = HMac(SHA512Digest(), 128)..init(KeyParameter(key));
  return hmac.process(data);
}

Uint8List _sha256(Uint8List data) => SHA256Digest().process(data);

Uint8List _keccak(Uint8List data) => KeccakDigest(256).process(data);

BigInt _bytesToBigInt(Uint8List bytes) => BigInt.parse(_hex(bytes), radix: 16);

Uint8List _bigIntBytes(BigInt value, int length) {
  final hex = value.toRadixString(16).padLeft(length * 2, '0');
  return Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}

String _base58CheckEncode(Uint8List payload) {
  final checksum = _sha256(_sha256(payload));
  final bytes = Uint8List(payload.length + 4)
    ..setRange(0, payload.length, payload)
    ..setRange(payload.length, payload.length + 4, checksum);
  var value = _bytesToBigInt(bytes);
  var encoded = '';
  while (value > BigInt.zero) {
    final remainder = (value % BigInt.from(58)).toInt();
    encoded = _base58Alphabet[remainder] + encoded;
    value ~/= BigInt.from(58);
  }
  for (final byte in bytes) {
    if (byte != 0) break;
    encoded = '1$encoded';
  }
  return encoded;
}

Uint8List _base58CheckDecode(String encoded) {
  var value = BigInt.zero;
  for (final rune in encoded.runes) {
    final digit = _base58Alphabet.indexOf(String.fromCharCode(rune));
    if (digit < 0) throw WalletError('xpub inválida');
    value = value * BigInt.from(58) + BigInt.from(digit);
  }
  var hex = value.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  final decoded = <int>[for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)];
  decoded.insertAll(0, List.filled(encoded.length - encoded.replaceFirst(RegExp(r'^1+'), '').length, 0));
  if (decoded.length < 5) throw WalletError('xpub inválida');
  final payload = Uint8List.fromList(decoded.sublist(0, decoded.length - 4));
  final checksum = _sha256(_sha256(payload));
  for (var i = 0; i < 4; i++) {
    if (decoded[decoded.length - 4 + i] != checksum[i]) throw WalletError('xpub inválida');
  }
  return payload;
}

String _checksumAddress(String lowercase) {
  final hash = _hex(_keccak(Uint8List.fromList(ascii.encode(lowercase))));
  final out = StringBuffer('0x');
  for (var i = 0; i < lowercase.length; i++) {
    final ch = lowercase[i];
    out.write(int.parse(hash[i], radix: 16) >= 8 ? ch.toUpperCase() : ch);
  }
  return out.toString();
}

String _hex(Uint8List bytes) => bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
