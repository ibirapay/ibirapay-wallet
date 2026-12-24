import 'dart:typed_data';

/// Elements' blech32: the confidential (lq1…) address format of Liquid, from Elements Core
/// `src/blech32.cpp`. Same shape as bech32 but with its own generator, a 60-bit checksum (12 characters)
/// and a different layout: after the witness version the data is the 33-byte blinding pubkey followed by
/// the witness program, as one continuous 5-bit stream. Encoding is the plain BLECH32 variant (constant
/// 1); Elements uses the blech32m variant only for witness v1+, which a wallet never derives.
///
/// The till needed the encoder; SENDING needs the decoder, and the decoder is new money-path code, so it is
/// held to docs/LIQUID-SEND.md §5: the HRP is checked against the PLAN's network (never a constant, so the
/// regtest vectors run through this same code), only witness v0 with a 20- or 32-byte program, strict
/// padding, the plain-blech32 checksum only, and a blinding pubkey that is a real curve point.

const _charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

// Elements' 60-bit generator g(x), as the five XOR masks of the polymod (blech32.cpp).
const _gen = [0x7d52fba40bd886, 0x5e8dbf1a03950c, 0x1c3a3c74072a18, 0x385d72fa0e5139, 0x7093e5a608865b];

String blech32Encode(String hrp, int witnessVersion, Uint8List blindingPublicKey, Uint8List witnessProgram) {
  if (witnessVersion < 0 || witnessVersion > 31) throw ArgumentError('versão de witness inválida');
  final data = [witnessVersion, ..._toFiveBits([...blindingPublicKey, ...witnessProgram])];
  var mod = _polyMod([..._expandHrp(hrp), ...data, ...List.filled(12, 0)]) ^ 1; // BLECH32 constant
  final values = [...data, for (var i = 0; i < 12; i++) (mod >> (5 * (11 - i))) & 31];
  return '$hrp' '1${values.map((v) => _charset[v]).join()}';
}

int _polyMod(List<int> values) {
  var c = 1;
  for (final v in values) {
    final top = c >> 55;
    c = ((c & 0x7fffffffffffff) << 5) ^ v;
    for (var i = 0; i < 5; i++) {
      if ((top >> i) & 1 == 1) c ^= _gen[i];
    }
  }
  return c;
}

List<int> _expandHrp(String hrp) => [
  for (final c in hrp.codeUnits) c >> 5,
  0,
  for (final c in hrp.codeUnits) c & 31,
];

List<int> _toFiveBits(List<int> bytes) {
  final out = <int>[];
  var acc = 0, bits = 0;
  for (final b in bytes) {
    acc = (acc << 8) | b;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.add((acc >> bits) & 31);
    }
  }
  if (bits > 0) out.add((acc << (5 - bits)) & 31);
  return out;
}

// The residue a valid blech32m checksum leaves (elements-0.27.0 src/blech32/mod.rs:58, Blech32m::TARGET_RESIDUE).
// We refuse it for v0 — and say so, because a v1 address is the one thing a Liquid user may paste from
// another wallet and it is NOT a typo to be silently retried.
const _mResidue = 0x455972a3350f7a1;

/// Every Liquid-family and Bitcoin HRP we can name, so a pasted address from another chain gets a message
/// that names the chain it came from (§5: paying a Bitcoin address on Liquid is the mistake that burns the
/// most money in a multi-rail wallet). The unconfidential ones (`ex1`/`ert1`) are named too: the v1 send
/// path refuses them, and the user is owed the difference between "wrong network" and "wrong format".
/// The values are CODES, never prose: the refusal is a token, and the words for it live in i18n_strings.dart
/// (the app's own gate: every shown text goes through tr()).
const _knownHrp = {
  'lq': 'LIQUID',
  'tlq': 'LIQUID_TESTNET',
  'el': 'ELEMENTS_REGTEST',
  'ex': 'LIQUID_UNCONFIDENTIAL',
  'tex': 'LIQUID_TESTNET_UNCONFIDENTIAL',
  'ert': 'ELEMENTS_REGTEST_UNCONFIDENTIAL',
  'bc': 'BITCOIN',
  'tb': 'BITCOIN_TESTNET',
  'bcrt': 'BITCOIN_REGTEST',
};

/// A decoded confidential address: what the output pays ([program]) and the key the amount is blinded to
/// ([blindingPublicKey], B_r). Both are needed: blinding to the wrong B_r makes an accepted transaction
/// whose receiver cannot see or spend the money — the P4 failure inflicted on the other side.
class Blech32Address {
  const Blech32Address(this.program, this.blindingPublicKey);
  final Uint8List program; // witness v0 program, 20 or 32 bytes
  final Uint8List blindingPublicKey; // 33 bytes, 02/03, a point on secp256k1

  /// The scriptPubKey this pays (v0 + push + program) — the same 22 or 34 bytes the gate shows.
  Uint8List get scriptPubKey => Uint8List(2 + program.length)
    ..[0] = 0x00
    ..[1] = program.length
    ..setRange(2, 2 + program.length, program);
}

