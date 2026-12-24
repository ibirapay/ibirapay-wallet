// The §7.5 policy gate: the size model against the NODE's own numbers, the fee clamp and floor, the "L-BTC
// não cobre a fee" refusal, the dust and fold thresholds, <2-conf exclusion, "troco DePix nunca dobrado",
// ≥1 blinded output, the L-BTC-only dust discard (N5), the ~20-input cap, reserved inputs staying forced, the
// crate's 2^52 limit, and the "máximo" the confirmation sheet offers.
//
// The size table below is not a fixture we invented: every row is a real transaction our P6 crate built in
// the elementregtest lab on 2026-11-22 and the node's decoderawtransaction measured (the 10 distinct shapes
// in /tmp/p7-lab/sizes.json: 1/2/3/5/10/20 inputs with and without change, 20- and 32-byte
// recipient programs, and the P8 shape — CONFIDENTIAL DePix + confidential L-BTC with three blinded outputs,
// which is the row that proves a confidential input costs the same 274 WU as an explicit one). If the closed
// form in lib/liquid_send_policy.dart drifts, these numbers stop matching and this file says so.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/liquid_balances.dart' show depixAsset, lbtcAsset;
import 'package:wallet/liquid_send_policy.dart';

import 'liquid_lab7_fixture.dart';

const policyLbtc = lbtcAsset; // liquidPolicyAsset['liquid'] is this exact hex
const lbtcFloorRate = liquidFeeFloorSatPerKvb; // the rate a null /fees answer falls back to

/// The lab's policy asset (elementregtest, /tmp/p6-lab3): the plan says it explicitly, the app never
/// guesses it.
const labPolicy = 'e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139';

/// A coins row. `conf = 6` because what is under test is the value, not the age; the 2-conf rule has its
/// own test. The confidential fields are the MEASURED lengths: 32-byte blinders, 33-byte commitments.
LiquidUtxo row(int vout, String asset, int sat, {int conf = 6, bool confidential = false}) => LiquidUtxo(
      txid: vout.toRadixString(16).padLeft(64, '0'),
      vout: vout,
      asset: asset,
      valueSat: BigInt.from(sat),
      confirmations: conf,
      valueBlinder: confidential ? '11' * 32 : null,
      assetBlinder: confidential ? '22' * 32 : null,
      valueCommitment: confidential ? '08${'33' * 32}' : null,
      assetCommitment: confidential ? '0a${'44' * 32}' : null,
    );

LiquidSendRequest req({
  String payAsset = policyLbtc,
  int target = 100000,
  List<LiquidUtxo> utxos = const [],
  int? estimate,
  List<String> forced = const [],
  int? feeAtLeast,
  int recipientScript = 22,
  int changeScript = 22,
  String network = 'liquid',
}) =>
    LiquidSendRequest(
      network: network,
      payAsset: payAsset,
      targetSat: BigInt.from(target),
      recipientScriptLength: recipientScript,
      changeScriptLength: changeScript,
      utxos: utxos,
      estimateSatPerKvb: estimate == null ? null : BigInt.from(estimate),
      forced: forced,
      feeAtLeastSat: feeAtLeast == null ? null : BigInt.from(feeAtLeast),
    );

/// The fee the closed form says a plan of this shape costs at this rate — the same arithmetic written out
/// here, so a test never agrees with the code under test by calling the code under test.
BigInt expectedFee(int dvSize, int rateSatPerKvb) => BigInt.from((dvSize * rateSatPerKvb + 999) ~/ 1000);

/// The rules §4 states as invariants, checked on every plan this file produces: the fee is at least the
/// rate-derived one and at most one fold-threshold over it, the plan balances per asset, it carries at least
/// one blinded output, it stays inside the input cap and the absolute fee cap.
void checkPlan(LiquidSelected sel, {int? rate}) {
  final r = rate ?? sel.rateSatPerKvb.toInt();
  final derived = expectedFee(sel.dvSizeEstimate, r);
  expect(sel.feeSat >= derived, isTrue, reason: 'fee below the rate-derived fee: ${sel.feeSat} < $derived');
  expect(sel.feeSat - derived <= liquidFoldSat(BigInt.from(r), sel.changeScriptLength), isTrue,
      reason: 'fee over-paid by more than the fold threshold');
  expect(sel.feeSat <= BigInt.from(liquidFeeCapSat), isTrue);
  expect(sel.balances, isTrue, reason: 'inputs != outputs + fee');
  expect(sel.blindedOutputCount, greaterThanOrEqualTo(1));
  expect(sel.inputs.length, lessThanOrEqualTo(liquidMaxInputs));
  expect(sel.change.values.every((v) => v > BigInt.zero), isTrue); // a zero-value change output is never built
  for (final u in sel.inputs) {
    expect(u.valueSat < liquidMaxValue, isTrue);
  }
}

/// The refusal token for a request that must not select anything at all.
String refusal(LiquidSendRequest r, {String? lab}) => selectLiquidSend(r, labPolicyAsset: lab).$2!;

