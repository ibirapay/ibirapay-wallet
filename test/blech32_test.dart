// blech32, both directions: the encoder byte-for-byte against a real Elements wallet address, and the
// decoder against the refusals docs/LIQUID-SEND.md §5 lists. The decode vectors are real addresses from our
// elementregtest lab (getnewaddress / getaddressinfo / dumpblindingkey, 2026-11-22) and the pinned mainnet
// vector — never strings this file invented, or the decoder would only prove it agrees with itself.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/ecc/curves/secp256k1.dart';
import 'package:wallet/blech32.dart';
import 'package:wallet/wallet_seed.dart';

Uint8List _bytes(String hex) =>
    Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

const _charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
const _g = '0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798'; // a valid point (the generator)

/// (address, the scriptPubKey the node reported, the blinding PRIVATE key) — the decoder must hand back the
/// public point G·k, which is what the amount gets blinded to.
const _lab = [
  (
    'el1qq042gl3w4nyvyfndk56seyydzdvkt9ft0dsvm8r4t6aphph0we6zgnhns5pwjlkl3zkk9ynvjx09235s264wcjpcgysdnrc3m',
    '00144ef38502e97edf88ad62926c919e55469056aaec',
    '5097f47f00554e78be65b175cdcd4a08c3c5dfbadc26b733abb7aedbb334dfa8',
  ),
  (
    'el1qqvk7jg2ju23cw4qpnj3vap6xuxq22vxaq7vjm34dft4s42mv6h62t47hn7ejxgqztw75nmla88wwq3n97n00zjgv8nxucmsuq',
    '0014d7d79fb32320025bbd49effd39dce04665f4def1',
    '033752564542ddfbc24b28ca7597b02bae112a119230f61379cbd2e5061a6f50',
  ),
  (
    'el1qqd8v373tufm3e2uvmjywk49wys9zmw5tqx0skkd392dy0v7rmxvd4f3m3ppg508qp3y5x9famqwl9daje8a870m6r5nnd2wry',
    '0014a63b88428a3ce00c4943153dd81df2b7b2c9fa7f',
    '2791bd1526278d4e36246f5c8eca5ac21d4bad9d6313f2d598c9167cca413669',
  ),
];

/// Same data part, the OTHER checksum variant: rewrite the 12 checksum characters so the string validates with
/// the blech32m residue instead of the blech32 one (XOR the checksum integer by BLECH32_CONST ^ the m residue,
/// elements-0.27.0 src/blech32/mod.rs:58). A v1-style checksum must be refused as what it is.
String _asBlech32m(String addr) {
  final sep = addr.lastIndexOf('1');
  final body = addr.substring(sep + 1);
  var value = 0;
  for (final c in body.substring(body.length - 12).split('')) {
    value = value * 32 + _charset.indexOf(c);
  }
  value ^= 1 ^ 0x455972a3350f7a1;
  return '${addr.substring(0, sep + 1)}${body.substring(0, body.length - 12)}${[for (var i = 11; i >= 0; i--) _charset[(value >> (5 * i)) & 31]].join()}';
}

String _why(String addr, {String hrp = 'el'}) {
  final (_, why) = blech32Decode(addr, hrp: hrp);
  return why!;
}

