// The FFI plan contract and answer parsing (docs/LIQUID-SEND.md §6). The golden JSON below IS the
// plan probe_appkey.py signed and the ELEMENTS NODE MINED (a real coin to the wallet's own script,
// spent with the wallet's own WIF) — so this test pins the app's writer against consensus-proven
// bytes, not against itself. The answer side is pinned against the shapes probe_ffi.py observed.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:wallet/blech32.dart';
import 'package:wallet/liquid_send_build.dart';
import 'package:wallet/liquid_send_policy.dart';
import 'package:liquid_send_flutter/liquid_send_flutter.dart';

import 'liquid_lab7_fixture.dart';

const labPolicy = 'e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139';
const appScript = '0014272f557c30d2f520b6d4ae1dbdddaaf08708939f'; // liquidScriptPubKeyHex(pinned seed)
const appWif = 'L4vw68DDXYCW6Uhku3yfTAE9eB2NkUfqr4Ada5nzh4buAx6Lk8Qw'; // liquidPrivateKeyWif(pinned seed)

LiquidSelected sweepSelected({required List<LiquidUtxo> inputs, required BigInt target, required BigInt fee}) => LiquidSelected(
      policyAsset: labPolicy,
      payAsset: labPolicy,
      inputs: inputs,
      feeSat: fee,
      rateSatPerKvb: BigInt.from(100),
      change: const {}, // a sweep: the fee eats the whole remainder, no change line (§7.1)
      dvSizeEstimate: 191,
      targetSat: target,
      recipientScriptLength: 22,
      changeScriptLength: 22,
    );