/// Decodes a confidential (blech32) address for the network whose HRP the PLAN carries.
/// Returns `(address, null)` or `(null, why)`, where `why` is a token for the UI to put in words — it names
/// what was pasted (`REDE:BITCOIN`, `LEGADO:LIQUID`, `CHECKSUM:BLECH32M`, `BLINDER:CURVA`…) instead of one
/// generic "endereço inválido", because the fix is different for each. The tokens are ASCII codes on purpose:
/// the sentences live in i18n_strings.dart, where the app's own gate keeps them translatable.
///
/// The last thing it does is re-encode what it decoded and compare byte for byte (§5): a decoder that
/// accepted a string our own encoder would not produce would let the confirmation sheet show one address
/// and pay another.
(Blech32Address?, String?) blech32Decode(String input, {required String hrp}) {
  // NO trimming, no normalising: the re-encode at the end must match the exact string that came in (§5).
  // If a UI wants to be generous about a pasted newline, it trims at its own boundary — not here, where
  // a silent fix-up could make the confirmed address differ from the paid one.
  if (input.isEmpty) return (null, 'VAZIO');
  if (input.length > 128) return (null, 'COMPRIMENTO'); // the longest v0 address (32-byte program) is 121
  // Formats from other rails are sniffed BEFORE the case rule: a Bitcoin address typed in caps is still a
  // Bitcoin address, and "isto é Bitcoin, não Liquid" is the message that saves money (§5). The sniff runs
  // on a lowercase COPY; the validation below never sees it.
  final lower = input.toLowerCase();
  if (lower.startsWith('ln')) return (null, 'RAIO');
  if (RegExp(r'^[13][a-km-zA-HJ-NP-Z1-9]{25,34}$').hasMatch(input)) return (null, 'LEGADO:BITCOIN');
  if (RegExp(r'^(VJ|VT|Q|G|H)[a-km-zA-HJ-NP-Z1-9]{20,}$').hasMatch(input)) return (null, 'LEGADO:LIQUID');
  final foreignSep = lower.lastIndexOf('1');
  if (foreignSep >= 1) {
    final gotHrp = lower.substring(0, foreignSep);
    if (gotHrp != hrp) {
      final who = _knownHrp[gotHrp];
      if (who != null) return (null, 'REDE:$who');
    }
  }
  // Our encoder, the DePix QRs and every Elements wallet write lowercase. Accepting another case would mean
  // comparing against a string we did not build.
  if (input != lower) return (null, 'CAIXA:MAIUSCULAS');
  if (!RegExp(r'^[a-z0-9]+$').hasMatch(input)) return (null, 'CARACTERE');

  final addr = input;
  final sep = addr.lastIndexOf('1');
  if (sep < 1 || addr.length - sep < 14) return (null, 'FORMATO'); // 1 version + 1 checksum minimum
  final gotHrp = addr.substring(0, sep);
  if (gotHrp != hrp) {
    final who = _knownHrp[gotHrp];
    return (null, who == null ? 'REDE:$gotHrp' : 'REDE:$who');
  }

  final values = [for (final c in addr.substring(sep + 1).split('')) _charset.indexOf(c)];
  if (values.any((v) => v < 0)) return (null, 'CARACTERE');
  final residue = _polyMod([..._expandHrp(gotHrp), ...values]);
  if (residue != 1) return (null, residue == _mResidue ? 'CHECKSUM:BLECH32M' : 'CHECKSUM');
  if (values[0] != 0) return (null, 'WITNESS:v${values[0]}');

  final payload = values.sublist(1, values.length - 12);
  final padBits = payload.length * 5 % 8;
  if (padBits > 4) return (null, 'PADDING');
  final bytes = Uint8List(payload.length * 5 ~/ 8);
  var acc = 0, accBits = 0, at = 0;
  for (final v in payload) {
    acc = (acc << 5) | v;
    accBits += 5;
    if (accBits >= 8) {
      accBits -= 8;
      bytes[at++] = (acc >> accBits) & 0xff;
    }
  }
  if (acc & ((1 << padBits) - 1) != 0) return (null, 'PADDING'); // strict: the spare bits must be zero
  // 33-byte blinding pubkey + 20 or 32-byte program, the only two the elements reference decoder allows
  // (elements-0.27.0 src/blech32/decode.rs:293 — `len != 53 && len != 65` is refused for v0).
  if (bytes.length != 53 && bytes.length != 65) return (null, 'PROGRAMA:COMPRIMENTO');
  final blinder = Uint8List.fromList(bytes.sublist(0, 33));
  final program = Uint8List.fromList(bytes.sublist(33));
  if (blinder[0] != 0x02 && blinder[0] != 0x03) return (null, 'BLINDER:PREFIXO');
  if (!_onCurve(blinder)) return (null, 'BLINDER:CURVA');
  if (blech32Encode(gotHrp, 0, blinder, program) != addr) return (null, 'RECODIFICACAO');
  return (Blech32Address(program, blinder), null);
}

final _curveP = BigInt.parse('fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f', radix: 16);

/// A compressed secp256k1 point, checked the boring way: x < p and x³ + 7 is a square mod p. The 02/03
/// prefix only chooses WHICH root, so it is not a validity condition and must not be compared against.
/// An invalid B_r is not a typo: the amount would be blinded to a key nobody can ever open.
bool _onCurve(Uint8List compressed) {
  var x = BigInt.zero;
  for (final b in compressed.sublist(1)) {
    x = (x << 8) | BigInt.from(b);
  }
  if (x >= _curveP) return false;
  final y2 = (x.modPow(BigInt.from(3), _curveP) + BigInt.from(7)) % _curveP; // x³ + 7, mod p
  final y = y2.modPow((_curveP + BigInt.one) >> 2, _curveP); // p ≡ 3 mod 4
  return y.modPow(BigInt.two, _curveP) % _curveP == y2; // not a square ⇒ not a point
}