void main() {
  group('the size model against the node', () {
    /// (inputs, blinded output scripts, the node's discountweight, its discountvsize)
    const measured = [
      (1, [22, 22], 1028, 257), // 1 explicit input, recipient + change + fee
      (2, [22, 22], 1302, 326),
      (3, [22, 22], 1576, 394), // the P4 transaction of docs/LIQUID-SEND.md: the doc said 393, we measured 394
      (5, [22, 22], 2124, 531),
      (10, [22, 22], 3494, 874),
      (20, [22, 22], 6234, 1559),
      (1, [22], 762, 191), // sweep, no change
      (2, [22], 1036, 259),
      (1, [22, 34], 1076, 269), // a recipient with a 32-byte witness program
      (2, [22, 22, 22], 1568, 392), // the P8 shape, CONFIDENTIAL inputs: same 274 WU each
    ];

    test('the closed form equals the node on every measured shape (N3)', () {
      for (final (inputs, outs, weight, dvsize) in measured) {
        expect(estimateDiscountWeight(inputs: inputs, outputScripts: outs), weight,
            reason: 'discountweight for $inputs inputs / $outs outputs');
        expect(estimateDvSize(inputs: inputs, outputScripts: outs), dvsize, reason: 'discountvsize');
      }
    });

    test('the estimate is never BELOW what the node measures (§4 N3)', () {
      // The 73-byte signature placeholder (the C library's worst case) is why: real signatures are ≤ 72 bytes
      // and low-R ones are 71, so the plan we size is never smaller than what gets broadcast.
      for (final (inputs, outs, _, dvsize) in measured) {
        expect(estimateDvSize(inputs: inputs, outputScripts: outs), greaterThanOrEqualTo(dvsize));
      }
    });

    test('a 32-byte program costs 48 WU more, a change output 266 WU, an input 274 WU', () {
      int w(int n, List<int> o) => estimateDiscountWeight(inputs: n, outputScripts: o);
      expect(w(1, [34]) - w(1, [22]), 48);
      expect(w(1, [22, 22]) - w(1, [22]), 266);
      for (var n = 1; n < 6; n++) {
        expect(w(n + 1, [22]) - w(n, [22]), 274);
      }
    });

    test('the two thresholds §4 names are the measured ones, not the doc placeholders', () {
      // 274 WU for an input, 274 + 266 WU for a change coin created AND later spent — at the floor rate that
      // is 7 and 14 sats, the "7 a 13 sats" of §4's R7 note met by the measurement.
      expect(liquidInputDustSat(BigInt.from(lbtcFloorRate)), BigInt.from(7));
      expect(liquidFoldSat(BigInt.from(lbtcFloorRate), 22), BigInt.from(14));
      expect(liquidFoldSat(BigInt.from(liquidFeeCeilingSatPerKvb), 22), BigInt.from(135));
      expect(liquidFoldSat(BigInt.from(lbtcFloorRate), 22) > liquidInputDustSat(BigInt.from(lbtcFloorRate)), isTrue);
    });
  });

  group('rate policy', () {
    test('no estimate (the empty-mempool answer) uses the floor, and so does one below it', () {
      for (final estimate in [null, 1, 99]) {
        final (sel, why) = selectLiquidSend(req(utxos: [row(0, policyLbtc, 1000000)], estimate: estimate));
        expect(why, isNull);
        expect(sel!.rateSatPerKvb, BigInt.from(liquidFeeFloorSatPerKvb));
        expect(sel.feeSat, expectedFee(sel.dvSizeEstimate, lbtcFloorRate));
        checkPlan(sel);
      }
    });

    test('an estimate above the ceiling is clamped, and the fee follows the clamped rate', () {
      final (sel, why) = selectLiquidSend(req(utxos: [row(0, policyLbtc, 10000000)], estimate: 50000));
      expect(why, isNull);
      expect(sel!.rateSatPerKvb, BigInt.from(liquidFeeCeilingSatPerKvb));
      expect(sel.feeSat, expectedFee(sel.dvSizeEstimate, liquidFeeCeilingSatPerKvb));
      checkPlan(sel, rate: liquidFeeCeilingSatPerKvb);
    });

    test('a rate inside the range is used as-is', () {
      final (sel, why) = selectLiquidSend(req(utxos: [row(0, policyLbtc, 10000000)], estimate: 417));
      expect(why, isNull);
      expect(sel!.rateSatPerKvb, BigInt.from(417));
      checkPlan(sel, rate: 417);
    });

    test('the largest plan the policy can produce is still under the absolute cap', () {
      // 20 inputs (the cap), recipient with a 34-byte script + change, at the ceiling: the biggest ordinary fee.
      final coins = [for (var i = 0; i < 20; i++) row(i, policyLbtc, 100000)];
      final (sel, why) = selectLiquidSend(
          req(target: 1899000, utxos: coins, estimate: liquidFeeCeilingSatPerKvb, recipientScript: 34));
      expect(why, isNull);
      expect(sel!.inputs, hasLength(20));
      expect(sel.change, hasLength(1));
      expect(sel.feeSat < BigInt.from(liquidFeeCapSat), isTrue);
      checkPlan(sel, rate: liquidFeeCeilingSatPerKvb);
    });
  });

  group('refusals the user has to be told about', () {
    test('paying DePix with no L-BTC: the fee has nothing to come from (§4)', () {
      final (sel, why) = selectLiquidSend(req(payAsset: depixAsset, target: 5000, utxos: [row(0, depixAsset, 50000)]));
      expect(sel, isNull);
      expect(why, 'LBTC_NAO_COBRE_FEE');
    });

    test('paying L-BTC with less than target + fee', () {
      expect(refusal(req(target: 100000, utxos: [row(0, policyLbtc, 100000)])), 'SALDO_INSUFICIENTE');
      // 20 sat is the floor fee of the cheapest plan; 99 990 cannot reach it
      expect(refusal(req(target: 99990, utxos: [row(0, policyLbtc, 100000)])), 'SALDO_INSUFICIENTE');
    });

    test('a plan needing more than the input cap is refused, not built (20 allowed, 21 not)', () {
      final needed = [for (var i = 0; i < 21; i++) row(i, policyLbtc, 10000)];
      final (tooMany, whyTooMany) = selectLiquidSend(req(target: 205000, utxos: needed));
      expect(tooMany, isNull);
      expect(whyTooMany, 'MUITAS_MOEDAS');
      final enough = [for (var i = 0; i < 20; i++) row(i, policyLbtc, 11000)];
      final (ok, whyOk) = selectLiquidSend(req(target: 215000, utxos: enough));
      expect(whyOk, isNull);
      expect(ok!.inputs, hasLength(20));
      checkPlan(ok);
    });

    test('zero, negative, unknown network and an unknown recipient script are refused before anything is chosen', () {
      expect(refusal(req(target: 0, utxos: [row(0, policyLbtc, 10)])), 'VALOR');
      expect(refusal(req(target: -5, utxos: [row(0, policyLbtc, 10)])), 'VALOR');
      expect(refusal(req(utxos: [row(0, policyLbtc, 10)], network: 'bitcoin')), 'REDE');
      expect(refusal(req(utxos: [row(0, policyLbtc, 10)], recipientScript: 21)), 'DESTINATARIO');
    });

    test('the crate signs values BELOW 2^52 only: the target and every coin are checked here first', () {
      final big = BigInt.from(1) << 52;
      expect(liquidMaxValue, big);
      expect(
        selectLiquidSend(LiquidSendRequest(
          network: 'liquid', payAsset: policyLbtc, targetSat: big, recipientScriptLength: 22,
          utxos: [row(0, policyLbtc, 10), row(1, policyLbtc, 1000000)],
        )).$2,
        'VALOR',
      );
      final huge = LiquidUtxo(txid: '01' * 32, vout: 0, asset: policyLbtc, valueSat: big, confirmations: 9);
      expect(huge.spendable, isFalse); // exactly 2^52 is out of range for the crate
      // it is not a coin we can pick: the plan uses the other one and balances
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [huge, row(2, policyLbtc, 300000)]));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), [row(2, policyLbtc, 300000).outpoint]);
      checkPlan(sel);
    });

    test('a reserved input that is no longer in /utxos is not silently dropped', () {
      final missing = row(7, policyLbtc, 500000);
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [row(8, policyLbtc, 500000)], forced: [missing.outpoint]));
      expect(sel, isNull);
      expect(why, 'RESERVA_FORA');
    });

    test('the fee model knows only our own P2WPKH change: any other change script is an internal bug', () {
      // The size and fold arithmetic all trust that length; letting a 0 or a negative through could price
      // a plan at zero — or a negative — fee, which the crate would refuse as u64 anyway.
      expect(refusal(req(utxos: [row(0, policyLbtc, 100000)], changeScript: 0)), 'INTERNO');
      expect(refusal(req(utxos: [row(0, policyLbtc, 100000)], changeScript: -5)), 'INTERNO');
      expect(liquidMaxPayable(req(utxos: [row(0, policyLbtc, 100000)], changeScript: 34)), BigInt.zero);
    });
  });

  group('eligibility', () {
    test('1-conf coins are never selected; 2-conf coins are (F10)', () {
      final pending = row(0, policyLbtc, 90000, conf: 1);
      final mature = row(1, policyLbtc, 90000, conf: 2);
      expect(refusal(req(target: 10000, utxos: [pending])), 'SALDO_INSUFICIENTE');
      final (sel, why) = selectLiquidSend(req(target: 10000, utxos: [pending, mature]));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), [mature.outpoint]);
      checkPlan(sel);
    });

    test('a zero blinder with commitments present is never spent — the Rust refuses it, so we must not offer it', () {
      // Half-zero: build.rs rejects "exactly one zero blinder". Both-zero: it reads the pair as EXPLICIT
      // and then IN_COMMITMENT_MISMATCH against the real confidential commitments the node gave us.
      LiquidUtxo blind(String vb, String ab) => LiquidUtxo(
            txid: '09' * 32, vout: 0, asset: policyLbtc, valueSat: BigInt.from(9000000), confirmations: 9,
            valueBlinder: vb, assetBlinder: ab, valueCommitment: '08${'33' * 32}', assetCommitment: '0a${'44' * 32}',
          );
      for (final broken in [blind('00' * 32, '22' * 32), blind('22' * 32, '00' * 32), blind('00' * 32, '00' * 32)]) {
        expect(broken.spendable, isFalse);
      }
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [blind('00' * 32, '00' * 32), row(1, policyLbtc, 200000)]));
      expect(why, isNull);
      expect(sel!.inputs.any((u) => u.outpoint == '09' * 32 + ':0'), isFalse);
      checkPlan(sel);
    });

    test('dust L-BTC is left out; the SAME size in DePix is spent (N5)', () {
      final dustLbtc = row(0, policyLbtc, 3);
      final smallDepix = row(1, depixAsset, 3);
      final (sel, why) = selectLiquidSend(req(payAsset: depixAsset, target: 3, utxos: [dustLbtc, smallDepix, row(2, policyLbtc, 50000)]));
      expect(why, isNull);
      expect(sel!.inputs.any((u) => u.outpoint == dustLbtc.outpoint), isFalse); // 3 sat of L-BTC: never spent
      expect(sel.inputs.any((u) => u.outpoint == smallDepix.outpoint), isTrue); // 3 units of DePix: spend it
      checkPlan(sel);
    });

    test('a reserved input is exempt from the dust rule, so a rebuild stays a superset', () {
      final dust = row(3, policyLbtc, 3);
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [dust, row(4, policyLbtc, 300000)], forced: [dust.outpoint]));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), contains(dust.outpoint));
      checkPlan(sel);
    });

    test('a reserved coin of ANOTHER asset is kept and comes back as change, never RESERVA_FORA', () {
      // The user changed the asset of a draft: the coin reserved for it is still this draft's (§4).
      final depixCoin = row(9, depixAsset, 4200);
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [depixCoin, row(10, policyLbtc, 300000)], forced: [depixCoin.outpoint]));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), contains(depixCoin.outpoint));
      expect(sel.change[depixAsset], BigInt.from(4200));
      checkPlan(sel);
    });

    test('the largest coin is taken first, so a plan stays short', () {
      final (sel, why) = selectLiquidSend(req(target: 50000, utxos: [row(0, policyLbtc, 10000), row(1, policyLbtc, 60000), row(2, policyLbtc, 20000)]));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), [row(1, policyLbtc, 60000).outpoint]);
    });

    test('one coin listed twice is still one coin — the maximum does not count it twice', () {
      // The unique total is 19 000 minus a two-input fee; if the duplicate were counted, the search would
      // start near 29 000, find nothing it can build, and answer 0 for a wallet that pays 18 974.
      final dup = row(0, policyLbtc, 10000);
      final coins = [dup, dup, row(1, policyLbtc, 9000)];
      final max = liquidMaxPayable(req(utxos: coins));
      expect(max > BigInt.from(18900), isTrue);
      expect(max < BigInt.from(19000), isTrue);
      final (sel, why) = selectLiquidSend(req(target: max.toInt(), utxos: coins));
      expect(why, isNull);
      expect(sel!.inputs, hasLength(2));
      checkPlan(sel);
    });

    test('one boundary decides what a coin is: bad ids, a huge vout, junk blinders, a non-scalar blinder', () {
      // The parser already normalises; a hand-built row is not exempt. The crate parses txid/asset as
      // lowercase hex and vout as u32, so such a row would key one coin twice in our maps AND be
      // ERR_INPUTS_DUPLICATE or PLAN_JSON in Rust.
      final bad = [
        LiquidUtxo(txid: ('0a' * 32).toUpperCase(), vout: 0, asset: policyLbtc, valueSat: BigInt.from(300000), confirmations: 9),
        LiquidUtxo(txid: '0b' * 32, vout: 4294967296, asset: policyLbtc, valueSat: BigInt.from(300000), confirmations: 9),
        LiquidUtxo(txid: '0c' * 32, vout: 0, asset: policyLbtc, valueSat: BigInt.from(300000), confirmations: 9,
            valueBlinder: 'zz', assetBlinder: 'zz', valueCommitment: 'zz', assetCommitment: 'zz'),
        // 2^256-1: hex-shaped but not a secp256k1 scalar — measured in the lab as the crate's own
        // "Tweak must be less than secp curve order" refusal (p6-lab3/probe_blinder.py).
        LiquidUtxo(txid: '0d' * 32, vout: 0, asset: policyLbtc, valueSat: BigInt.from(300000), confirmations: 9,
            valueBlinder: 'ff' * 32, assetBlinder: '22' * 32, valueCommitment: '08${'33' * 32}', assetCommitment: '0a${'44' * 32}'),
      ];
      for (final u in bad) {
        expect(u.spendable, isFalse);
      }
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [...bad, row(1, policyLbtc, 200000)]));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), [row(1, policyLbtc, 200000).outpoint]);
      checkPlan(sel);
    });

    test('the blinder bound is the NODE byte order: N-1 is a coin, N and N+1 are not', () {
      // The node's hex is display order and the crate reverses it before reading the scalar
      // (build.rs hex_display32) — checking the displayed BigInt would be wrong at the exact boundary.
      // These three strings are the curve order minus, at, and plus one, written as the node prints them.
      LiquidUtxo blind(String vb, String ab) => LiquidUtxo(
            txid: '0e' * 32, vout: 0, asset: policyLbtc, valueSat: BigInt.from(300000), confirmations: 9,
            valueBlinder: vb, assetBlinder: ab, valueCommitment: '08${'33' * 32}', assetCommitment: '0a${'44' * 32}',
          );
      const nMinus1 = '404136d08c5ed2bf3ba048afe6dcaebafeffffffffffffffffffffffffffffff';
      const nAt = '414136d08c5ed2bf3ba048afe6dcaebafeffffffffffffffffffffffffffffff';
      const nPlus1 = '424136d08c5ed2bf3ba048afe6dcaebafeffffffffffffffffffffffffffffff'; // the node's own display order
      expect(blind(nMinus1, '22' * 32).spendable, isTrue);
      expect(blind('22' * 32, nMinus1).spendable, isTrue);
      expect(blind(nAt, '22' * 32).spendable, isFalse);
      expect(blind('22' * 32, nAt).spendable, isFalse);
      expect(blind(nPlus1, '22' * 32).spendable, isFalse);
      expect(blind('22' * 32, nPlus1).spendable, isFalse);
    });
  });

  group('change rules', () {
    test('DePix change is never folded into the fee, at any value ≥ 1 (§4)', () {
      final (sel, why) = selectLiquidSend(req(payAsset: depixAsset, target: 1000, utxos: [row(0, depixAsset, 1001), row(1, policyLbtc, 100000)]));
      expect(why, isNull);
      expect(sel!.change[depixAsset], BigInt.one); // it exists, one unit, whatever the fee maths says
      checkPlan(sel);
    });

    test('L-BTC change at or below the fold threshold IS folded, never by more than it', () {
      // 100 000 sats, target 99 970 at the floor: the cheapest shape costs 20, leaving 10 — under the 14-sat
      // threshold, so it goes to the fee instead of creating an output that would cost 14 to have and spend.
      final (sel, why) = selectLiquidSend(req(target: 99970, utxos: [row(0, policyLbtc, 100000)]));
      expect(why, isNull);
      expect(sel!.change, isEmpty);
      final derived = expectedFee(estimateDvSize(inputs: 1, outputScripts: [22]), lbtcFloorRate);
      expect(derived, BigInt.from(20));
      expect(sel.feeSat, derived + BigInt.from(10));
      checkPlan(sel);
    });

    test('L-BTC change above the fold threshold is handed back, not kept as fee', () {
      final (sel, why) = selectLiquidSend(req(target: 99960, utxos: [row(0, policyLbtc, 100000)]));
      expect(why, isNull);
      expect(sel!.change[policyLbtc], BigInt.from(14)); // 40 left, and the shape with an output costs 26
      expect(sel.feeSat, BigInt.from(26)); // NOT folded into 40: the output is worth its 14-sat threshold
      checkPlan(sel);
    });

    test('the fixed point converges: every target up to the maximum produces a plan that balances', () {
      // The selection↔fee loop is where a bug hides (the fee decides the inputs and the inputs the fee), so
      // §7.5 asks for many targets in a range and checks the invariants each time. A target the coins cannot
      // pay must be a NAMED refusal, never a non-terminating loop.
      final coins = [row(0, policyLbtc, 100000), row(1, policyLbtc, 90000), row(2, policyLbtc, 7)];
      final max = liquidMaxPayable(req(utxos: coins));
      expect(max > BigInt.zero, isTrue);
      for (var t = 1; t <= max.toInt(); t += 37) {
        final (sel, why) = selectLiquidSend(req(target: t, utxos: coins));
        expect(why, isNull, reason: 'target $t of max $max');
        checkPlan(sel!);
      }
      expect(refusal(req(target: max.toInt() + 1, utxos: coins)), anyOf('SALDO_INSUFICIENTE', 'MUITAS_MOEDAS'));
    });

    test('a sweep has no change but still has its blinded recipient output', () {
      final coins = [row(0, policyLbtc, 500000)];
      final max = liquidMaxPayable(req(utxos: coins));
      final (sel, why) = selectLiquidSend(req(target: max.toInt(), utxos: coins));
      expect(why, isNull);
      expect(sel!.change, isEmpty);
      expect(sel.blindedOutputCount, 1);
      expect(sel.feeSat, BigInt.from(20)); // the cheapest shape: 1 input, 1 recipient, fee output
      checkPlan(sel);
    });

    test('a confidential plan keeps its change blinded to our own key (the P8 shape)', () {
      final (sel, why) = selectLiquidSend(
        req(payAsset: depixAsset, target: 999, network: 'elements',
            utxos: [row(5, depixAsset, 1000, confidential: true), row(6, labPolicy, 100000, confidential: true)]),
        labPolicyAsset: labPolicy,
      );
      expect(why, isNull);
      expect(sel!.change.keys, containsAll([depixAsset, labPolicy]));
      expect(sel.dvSizeEstimate, 392); // the measured p8_conf row
      checkPlan(sel);
    });
  });

  group('the "máximo" the confirmation sheet offers', () {
    test('it is the largest target the selector itself accepts — never a number that then gets refused', () {
      final coins = [row(0, policyLbtc, 300000), row(1, policyLbtc, 200000), row(2, policyLbtc, 3), row(3, policyLbtc, 90000, conf: 1)];
      final max = liquidMaxPayable(req(utxos: coins));
      final (ok, whyOk) = selectLiquidSend(req(target: max.toInt(), utxos: coins));
      expect(whyOk, isNull, reason: 'the sheet offered a maximum the selector refuses');
      checkPlan(ok!);
      expect(refusal(req(target: max.toInt() + 1, utxos: coins)), isNotNull);
      // the dust row and the 1-conf row are not part of it, and the fee is taken out of it
      expect(max < BigInt.from(500000), isTrue);
      expect(max > BigInt.from(500000) - BigInt.from(liquidFeeCapSat), isTrue);
    });

    test('more than 20 coins: the maximum uses the 20 largest, it is not zero', () {
      final coins = [for (var i = 0; i < 21; i++) row(i, policyLbtc, 10000)];
      final max = liquidMaxPayable(req(utxos: coins));
      expect(max > BigInt.zero, isTrue);
      final (sel, why) = selectLiquidSend(req(target: max.toInt(), utxos: coins));
      expect(why, isNull);
      expect(sel!.inputs, hasLength(liquidMaxInputs));
      checkPlan(sel);
    });

    test('a DePix send over 20 pay coins: one seat belongs to the L-BTC that pays the fee', () {
      // The cap is 20 inputs TOTAL. With 20 DePix coins the largest plan is 19 of them plus one L-BTC — a
      // maximum that spent all 20 would always come back MUITAS_MOEDAS after the user pressed "tudo".
      final coins = [for (var i = 0; i < 20; i++) row(i, depixAsset, 10000), row(90, policyLbtc, 100000)];
      final max = liquidMaxPayable(req(payAsset: depixAsset, utxos: coins));
      expect(max, BigInt.from(190000));
      final (sel, why) = selectLiquidSend(req(payAsset: depixAsset, target: max.toInt(), utxos: coins));
      expect(why, isNull);
      expect(sel!.inputs.where((u) => u.asset == depixAsset), hasLength(19));
      expect(sel.inputs.where((u) => u.asset == policyLbtc), hasLength(1));
      checkPlan(sel);
      expect(refusal(req(payAsset: depixAsset, target: max.toInt() + 1, utxos: coins)), isNotNull);
    });

    test('a reserved coin of a third asset costs an input seat, so the maximum plans around it', () {
      final foreign = row(95, depixAsset, 4200);
      final coins = [for (var i = 0; i < 20; i++) row(i, policyLbtc, 10000), foreign];
      final max = liquidMaxPayable(req(utxos: coins, forced: [foreign.outpoint]));
      final (sel, why) = selectLiquidSend(req(target: max.toInt(), utxos: coins, forced: [foreign.outpoint]));
      expect(why, isNull, reason: 'the sheet offered a maximum the selector refuses');
      expect(sel!.inputs, hasLength(liquidMaxInputs)); // 19 L-BTC + the reserved DePix, never 21
      expect(sel.inputs.map((u) => u.outpoint), contains(foreign.outpoint));
      expect(sel.change[depixAsset], BigInt.from(4200));
      checkPlan(sel);
      expect(refusal(req(target: max.toInt() + 1, utxos: coins, forced: [foreign.outpoint])), isNotNull);
    });

    test('a reserved coin of the PAID asset fills a pay seat, it is not charged twice', () {
      // 19 large coins + one reserved small one: the plan carries all twenty, and the maximum spends the
      // reserved coin too — a maximum that ignored it would leave its value unsent.
      final small = row(97, policyLbtc, 1000);
      final coins = [for (var i = 0; i < 19; i++) row(i, policyLbtc, 10000), small];
      final max = liquidMaxPayable(req(utxos: coins, forced: [small.outpoint]));
      expect(max > BigInt.from(190000), isTrue, reason: 'the reserved coin must be part of the maximum');
      expect(max < BigInt.from(191000), isTrue); // less its fee, never more than the sum
      final (sel, why) = selectLiquidSend(req(target: max.toInt(), utxos: coins, forced: [small.outpoint]));
      expect(why, isNull, reason: 'the sheet offered a maximum the selector refuses');
      expect(sel!.inputs, hasLength(liquidMaxInputs));
      expect(sel.inputs.map((u) => u.outpoint), contains(small.outpoint));
      checkPlan(sel);
      expect(refusal(req(target: max.toInt() + 1, utxos: coins, forced: [small.outpoint])), isNotNull);
    });

    test('a DePix maximum with a thin L-BTC float is a prefix sum, not the whole sum', () {
      // The fee never comes out of DePix, so when the L-BTC float funds only a small plan, the maximum is the
      // largest DEPIX PREFIX whose plan that float can pay — descending one DePix coin at a time, not one
      // sat. 18 × 1M DePix, a reserved third-asset coin, and 100 sats of L-BTC: the 11-input plan costs
      // 95 at the floor, the 12-input one 102, so nine DePix coins is the answer.
      final token = 'ff' * 32;
      final foreign = row(96, token, 4200);
      final coins = [for (var i = 0; i < 18; i++) row(i, depixAsset, 1000000), foreign, row(98, policyLbtc, 100)];
      final max = liquidMaxPayable(req(payAsset: depixAsset, utxos: coins, forced: [foreign.outpoint]));
      expect(max, BigInt.from(9000000));
      final (sel, why) = selectLiquidSend(req(payAsset: depixAsset, target: max.toInt(), utxos: coins, forced: [foreign.outpoint]));
      expect(why, isNull);
      expect(sel!.inputs, hasLength(11)); // nine DePix + the reserved coin + one L-BTC
      expect(sel.change[token], BigInt.from(4200));
      checkPlan(sel);
      expect(refusal(req(payAsset: depixAsset, target: max.toInt() + 1, utxos: coins, forced: [foreign.outpoint])), isNotNull);
    });

    test('the 2^52 cap applies to the target AFTER the fee, not to the coin sum before it', () {
      // Two coins of 2^52-1: the plan spends them, keeps the rest as change (under 2^52), and the maximum
      // offered is 2^52-1 — not that minus a fee, which would leave sats behind for no reason.
      final big = (BigInt.from(1) << 52) - BigInt.one;
      final coins = [
        LiquidUtxo(txid: '01' * 32, vout: 0, asset: policyLbtc, valueSat: big, confirmations: 9),
        LiquidUtxo(txid: '02' * 32, vout: 0, asset: policyLbtc, valueSat: big, confirmations: 9),
      ];
      final max = liquidMaxPayable(req(utxos: coins));
      expect(max, big);
      final (sel, why) = selectLiquidSend(req(target: max.toInt(), utxos: coins));
      expect(why, isNull);
      expect(sel!.change[policyLbtc]! < liquidMaxValue, isTrue);
      checkPlan(sel);
      expect(selectLiquidSend(req(target: max.toInt() + 1, utxos: coins)).$2, 'VALOR');
    });

    test('the DePix maximum is the whole eligible sum (the fee never comes out of DePix)', () {
      final coins = [row(0, depixAsset, 77), row(1, depixAsset, 5, conf: 1), row(2, policyLbtc, 100000)];
      final max = liquidMaxPayable(req(payAsset: depixAsset, utxos: coins));
      expect(max, BigInt.from(77));
      final (sel, why) = selectLiquidSend(req(payAsset: depixAsset, target: max.toInt(), utxos: coins));
      expect(why, isNull);
      expect(sel!.change.containsKey(depixAsset), isFalse);
      checkPlan(sel);
    });

    test('without L-BTC for the fee there is no maximum for a DePix send at all', () =>
        expect(liquidMaxPayable(req(payAsset: depixAsset, utxos: [row(0, depixAsset, 77)])), BigInt.zero));
  });

  group('the plan JSON the crate signs (§6)', () {
    test('carries the network and policy asset explicitly, the CT fields for confidential inputs, and the '
        'blinder only on our own change', () {
      final (sel, why) = selectLiquidSend(
        req(payAsset: depixAsset, target: 999, network: 'elements',
            utxos: [row(5, depixAsset, 1000, confidential: true), row(6, labPolicy, 100000, confidential: true)]),
        labPolicyAsset: labPolicy,
      );
      expect(why, isNull);
      final plan = liquidPlanJson(
        sel: sel!, network: 'elements',
        ownScriptPubKey: '0014${'ab' * 20}', ownWif: 'cT1', recipientAddress: 'el1qrecipient',
        changeAddress: 'el1qours', changeBlindingPrivateKey: 'aa' * 32,
      );
      expect(plan, contains('"network":"elements"'));
      expect(plan, contains('"policy_asset":"$labPolicy"'));
      expect(plan, contains('"value_blinder":"${'11' * 32}"'));
      expect(plan, contains('"value_commitment":"08${'33' * 32}"'));
      expect(plan, contains('"private_key":"cT1"'));
      final decoded = jsonDecode(plan) as Map<String, Object?>;
      final outs = decoded['outputs'] as List;
      // The recipient is blinded to ITS key (which we do not have) and never carries ours; every output back
      // to our own script must, or the crate refuses the plan (OUT_OWN_KEY_NO_BLINDER).
      expect(outs.first, isNot(contains('blinding_private_key')));
      expect(outs.length, 1 + sel.change.length);
      expect(outs.skip(1).every((o) => (o as Map).containsKey('blinding_private_key')), isTrue);
      expect(plan, isNot(contains('"label"'))); // the crate refuses unknown fields: nothing extra may appear
      expect(plan, isNot(contains('"amount"'))); // the crate's field names only
    });

    test('an explicit (unblinded) input carries no blinder fields at all', () {
      final (sel, why) = selectLiquidSend(req(target: 100000, utxos: [row(0, policyLbtc, 200000)]));
      expect(why, isNull);
      final plan = liquidPlanJson(
        sel: sel!, network: 'liquid', ownScriptPubKey: '0014${'ab' * 20}',
        ownWif: 'cT1', recipientAddress: 'lq1qrecipient', changeAddress: 'lq1qours', changeBlindingPrivateKey: 'aa' * 32,
      );
      expect(plan, isNot(contains('value_blinder')));
      expect(plan, isNot(contains('value_commitment')));
    });
  });

  group('the /chain/balance coins are read strictly (§7.5, app delta #4/#5/#6)', () {
    final own = '0014${'ab' * 20}'; // index 0's P2WPKH: the only script this app signs for
    Map<String, Object?> coinsBody(List<Map<String, Object?>> rows, {String state = 'ok'}) =>
        {'state': state, 'chain_id': 'w_0123456789abcdef', 'coins': rows, 'assets': <String, Object?>{}};
    // the delta #6 contract, key for key: the delta #5 ten plus {assetBlinder, valueBlinder} — all four CT fields
    // null when explicit; a confidential row carries the LAB7 factors and commitments (any valid hex would do for
    // the parser, the canonical ones keep the crate's proof in sight)
    Map<String, Object?> goodRow({int vout = 0, bool confidential = false, int index = 0}) => {
          'txid': '01' * 32, 'vout': vout, 'index': index, 'asset': policyLbtc, 'value_sat': 5000, 'confirmations': 7,
          'explicit': !confidential, 'scriptPubKey': index == 0 ? own : '0014${'cd' * 20}',
          'assetCommitment': confidential ? lab7Confidential['assetCommitment'] : null,
          'valueCommitment': confidential ? lab7Confidential['valueCommitment'] : null,
          'assetBlinder': confidential ? lab7Confidential['assetBlinder'] : null,
          'valueBlinder': confidential ? lab7Confidential['valueBlinder'] : null,
        };
    List<LiquidUtxo>? parse(Map<String, Object?> body) => parseChainCoins(body, ownScriptPubKey: own);

    test('the contract\'s exact row: explicit and confidential both spend, the factors are the row\'s own', () {
      expect(goodRow().keys.toSet(), chainCoinKeys);
      expect(goodRow(confidential: true).keys.toSet(), chainCoinKeys);
      final got = parse(coinsBody([goodRow(), goodRow(vout: 1, confidential: true)]));
      expect(got, hasLength(2));
      expect((got![0].spendable, got[0].valueBlinder, got[0].assetBlinder, got[0].valueCommitment), (true, null, null, null));
      final ct = got[1];
      expect(ct.spendable, isTrue);
      // passed through untouched: display order, lowercase, no prefix — the crate un-reverses them
      expect((ct.assetBlinder, ct.valueBlinder, ct.assetCommitment, ct.valueCommitment), (
        lab7Confidential['assetBlinder'], lab7Confidential['valueBlinder'],
        lab7Confidential['assetCommitment'], lab7Confidential['valueCommitment'],
      ));
      final (sel, why) = selectLiquidSend(req(target: 7000, utxos: got));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.vout).toSet(), {0, 1}, reason: 'a confidential coin is a coin like any other now');
    });

    test('the gate\'s canonical LAB7 rows, verbatim: both valid; as our index 0 the plan carries the factors byte for byte', () {
      final lab7Script = lab7Confidential['scriptPubKey'] as String;
      List<LiquidUtxo>? parse7(List<Map<String, Object?>> rows) => parseChainCoins(coinsBody(rows), ownScriptPubKey: lab7Script);
      expect(lab7Confidential.keys.toSet(), chainCoinKeys);
      expect(lab7Explicit.keys.toSet(), chainCoinKeys);
      // index 7: read (and validated) but never ours to sign — the read stands, the list is empty
      expect(parse7([lab7Confidential]), isEmpty);
      expect(parse7([lab7Explicit]), isEmpty);

      final coin = parse7([{...lab7Confidential, 'index': 0}])!.single;
      expect((coin.spendable, coin.outpoint), (true, '${lab7Confidential['txid']}:1'));
      final (sel, why) = selectLiquidSend(
        req(network: 'elements', payAsset: labPolicy, target: 249990000, utxos: [coin]),
        labPolicyAsset: labPolicy,
      );
      expect(why, isNull);
      final plan = jsonDecode(liquidPlanJson(
        sel: sel!, network: 'elements', ownScriptPubKey: lab7Script, ownWif: 'cT1',
        recipientAddress: 'el1qrecipient', changeAddress: 'el1qours', changeBlindingPrivateKey: 'aa' * 32,
      )) as Map;
      final input = (plan['inputs'] as List).single as Map;
      expect(input, {
        'txid': lab7Confidential['txid'], 'vout': 1, 'asset': labPolicy, 'value_sat': 250000000,
        'script_pubkey': lab7Script, 'private_key': 'cT1',
        'value_blinder': lab7Confidential['valueBlinder'], 'asset_blinder': lab7Confidential['assetBlinder'],
        'value_commitment': lab7Confidential['valueCommitment'], 'asset_commitment': lab7Confidential['assetCommitment'],
      }, reason: 'rust/liquid-send/tests/lab7_row.rs signs exactly these fields');

      final explicitCoin = parse7([{...lab7Explicit, 'index': 0}])!.single;
      final (esel, ewhy) = selectLiquidSend(req(network: 'elements', payAsset: labPolicy, target: 249990000, utxos: [explicitCoin]), labPolicyAsset: labPolicy);
      expect(ewhy, isNull);
      final eplan = jsonDecode(liquidPlanJson(
        sel: esel!, network: 'elements', ownScriptPubKey: lab7Script, ownWif: 'cT1',
        recipientAddress: 'el1qrecipient', changeAddress: 'el1qours', changeBlindingPrivateKey: 'aa' * 32,
      )) as Map;
      expect(((eplan['inputs'] as List).single as Map).keys.toSet(),
          {'txid', 'vout', 'asset', 'value_sat', 'script_pubkey', 'private_key'}, reason: 'explicit: none of the four CT keys');
    });

    test('the OLD row shapes are refused, whole read null: the delta #5 ten keys (no blinders), the node /utxos seven', () {
      final ten = Map.of(goodRow(vout: 1, confidential: true))..remove('assetBlinder')..remove('valueBlinder');
      expect(ten.keys, hasLength(10));
      expect(parse(coinsBody([ten])), isNull, reason: 'a confidential row without its factors');
      final tenExplicit = Map.of(goodRow())..remove('assetBlinder')..remove('valueBlinder');
      expect(parse(coinsBody([goodRow(vout: 1), tenExplicit])), isNull, reason: 'even explicit: the keys are part of the row');
      final old = {
        'txid': '01' * 32, 'vout': 0, 'asset': policyLbtc, 'value_sat': 5000, 'confirmations': 7,
        'amountblinder': '11' * 32, 'assetblinder': '22' * 32, 'amountcommitment': '08${'33' * 32}', 'assetcommitment': '0a${'44' * 32}',
      };
      expect(parse(coinsBody([old])), isNull);
      expect(parse(coinsBody([{...old, 'index': 0, 'scriptPubKey': own, 'explicit': false}])), isNull, reason: 'node spellings are not the contract');
      expect(parse(coinsBody([goodRow(), {...goodRow(vout: 1)}..remove('assetCommitment')])), isNull, reason: 'the keys are part of the row');
    });

    test('an explicit row with ANY blinder is a lie; a confidential one needs BOTH factors', () {
      expect(parse(coinsBody([{...goodRow(), 'assetBlinder': lab7Confidential['assetBlinder']}])), isNull);
      expect(parse(coinsBody([{...goodRow(), 'valueBlinder': lab7Confidential['valueBlinder']}])), isNull);
      expect(parse(coinsBody([{...lab7Explicit, 'valueBlinder': lab7Confidential['valueBlinder']}])), isNull, reason: 'the gate\'s twin, half-blinded');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'valueBlinder': null}])), isNull, reason: 'half a pair');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'assetBlinder': null}])), isNull, reason: 'the other half');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'assetBlinder': null, 'valueBlinder': null}])), isNull,
          reason: 'commitments with no factors: the delta #5 coin nobody here can spend');
    });

    test('a blinder of the right shape that is not a secp256k1 scalar is READ, shown and never spent — a ZERO one above all', () {
      final zero = '00' * 32;
      for (final bad in [
        {'assetBlinder': zero},
        {'valueBlinder': zero},
        {'assetBlinder': zero, 'valueBlinder': zero},
        {'valueBlinder': 'ff' * 32}, // at or over the curve order
      ]) {
        final got = parse(coinsBody([goodRow(), {...goodRow(vout: 1, confidential: true), ...bad}]));
        expect(got, hasLength(2), reason: '$bad must not void the read: anyone can send us that output');
        expect((got![0].spendable, got[1].spendable), (true, false),
            reason: 'the crate would read a zero pair as explicit and refuse the commitments (IN_COMMITMENT_MISMATCH)');
        final (sel, why) = selectLiquidSend(req(target: 100, utxos: got));
        expect(why, isNull);
        expect(sel!.inputs.map((u) => u.vout), [0], reason: 'the zero-factor coin never enters a plan');
      }
    });

    test('a zero blinder on ANY index (>= 1) does not void the read either: one dust tx must not freeze the send', () {
      final zero = '00' * 32;
      final got = parse(coinsBody([
        goodRow(),
        {...goodRow(vout: 1, confidential: true, index: 4), 'assetBlinder': zero, 'valueBlinder': zero},
        {...goodRow(vout: 2, confidential: true, index: 1), 'valueBlinder': zero},
      ]));
      expect(got, hasLength(1));
      expect((got!.single.outpoint, got.single.spendable), ('${'01' * 32}:0', true));
    });

    test('dust of a junk asset with a zero factor enters as a coin that is NOT spendable, and the read stands', () {
      final junk = 'ee' * 32;
      final dust = {...goodRow(vout: 1, confidential: true), 'asset': junk, 'value_sat': 1, 'assetBlinder': '00' * 32};
      final got = parse(coinsBody([goodRow(), dust]));
      expect(got, hasLength(2));
      final coin = got!.firstWhere((u) => u.asset == junk);
      expect((coin.spendable, coin.valueSat), (false, BigInt.one));
      final (sel, why) = selectLiquidSend(req(target: 100, utxos: got));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.vout), [0]);
    });

    test('a blinder of the wrong SHAPE still fails the whole read: only a broken gate sends one', () {
      expect(parse(coinsBody([{...goodRow(confidential: true), 'valueBlinder': (lab7Confidential['valueBlinder'] as String).toUpperCase()}])), isNull,
          reason: 'lowercase hex only');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'assetBlinder': '11' * 31}])), isNull, reason: '32 bytes');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'valueBlinder': '11' * 33}])), isNull, reason: 'not 33 either');
      expect(parse(coinsBody([goodRow(), {...goodRow(vout: 1, confidential: true, index: 4), 'valueBlinder': '0x${'11' * 31}'}])), isNull,
          reason: 'any index voids the read on a shape');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'assetBlinder': 7}])), isNull);
    });

    test('ONLY index 0 enters: the send signs with m/84\'/1776\'/0\'/0/0, any other index is money it cannot spend', () {
      final got = parse(coinsBody([
        {...goodRow(index: 3), 'value_sat': 9000000}, // the biggest coin of the chain, under another key
        goodRow(vout: 1),
        {...goodRow(vout: 2, index: 1), 'value_sat': 7000000},
      ]))!;
      expect(got.map((u) => u.outpoint), ['${'01' * 32}:1']);
      final (sel, why) = selectLiquidSend(req(target: 100, utxos: got));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), ['${'01' * 32}:1']);
      // and nothing but index 0 at all is SELECT:<refusal>, never a plan over another index's coins
      expect(selectLiquidSend(req(target: 100, utxos: parse(coinsBody([goodRow(index: 1)]))!)).$1, isNull);
    });

    test('an index-0 row under a script that is not ours fails the whole read: never sign for someone else\'s coin', () {
      expect(parse(coinsBody([{...goodRow(), 'scriptPubKey': '0014${'ef' * 20}'}])), isNull);
      expect(parse(coinsBody([{...goodRow(), 'scriptPubKey': own.toUpperCase()}])), hasLength(1), reason: 'the same script, any case');
      expect(parse(coinsBody([{...goodRow()}..remove('scriptPubKey')])), isNull);
      expect(parse(coinsBody([{...goodRow(index: 2)}..remove('index')])), isNull, reason: 'a row with no index is unreadable');
      expect(parse(coinsBody([{...goodRow(), 'index': -1}])), isNull);
    });

    test('`explicit` must agree with the commitments: explicit with any is a lie, confidential needs BOTH', () {
      expect(parse(coinsBody([{...goodRow(confidential: true), 'explicit': true}])), isNull);
      expect(parse(coinsBody([{...goodRow(confidential: true), 'explicit': true, 'assetCommitment': null, 'valueCommitment': null}])), isNull,
          reason: 'explicit with factors and no commitments');
      expect(parse(coinsBody([{...goodRow(), 'assetCommitment': '0a${'44' * 32}'}])), isNull, reason: 'explicit with one commitment');
      expect(parse(coinsBody([{...goodRow(), 'explicit': false}])), isNull, reason: 'confidential with none');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'valueCommitment': null}])), isNull, reason: 'half a pair');
      expect(parse(coinsBody([{...goodRow(confidential: true), 'assetCommitment': null}])), isNull, reason: 'the other half');
      expect(parse(coinsBody([{...goodRow(), 'explicit': 'yes'}])), isNull);
      expect(parse(coinsBody([{...goodRow()}..remove('explicit')])), isNull);
    });

    test('a commitment of the wrong length or case fails the whole read (this is what the first version got wrong)', () {
      expect(parse(coinsBody([goodRow(), {...goodRow(vout: 1, confidential: true), 'valueCommitment': '33' * 32}])), isNull);
      expect(parse(coinsBody([goodRow(), {...goodRow(vout: 1, confidential: true), 'assetCommitment': '0A${'44' * 32}'}])), isNull);
      expect(parse(coinsBody([goodRow(), {...goodRow(vout: 1, confidential: true), 'assetCommitment': 7}])), isNull);
    });

    test('a warming or failed read is not a coin list', () {
      expect(parse(coinsBody([goodRow()], state: 'scanning')), isNull);
      expect(parse({'error': 'CHAIN_WARMING'}), isNull);
    });

    test('a half-confidential row fails the whole read, and so does a wrong shape anywhere (other indices too)', () {
      final half = {...goodRow(confidential: true, index: 3), 'assetCommitment': null};
      expect(parse(coinsBody([goodRow(), half])), isNull, reason: 'half a pair on ANOTHER index still voids the read');
      expect(parse(coinsBody([{...goodRow(), 'value_sat': '5000'}])), isNull);
      expect(parse(coinsBody([{...goodRow(), 'txid': 'nope'}])), isNull);
      expect(parse(coinsBody([goodRow(vout: 1), {...goodRow(index: 5), 'value_sat': -1}])), isNull, reason: 'one unreadable row, any index');
      expect(parse({'state': 'ok'}), isNull);
      expect(parse({'state': 'ok', 'utxos': [goodRow()]}), isNull, reason: 'the node /utxos shape is not a chain read');
    });

    test('two rows for one coin are a lie, and so is a vout the crate could not sign', () {
      expect(parse(coinsBody([goodRow(), goodRow()])), isNull); // same txid AND vout
      expect(parse(coinsBody([goodRow(), {...goodRow(index: 1)}])), isNull, reason: 'one outpoint under two indices');
      expect(parse(coinsBody([goodRow(), {...goodRow(), 'vout': 4294967296}])), isNull); // u32 in plan.rs
      expect(parse(coinsBody([goodRow(), {...goodRow(), 'vout': 1}])), hasLength(2)); // one coin per outpoint is fine
    });

    test('a zero-value row parses but is never spendable — the crate calls it ERR_VALUE_RANGE', () =>
        expect(parse(coinsBody([{...goodRow(), 'value_sat': 0}, goodRow(vout: 1)]))!.map((u) => u.spendable), [false, true]));

    test('a hand-built row with a blinder that is not a secp256k1 scalar is never spendable (measured in the lab)', () {
      LiquidUtxo ct(String blinder) => LiquidUtxo(
            txid: '01' * 32, vout: 0, asset: policyLbtc, valueSat: BigInt.from(5000), confirmations: 7,
            valueBlinder: blinder, assetBlinder: '22' * 32, valueCommitment: '08${'33' * 32}', assetCommitment: '0a${'44' * 32}',
          );
      expect((ct('11' * 32).spendable, ct('ff' * 32).spendable, ct('00' * 32).spendable), (true, false, false));
    });

    test('a 1-conf row is parsed but never spendable; the dust rule is not here (it needs the rate)', () {
      final got = parse(coinsBody([
        {...goodRow(), 'value_sat': 3},
        {...goodRow(vout: 1), 'confirmations': 1},
        {...goodRow(vout: 2), 'value_sat': 50000},
      ]))!;
      expect(got.map((u) => u.spendable), [true, false, true]);
      final (sel, why) = selectLiquidSend(req(target: 100, utxos: got));
      expect(why, isNull);
      expect(sel!.inputs.map((u) => u.outpoint), [got[2].outpoint]); // the 3-sat and the 1-conf rows are both out
    });
  });

  test('at the rate ceiling the 2× is on the ABSOLUTE fee, up to the cap, change re-computed (§4, review round 3)', () {
    // Doubling a clamped rate produces the same plan and the min-fee loop never ends — the spec moves
    // the 2× to the absolute fee in exactly that case. The flow passes feeAtLeast=2×prevFee; the
    // selector honors it without touching the shape rules below it.
    final coins = [row(0, policyLbtc, 200000)];
    final (plain, why0) = selectLiquidSend(req(utxos: coins, estimate: liquidFeeCeilingSatPerKvb));
    expect(why0, isNull);
    final target = plain!.feeSat * BigInt.two;
    final (raised, why1) = selectLiquidSend(req(utxos: coins, estimate: liquidFeeCeilingSatPerKvb, feeAtLeast: target.toInt()));
    expect(why1, isNull);
    expect(raised!.feeSat, target); // strictly more, same coins, same shape
    expect(raised.inputs.map((u) => u.outpoint), plain.inputs.map((u) => u.outpoint)); // the forced superset untouched
    expect(raised.change[policyLbtc]!, plain.change[policyLbtc]! - plain.feeSat); // the change pays for it, exactly
    expect(raised.balances, isTrue);
    // A target beyond these coins cannot reach: the loop takes more coins (here: none exist) — it does
    // not silently undershoot the authorized maximum.
    final (why2) = refusal(req(utxos: [row(0, policyLbtc, 110000)], estimate: liquidFeeCeilingSatPerKvb, feeAtLeast: 50000));
    expect(why2, isNotNull);
  });
}