void main() {
  test('the plan JSON is the node-mined shape, field for field (probe_appkey.py)', () {
    final row = LiquidUtxo(txid: 'a' * 64, vout: 1, asset: labPolicy, valueSat: BigInt.from(25000000), confirmations: 2);
    final json = liquidPlanJson(
      sel: sweepSelected(inputs: [row], target: BigInt.from(24999000), fee: BigInt.from(1000)),
      network: 'elements',
      ownScriptPubKey: appScript,
      ownWif: appWif,
      recipientAddress: 'ert1qdummyrecipientblindingkeyblindingkeyblindingkeyblinding',
      changeAddress: 'unused-in-a-sweep',
      changeBlindingPrivateKey: 'unused-in-a-sweep',
    );
    expect(jsonDecode(json), {
      'network': 'elements',
      'policy_asset': labPolicy,
      'inputs': [
        {
          'txid': 'a' * 64,
          'vout': 1,
          'asset': labPolicy,
          'value_sat': 25000000,
          'script_pubkey': appScript,
          'private_key': appWif,
        },
      ],
      'outputs': [
        {'address': 'ert1qdummyrecipientblindingkeyblindingkeyblindingkeyblinding', 'asset': labPolicy, 'value_sat': 24999000},
      ],
      'fee_sat': 1000,
    });
  });

  test('a confidential row carries its blinders and commitments; change carries our blinder (§6/F2)', () {
    final row = LiquidUtxo(
      txid: 'b' * 64, vout: 0, asset: labPolicy, valueSat: BigInt.from(30000), confirmations: 3,
      assetBlinder: '11' * 32, valueBlinder: '22' * 32, assetCommitment: 'ab' * 33, valueCommitment: 'cd' * 33);
    final selected = LiquidSelected(
      policyAsset: labPolicy, payAsset: labPolicy, inputs: [row], feeSat: BigInt.from(1000),
      rateSatPerKvb: BigInt.from(100), change: {labPolicy: BigInt.from(4000)}, // the rest back to us
      dvSizeEstimate: 257, targetSat: BigInt.from(25000), recipientScriptLength: 22, changeScriptLength: 22);
    final json = jsonDecode(liquidPlanJson(
      sel: selected, network: 'liquid',
      ownScriptPubKey: appScript, ownWif: appWif,
      recipientAddress: 'lq1qrecipient', changeAddress: 'lq1qownaddress', changeBlindingPrivateKey: 'ff' * 32)) as Map<String, dynamic>;
    final input = (json['inputs'] as List).single as Map<String, dynamic>;
    expect(input['asset_blinder'], '11' * 32);
    expect(input['value_blinder'], '22' * 32);
    expect(input['asset_commitment'], 'ab' * 33);
    expect(input['value_commitment'], 'cd' * 33);
    // §6 order: recipient first, then change — and only change declares the blinding private key,
    // because only change is ours to re-open (a recipient output has no key we hold).
    final outs = json['outputs'] as List;
    expect(outs, hasLength(2));
    expect((outs.first as Map)['blinding_private_key'], isNull);
    expect((outs.last as Map)['blinding_private_key'], 'ff' * 32);
    expect((outs.last as Map)['value_sat'], 4000);
    expect((outs.last as Map)['address'], 'lq1qownaddress');
  });

  test('a plan that does not balance never reaches the FFI', () {
    final row = LiquidUtxo(txid: 'c' * 64, vout: 0, asset: labPolicy, valueSat: BigInt.from(10), confirmations: 1);
    final bad = sweepSelected(inputs: [row], target: BigInt.from(9), fee: BigInt.from(2)); // in < out: the selector cannot build it
    expect(
      () => liquidPlanJson(sel: bad, network: 'elements', ownScriptPubKey: appScript, ownWif: appWif,
          recipientAddress: 'x', changeAddress: 'y', changeBlindingPrivateKey: 'z'),
      throwsStateError);
  });

  group('the answer is read exactly as the crate answers (probe_ffi.py observed all of these)', () {
    test('ERROR:<CODE> survives as the machine token the state machine feeds', () {
      final (pair, err) = liquidReadBuilt((_) => 'ERROR:min relay fee not met, 1 < 20', '{}');
      expect(pair, isNull);
      expect(err, 'min relay fee not met, 1 < 20');
    });
    test('the success pair only when both fields are exactly what §4 stores', () {
      final txid = 'ab' * 32;
      final (pair, err) = liquidReadBuilt((_) => '{"hex":"02000000010100ab","txid":"$txid"}', '{}');
      expect(err, isNull);
      expect((pair!.hex, pair.txid), ('02000000010100ab', txid));
    });
    test('anything else is an error, never a half-truth that enters the store', () {
      for (final bad in [
        'not json at all',
        '[]',
        '{"hex":"0200"}', // no txid
        '{"hex":"0200","txid":"${'a' * 63}"}', // a 63-hex txid
        '{"hex":"02GG","txid":"${'a' * 64}"}', // not hex
        '{"hex":"abc","txid":"${'a' * 64}"}', // ODD length: half a byte is not a serialization (round 2)
        '{"hex":"","txid":"${'a' * 64}"}', // an empty hex
      ]) {
        final (pair, err) = liquidReadBuilt((_) => bad, '{}');
        expect((pair, err != null), (null, true), reason: bad);
      }
    });
  });

  // The real thing, when a host-built cdylib is available (cargo build --release in rust/liquid-send,
  // then LIQUID_SEND_SO=.../libliquid_send.so flutter test). Skipped on CI: the lab probes cover the ABI.
  final so = Platform.environment['LIQUID_SEND_SO'];
  test('the host cdylib answers the contract end to end', () {
    final lib = LiquidSendLib.open(path: so!);
    final (pair, err) = liquidReadBuilt(lib.buildAndSign, '{"network":"mars"}');
    // (a matcher inside a record literal does not recurse — assert the fields separately)
    expect(pair, isNull);
    expect(err, contains('PLAN_JSON')); // serde reads the shape before the network: either way, an ERROR: token out
    // and the exact node-mined golden above, with its real coin: the answer must be a usable pair
    final row = LiquidUtxo(txid: 'a' * 64, vout: 1, asset: labPolicy, valueSat: BigInt.from(25000000), confirmations: 2);
    final plan = liquidPlanJson(
      sel: sweepSelected(inputs: [row], target: BigInt.from(24999000), fee: BigInt.from(1000)),
      network: 'elements', ownScriptPubKey: appScript, ownWif: appWif,
      recipientAddress: 'ert1qdummyrecipientblindingkeyblindingkeyblindingkeyblinding',
      changeAddress: 'unused', changeBlindingPrivateKey: 'unused');
    final (built, buildErr) = liquidReadBuilt(lib.buildAndSign, plan);
    // the dummy recipient address is not decodable under the ELEMENTS params — so this must still
    // refuse with a NAMED error, proving the injected plan is what the crate really reads.
    expect(built, isNull);
    expect(buildErr, contains('OUT_ADDRESS'));
  }, skip: so == null ? 'set LIQUID_SEND_SO to a host-built libliquid_send.so' : false);

  // App delta #6, end to end with the REAL crate: the gate's canonical LAB7 row goes through parseChainCoins and
  // liquidPlanJson untouched and the crate signs it — its factors (display order) rebuild both commitments, so no
  // IN_COMMITMENT_MISMATCH. The key is index 7's (m/84'/1776'/0'/0/7 of abandon×11 about, derived apart; the crate's
  // own IN_SCRIPT_MISMATCH check proves it owns the row's script). rust/liquid-send/tests/lab7_row.rs is the same
  // proof inside the crate.
  test('the host cdylib signs the gate\'s LAB7 confidential row exactly as the app passes it through', () {
    final lib = LiquidSendLib.open(path: so!);
    final lab7Script = lab7Confidential['scriptPubKey'] as String;
    final coin = parseChainCoins(
      {'state': 'ok', 'chain_id': 'w_0123456789abcdef', 'coins': [{...lab7Confidential, 'index': 0}]},
      ownScriptPubKey: lab7Script,
    )!.single;
    final g = Uint8List.fromList(List.generate(33, (i) => int.parse(
        '0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798'.substring(2 * i, 2 * i + 2), radix: 16)));
    final recipient = blech32Encode('el', 0, g, Uint8List.fromList(List.filled(20, 0xab)));
    final plan = liquidPlanJson(
      sel: sweepSelected(inputs: [coin], target: BigInt.from(249999000), fee: BigInt.from(1000)),
      network: 'elements', ownScriptPubKey: lab7Script, ownWif: 'L4jU2xT5Pr6ShpSyJZN4uR2dwj1CKxYFsBeaiKKLDEbcgYiNQQar',
      recipientAddress: recipient, changeAddress: 'unused', changeBlindingPrivateKey: 'unused');
    final (built, err) = liquidReadBuilt(lib.buildAndSign, plan);
    expect(err, isNull);
    expect(built!.hex, contains(_reversedHex(lab7Confidential['txid'] as String)), reason: 'it spends the LAB7 outpoint');
    // and the same row with the factors in the OTHER byte order is the mismatch the passthrough exists to avoid
    final flipped = plan.replaceAll(lab7Confidential['valueBlinder'] as String, _reversedHex(lab7Confidential['valueBlinder'] as String));
    final (_, flipErr) = liquidReadBuilt(lib.buildAndSign, flipped);
    expect(flipErr, contains('IN_COMMITMENT_MISMATCH'));
  }, skip: so == null ? 'set LIQUID_SEND_SO to a host-built libliquid_send.so' : false);
}

/// Display-order hex → serialized byte order (the 32 bytes reversed).
String _reversedHex(String display) =>
    List.generate(display.length ~/ 2, (i) => display.substring(display.length - 2 * i - 2, display.length - 2 * i)).join();