void main() {
  test('blech32 reproduces an Elements Core 23.3.4 wallet address exactly', () {
    // Real getnewaddress output from our liquidv1 node (2026-11-18), with the blinder and program that
    // getaddressinfo reported for it. The encoding is only correct if this string comes back byte for byte.
    expect(
      blech32Encode(
        'lq',
        0,
        _bytes('03891a7c37ec90c54d4a928261b2c1a530018aab6d00ce1708d9859a8dded3eb49'),
        _bytes('f3bf93b5e9e3cfd976b1f4df8fa65333c9152555'),
      ),
      'lq1qqwy35lphajgv2n22j2pxrvkp55cqrz4td5qvu9cgmxze4rw76045nualjw67nc70m9mtraxl37n9xv7fz5j42t5t3v3u5afvt',
    );
  });

  test('decodes the real elementregtest addresses: program, scriptPubKey and G·blinder', () {
    final curve = ECCurve_secp256k1();
    for (final (addr, spk, blinderHex) in _lab) {
      final (got, why) = blech32Decode(addr, hrp: 'el');
      expect(why, isNull, reason: addr);
      expect(_hex(got!.scriptPubKey), spk); // what we would pay
      expect(_hex(got.program), spk.substring(4)); // the program the node reported
      final k = BigInt.parse(blinderHex, radix: 16);
      expect(_hex(got.blindingPublicKey), _hex((curve.G * k)!.getEncoded(true))); // what we blind to
      expect(blech32Encode('el', 0, got.blindingPublicKey, got.program), addr);
    }
  });

  test('decodes a 32-byte witness program (§7.7: that length changes the fee, and it is legal)', () {
    // Made by this repo's own encoder and ACCEPTED by our node (validateaddress: isvalid, witness_version 0,
    // witness_program 32×ab, scriptPubKey 34 bytes). The fee model is measured against this exact shape.
    const addr = 'el1qqfumuen7l8wthtz45p3ftn58pvrs9xlumvkuu2xet8egzkcklqte32at4w46h2at4w46h2at4w46h2at4w46h2at4w46h2at4w46h2at6ylllpwqjlwh';
    final (got, why) = blech32Decode(addr, hrp: 'el');
    expect(why, isNull);
    expect(got!.program, hasLength(32));
    expect(got.scriptPubKey, hasLength(34));
    expect(_hex(got.blindingPublicKey), _g);
  });

  test('round-trips the pinned mainnet vector and our own liquidAccount (program and G·blinder)', () {
    // §5: the decoder must reproduce what the derivation produced, for the key the app actually holds.
    const mainnet = 'lq1qqwy35lphajgv2n22j2pxrvkp55cqrz4td5qvu9cgmxze4rw76045nualjw67nc70m9mtraxl37n9xv7fz5j42t5t3v3u5afvt';
    final (foreign, why) = blech32Decode(mainnet, hrp: 'lq');
    expect(why, isNull);
    expect(_hex(foreign!.program), 'f3bf93b5e9e3cfd976b1f4df8fa65333c9152555');
    expect(_hex(foreign.blindingPublicKey), '03891a7c37ec90c54d4a928261b2c1a530018aab6d00ce1708d9859a8dded3eb49');

    final seed = mnemonicToSeed([...List.filled(11, 'abandon'), 'about']);
    try {
      final account = liquidAccount(seed);
      final (mine, why) = blech32Decode(account.address, hrp: 'lq');
      expect(why, isNull);
      expect(_hex(mine!.scriptPubKey), '0014272f557c30d2f520b6d4ae1dbdddaaf08708939f'); // the wallet's own script
      final curve = ECCurve_secp256k1();
      final k = BigInt.parse(account.blinder, radix: 16);
      expect(_hex(mine.blindingPublicKey), _hex((curve.G * k)!.getEncoded(true)));
      // the same string read against another network's HRP is refused, never quietly re-interpreted
      final (el, whyEl) = blech32Decode(account.address, hrp: 'el');
      expect((el == null, whyEl), (true, "REDE:LIQUID"));
    } finally {
      wipe(seed);
    }
  });

  test('every refusal names what was pasted — a message the user can act on (§5)', () {
    final valid = _lab[0].$1;
    // another network, named: the mistake that costs the most in a multi-rail wallet
    expect(_why('bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq'), 'REDE:BITCOIN');
    expect(_why('tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx'), 'REDE:BITCOIN_TESTNET');
    expect(_why('lq1qqwy35lphajgv2n22j2pxrvkp55cqrz4td5qvu9cgmxze4rw76045nualjw67nc70m9mtraxl37n9xv7fz5j42t5t3v3u5afvt'), "REDE:LIQUID");
    expect(_why('tlq1qqwy35lphajgv2n22j2pxrvkp55cqrz4td5qvu9cgmxze4rw76045nualjw67nc70m9mtraxl37n9xv7fz5j42t5t3v3u5afvt'), 'REDE:LIQUID_TESTNET');
    expect(_why('ert1qkuetvqmfj55sxydtvpld8c47qfurd9vc4rna2x'), 'REDE:ELEMENTS_REGTEST_UNCONFIDENTIAL');
    // legacy forms, each its own message: v1 pays none of them
    expect(_why('1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2'), 'LEGADO:BITCOIN');
    expect(_why('3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy'), 'LEGADO:BITCOIN');
    expect(_why('VJL8F2k8Q6zZpBqYrJpF7yQYvXZRbG9pQvY9pYp8yQvY9pYp8yQvY9'), 'LEGADO:LIQUID');
    expect(_why('lnbc1pvjluezpp5qqqsyqcyq5rqwzqfqqqsyqcyq5rqwzqfqqqsyqcyq5rqwzq'), 'RAIO');
    // typed in caps it is STILL the other rail — "use minúsculas" would be the wrong advice (review round 1)
    expect(_why('BC1QAR0SRRR7XFKVY5L643LYDNW9RE59GTZZWF5MDQ'), 'REDE:BITCOIN');
    expect(_why('TB1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KXPJZSX'), 'REDE:BITCOIN_TESTNET');
    expect(_why('LNBC1PVJLUEZPP5QQQSYQCYQ5RQWZQFQQQSYQCYQ5RQWZQFQQQSYQCYQ5RQWZQF'), 'RAIO');
    expect(_why('LQ1QQWY35LPHAJGV2N22J2PXRVKP55CQRZ4TD5QVU9CGMXZE4RW76045NUALJW67NC70M9MTRAXL37N9XV7FZ5J42T5T3V3U5AFVT'), 'REDE:LIQUID');
    // case, shape, characters and checksum
    expect(_why(valid.toUpperCase()), 'CAIXA:MAIUSCULAS');
    expect(_why(valid.replaceRange(4, 5, 'Q')), 'CAIXA:MAIUSCULAS');
    expect(_why('lq1'), 'REDE:LIQUID'); // a truncated OTHER-rail address names the rail first — that is the useful message
    expect(_why('el1qq'), 'FORMATO');
    expect(_why('$valid!'), 'CARACTERE');
    // the decoder does not tidy up what was pasted: a valid address with a stray space is refused,
    // not quietly fixed — what the sheet confirms is what the chain gets (§5)
    expect(_why('$valid '), 'CARACTERE');
    expect(_why('\n$valid'), 'CARACTERE');
    expect(_why(valid.replaceRange(valid.length - 20, valid.length - 19, 'q')), 'CHECKSUM');
    expect(_why(_asBlech32m(valid)), 'CHECKSUM:BLECH32M');
    // witness version and program length: only v0 with 20 or 32 bytes
    expect(_why(blech32Encode('el', 1, _bytes(_g), _bytes('ab' * 20))), 'WITNESS:v1');
    final g = _bytes(_g);
    expect(_why(blech32Encode('el', 0, g, Uint8List(19))), 'PROGRAMA:COMPRIMENTO');
    expect(_why(blech32Encode('el', 0, g, Uint8List(21))), 'PROGRAMA:COMPRIMENTO');
    expect(_why(blech32Encode('el', 0, g, Uint8List(33))), 'PROGRAMA:COMPRIMENTO');
    // the blinding key: prefix, then a point that is not on the curve
    expect(_why(blech32Encode('el', 0, _bytes('0479be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798'), _bytes('ab' * 20))), 'BLINDER:PREFIXO');
    expect(_why(blech32Encode('el', 0, _bytes('0179be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798'), _bytes('ab' * 20))), 'BLINDER:PREFIXO');
    // x=5 → y² = 132 is not a square mod p (checked in Python against the real curve): not a point, so the
    // amount would be blinded to a key nobody could ever open. x=1..4 and 6 ARE points — the near misses
    // are the point of this vector: a decoder that only checks the prefix would let these through.
    expect(_why(blech32Encode('el', 0, _bytes('020000000000000000000000000000000000000000000000000000000000000005'), _bytes('ab' * 20))), 'BLINDER:CURVA');
    expect(_why(blech32Encode('el', 0, _bytes('030000000000000000000000000000000000000000000000000000000000000005'), _bytes('ab' * 20))), 'BLINDER:CURVA');
    // x=1 with EITHER prefix is the same curve point: 02/03 chooses a root, it is not a validity test.
    // (This is the bug this file caught on the first run: three real wallet addresses were being refused.)
    final (p1, w1) = blech32Decode(blech32Encode('el', 0, _bytes('020000000000000000000000000000000000000000000000000000000000000001'), _bytes('ab' * 20)), hrp: 'el');
    expect((p1 == null, w1), (false, null));
    final (gOther, gw) = blech32Decode(blech32Encode('el', 0, _bytes('0379be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798'), _bytes('ab' * 20)), hrp: 'el');
    expect((gOther == null, gw), (false, null));
    // and a real Liquid mainnet address is accepted when the plan says mainnet (the HRP is not a constant)
    final (mainOk, mainWhy) = blech32Decode('lq1qqwy35lphajgv2n22j2pxrvkp55cqrz4td5qvu9cgmxze4rw76045nualjw67nc70m9mtraxl37n9xv7fz5j42t5t3v3u5afvt', hrp: 'lq');
    expect((mainOk == null, mainWhy), (false, null));
  });
}
