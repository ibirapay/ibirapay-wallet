// P7 — the wallet's Liquid coin selection and fee policy (docs/LIQUID-SEND.md §4). Pure Dart, no I/O, no
// secrets: it decides WHICH coins and HOW MUCH fee; the caller (which holds the WIF and the blinder) hands
// the plan to the Rust crate. Everything is BigInt — a float in the fee path is how 1-sat rounding bugs are
// born, and the gate already answers sats and sat/kvB as integers.
//
// The size model is MEASURED, not guessed: lab elements 23.3.4, 2026-11-22, 11 shapes built by the P6 crate
// and read back through the node's own decoderawtransaction (the table is pinned in
// test/liquid_send_policy_test.dart):
//
//   discountweight = 222 + 274·inputs + Σ_outputs (178 + 4·scriptPubKey bytes)      (the fee output is in 222)
//
// Explicit and confidential inputs cost the SAME 274 WU, and rangeproofs/surjections are not charged at all
// under acceptdiscountct (the Liquid default) — so the fee is a function of the plan's NUMBERS, and
// selection and fee iterate to a fixed point without any "how big did the proofs come out" loop. The
// 73-byte signature placeholder is why the estimate is never BELOW what the node measures (low-R signs at
// ≤ 72 bytes), which §4 requires: over-paying a little is safe, under-paying is a rejected broadcast.
import 'dart:convert';

/// §4/§8.3: the floor is the Elements min-relay fee (0.1 sat/vB), the ceiling is ours, and the absolute cap
/// only catches a poisoned estimate — ~20 inputs with change at the ceiling is ~1.6 k sat, so a real send
/// never reaches it. The Rust crate refuses a fee above the cap too, so the number cannot drift apart.
const liquidFeeFloorSatPerKvb = 100;
const liquidFeeCeilingSatPerKvb = 1000;
const liquidFeeCapSat = 2000;

/// §4: ~20 inputs is policy (a legible confirmation sheet, a bounded fee) and it is the same number the
/// gate's `/tx` scan uses — one value on both sides. The crate refuses more (the C library ABORTS at 256).
const liquidMaxInputs = 20;

/// Liquid finality is 2 blocks: `pending` rows exist to be shown, never spent (§1, F10).
const liquidSpendableConf = 2;

/// The policy asset per network — the only asset a fee output may be. Pinned here exactly as the Rust pins
/// it, so a Dart bug cannot pay a fee in DePix. The lab network ('elements') names its own in the plan.
const liquidPolicyAsset = {
  'liquid': '6f0279e9ed041c3d710a9f57d0c02928416460c4b722ae3457a11eec381c526d',
  'liquidtestnet': '185a0f20f65ae16d059a2692056f4b332519c29405fa6a123403c681b3a0f052',
};

/// §4: the range the crate will sign is BELOW 1<<52 (its MAX_VALUE; `build.rs` refuses `>=`), so every value
/// in a plan — target, inputs, change — must be under this. Our refusal first, never the crate's.
final BigInt liquidMaxValue = BigInt.from(1) << 52;

/// One coin of `GET /api/liquid/chain/balance` (its `coins`, app delta #4/#5/#6), index 0 only — the one key the send
/// path signs with. Blinders and commitments are absent for an EXPLICIT output; a row carrying only some of them is
/// never spent — the Rust crate refuses such a row by design (P6 review round 3), and selection must agree or the
/// biggest coin in the wallet would make every send fail. For a CONFIDENTIAL coin the four come from the gate's row
/// as they are: [valueBlinder]/[assetBlinder] are the output's own RANDOM blinding factors (the gate recovers them
/// from the rangeproof), in the node's DISPLAY order — the crate un-reverses them (build.rs hex_display32) and
/// rebuilds the commitments from them (N6). The app never derives a factor: the SLIP-77 key of the script opens an
/// output, it is not one of its factors, and a plan carrying it is IN_COMMITMENT_MISMATCH on every send.
class LiquidUtxo {
  const LiquidUtxo({
    required this.txid,
    required this.vout,
    required this.asset,
    required this.valueSat,
    required this.confirmations,
    this.valueBlinder,
    this.assetBlinder,
    this.valueCommitment,
    this.assetCommitment,
  });

  final String txid;
  final int vout;
  final String asset;
  final BigInt valueSat;
  final int confirmations;
  final String? valueBlinder;
  final String? assetBlinder;
  final String? valueCommitment;
  final String? assetCommitment;

  String get outpoint => '$txid:$vout';

  static final RegExp _hex64 = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _hex66 = RegExp(r'^[0-9a-f]{66}$');
  // MEASURED in the lab (p6-lab3/probe_blinder.py, 2026-11-23): a blinder whose scalar reaches the
  // curve order is refused by the crate itself — "PLAN_FIELD: value_blinder: Tweak must be less than
  // secp curve order" — while one below it parses and fails only on a wrong commitment. The node's
  // hex is DISPLAY order and the crate reverses it before reading the scalar (build.rs hex_display32),
  // so the comparison runs on the reversed bytes: 0 < scalar < N, or it is not a blinder.
  static final BigInt _secpOrder =
      BigInt.parse('fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141', radix: 16);
  static String _displayToBigEndianHex(String display) =>
      List.generate(32, (i) => display.substring(62 - 2 * i, 64 - 2 * i)).join();
  static bool _isBlinder(String b) {
    if (!_hex64.hasMatch(b)) return false;
    final scalar = BigInt.parse(_displayToBigEndianHex(b), radix: 16);
    return scalar > BigInt.zero && scalar < _secpOrder;
  }

  /// Fully explicit or fully confidential. Anything between — the "hidden value nobody can prove" pair most
  /// of all — is not spendable by us and is not counted as balance. A ZERO blinder with commitments present
  /// is in-between too: the crate reads a zero pair as explicit (build.rs `explicit`) and then refuses the
  /// real confidential commitments the node gave us with IN_COMMITMENT_MISMATCH.
  bool get _wellFormed {
    final parts = [valueBlinder, assetBlinder, valueCommitment, assetCommitment];
    if (parts.every((p) => p == null)) return true;
    if (!parts.every((p) => p != null)) return false;
    return _isBlinder(valueBlinder!) && _isBlinder(assetBlinder!) &&
        _hex66.hasMatch(valueCommitment!) && _hex66.hasMatch(assetCommitment!);
  }

  /// THE one boundary a row must clear to be a coin — gate-parsed or hand-built by a caller. Ids in the
  /// lowercase hex the crate parses (an UPPERCASE txid keys one coin twice in our maps and is
  /// ERR_INPUTS_DUPLICATE in Rust), the vout range plan.rs deserializes as u32, a value build.rs signs,
  /// and a well-formed CT shape.
  bool get spendable =>
      confirmations >= liquidSpendableConf &&
      _wellFormed &&
      _hex64.hasMatch(txid) && _hex64.hasMatch(asset) &&
      vout >= 0 && vout <= 0xFFFFFFFF &&
      valueSat > BigInt.zero && valueSat < liquidMaxValue;
}

/// Parses the `coins` of a `/chain/balance` body into the send path's coins, strictly, like every other Liquid read
/// in this app: one row we cannot read makes the whole read null. A partial coin list is a lie.
/// THE CONTRACT (closed with the gate, app delta #6): each row is exactly `{txid, vout, index, asset, value_sat,
/// confirmations, explicit, scriptPubKey, assetCommitment, valueCommitment, assetBlinder, valueBlinder}`. For a
/// confidential output the commitments are 33-byte lowercase hex and the blinders the output's own blinding factors,
/// 32-byte lowercase hex in DISPLAY order — passed through to the plan untouched (the crate un-reverses them); for an
/// explicit one all four are null. Every row, any index, is read strictly: a confidential row without both
/// commitments and both blinders, an explicit row with any of them, half a pair, a factor or commitment of the wrong
/// length or case, an older 10-key row with no blinders — the whole read is null (fail-closed): those are shapes only a
/// broken gate sends. A blinder of the right SHAPE that is not a secp256k1 scalar (ZERO above all) is NOT one of them:
/// anyone who knows an address of the window can send us an output with an all-zero factor (Elements accepts it), and
/// voiding the read on it would freeze every send for the price of one dust tx. That coin is read and shown, and never
/// spent — [LiquidUtxo.spendable] is the one layer that refuses it (the crate would read a zero pair as explicit and
/// refuse the real commitments with IN_COMMITMENT_MISMATCH). ONLY index 0
/// is kept — the send signs with the key of m/84'/1776'/0'/0/0, any other index is money it cannot spend — and an
/// index-0 row must carry [ownScriptPubKey]: a gate that names another script "index 0" would have us sign for a coin
/// that is not ours.
List<LiquidUtxo>? parseChainCoins(Map<String, Object?> body, {required String ownScriptPubKey}) {
  if (body['state'] != 'ok') return null; // CHAIN_WARMING and the error codes are answers of their own
  final rows = body['coins'];
  if (rows is! List) return null;
  final own = ownScriptPubKey.toLowerCase();
  final hex64 = RegExp(r'^[0-9a-f]{64}$');
  final hexScript = RegExp(r'^(?:[0-9a-f]{2})+$');
  // MEASURED against our own node (listunspent of a funded confidential address, Elements Core 23.3.4,
  // 2026-11-22): the blinders are 32 bytes and the COMMITMENTS ARE 33 — a Pedersen commitment is a point with a
  // prefix byte.
  final hex66 = RegExp(r'^[0-9a-f]{66}$');
  const ctKeys = ['assetCommitment', 'valueCommitment', 'assetBlinder', 'valueBlinder'];

  final seen = <String>{};
  final out = <LiquidUtxo>[];
  for (final r in rows) {
    if (r is! Map) return null;
    final txid = r['txid'], asset = r['asset'], vout = r['vout'], value = r['value_sat'], conf = r['confirmations'];
    final index = r['index'], script = r['scriptPubKey'], explicit = r['explicit'];
    if (txid is! String || asset is! String || vout is! int || value is! int || conf is! int) return null;
    if (index is! int || index < 0 || script is! String || !hexScript.hasMatch(script.toLowerCase()) || explicit is! bool) return null;
    // vout must fit the crate's u32; a bigger one is not a row we were ever going to sign. A zero value
    // parses (it is shown, never spent) — the spendable flag owns that. And two rows for one coin make
    // the read a lie: selection would count the coin twice and build a plan the node rejects.
    if (value < 0 || vout < 0 || vout > 0xFFFFFFFF || !hex64.hasMatch(txid) || !hex64.hasMatch(asset)) return null;
    if (!seen.add('$txid:$vout')) return null;
    // the four CT keys are part of the row (null for explicit): a row without them — the delta #5 shape — is not this
    // contract
    if (!ctKeys.every(r.containsKey)) return null;
    final ac = r['assetCommitment'], vc = r['valueCommitment'], ab = r['assetBlinder'], vb = r['valueBlinder'];
    if (explicit) {
      // an explicit output has nothing to commit to and nothing to blind
      if (ac != null || vc != null || ab != null || vb != null) return null;
    } else {
      // a confidential output carries ALL FOUR, well-formed; half of anything is a shape we never agreed with the gate
      if (ac is! String || vc is! String || !hex66.hasMatch(ac) || !hex66.hasMatch(vc)) return null;
      // the factors are checked for SHAPE only here: a zero or out-of-range scalar is a real output anyone can send us
      // (Elements accepts an all-zero factor, the gate lists it as it is), so it must not void the read — the coin is
      // read and shown, and [LiquidUtxo.spendable] keeps it out of every plan
      if (ab is! String || vb is! String || !hex64.hasMatch(ab) || !hex64.hasMatch(vb)) return null;
    }
    if (index != 0) continue; // not the key this app signs with: never in a plan, never a reservation of ours
    if (script.toLowerCase() != own) return null; // "index 0" under a script that is not ours: the whole read is a lie
    out.add(LiquidUtxo(
      txid: txid, vout: vout, asset: asset, valueSat: BigInt.from(value), confirmations: conf,
      // the row's own factors, as the gate sent them (display order): never derived, never reversed here
      valueBlinder: explicit ? null : vb as String, assetBlinder: explicit ? null : ab as String,
      valueCommitment: explicit ? null : vc as String, assetCommitment: explicit ? null : ac as String,
    ));
  }
  return out;
}

/// The closed form's DISCOUNT WEIGHT, in WU — the number Elements itself reports as
/// `decoderawtransaction.discountweight`, byte for byte on every shape in the pinned table. [outputScripts]
/// are the scriptPubKey byte counts of the plan's blinded outputs — 22 for a P2WPKH, 34 for a 32-byte
/// program. The fee output is already inside the 222.
int estimateDiscountWeight({required int inputs, required List<int> outputScripts}) {
  var weight = 222 + 274 * inputs;
  for (final s in outputScripts) {
    weight += 178 + 4 * s;
  }
  return weight;
}

/// The same in dvB: the node's `discountvsize` is exactly ceil(discountweight/4) on all 11 measured shapes,
/// so we round the same way it does.
int estimateDvSize({required int inputs, required List<int> outputScripts}) =>
    (estimateDiscountWeight(inputs: inputs, outputScripts: outputScripts) + 3) ~/ 4;

BigInt _feeAt(int dvSize, BigInt rateSatPerKvb) => (BigInt.from(dvSize) * rateSatPerKvb + BigInt.from(999)) ~/ BigInt.from(1000);

/// What one more INPUT costs at this rate — 274 WU of the closed form above. §4 uses it to drop L-BTC rows
/// smaller than the coin that would spend them ("descartar L-BTC com valor ≤ custo do input"): 7 sat at the
/// floor rate, which is the 7–13 sats §4's R7 note describes, measured. Only L-BTC is compared against it —
/// the same figure in DePix units is meaningless (N5).
BigInt liquidInputDustSat(BigInt rateSatPerKvb) => (BigInt.from(274) * rateSatPerKvb + BigInt.from(3999)) ~/ BigInt.from(4000);

/// §4's threshold for FOLDING L-BTC change into the fee: `taxa × (dvsize do output de troco + dvsize do
/// futuro input)` — a change coin is created AND one day spent, so its real cost is both. With a P2WPKH
/// change that is 540 WU = 14 sat at the floor, always more than [liquidInputDustSat]; it is also the
/// ceiling on how far a plan's fee may sit above the rate-derived one.
BigInt liquidFoldSat(BigInt rateSatPerKvb, int changeScriptLength) =>
    (BigInt.from(274 + 178 + 4 * changeScriptLength) * rateSatPerKvb + BigInt.from(3999)) ~/ BigInt.from(4000);

BigInt _clampRate(BigInt? estimate) {
  final floor = BigInt.from(liquidFeeFloorSatPerKvb), ceiling = BigInt.from(liquidFeeCeilingSatPerKvb);
  if (estimate == null) return floor; // /fees answers null on an empty mempool — the normal case (§3.4)
  return estimate < floor ? floor : (estimate > ceiling ? ceiling : estimate);
}

/// A send the user asked for. [forced] are outpoints reserved by an earlier intention: they are included
/// even when they would be dust (§4: a reserved input is exempt from the dust rule), because a rebuild must
/// stay a SUPERSET of the inputs it replaces.
class LiquidSendRequest {
  const LiquidSendRequest({
    required this.network,
    required this.payAsset,
    required this.targetSat,
    required this.recipientScriptLength,
    required this.utxos,
    this.estimateSatPerKvb,
    this.forced = const [],
    this.feeAtLeastSat, // §4: when the estimate is ALREADY at the rate ceiling, the 2× is on the absolute fee (up to the cap) — the rebuild passes this
    this.changeScriptLength = 22, // our own P2WPKH change
  });

  final String network; // 'liquid' | 'liquidtestnet'; the lab passes its policy asset explicitly
  final String payAsset;
  final BigInt targetSat;
  final int recipientScriptLength; // 22 or 34 — it changes the fee, so the plan has to know it
  final List<LiquidUtxo> utxos;
  final BigInt? estimateSatPerKvb; // null when /fees answered null or could not be read
  final List<String> forced;
  final BigInt? feeAtLeastSat; // a fee floor in sat absolute; never changes the shape rules below it
  final int changeScriptLength;

  /// The same request with a different target — what [liquidMaxPayable] asks the selector about.
  LiquidSendRequest withTarget(BigInt value) => LiquidSendRequest(
        network: network, payAsset: payAsset, targetSat: value, recipientScriptLength: recipientScriptLength,
        utxos: utxos, estimateSatPerKvb: estimateSatPerKvb, forced: forced, changeScriptLength: changeScriptLength,
      );
}

/// The chosen coins, the fee and the change — everything except the secrets. [rateSatPerKvb] is the TARGET
/// rate of this variant, which §4's over-pay ceiling needs (for an absolute 2× rebuild the ceiling's rate is
/// fee/dvsize, not the clamped estimate — R6-nit, and this field is what keeps that test honest).
class LiquidSelected {
  LiquidSelected({
    required this.policyAsset,
    required this.payAsset,
    required this.inputs,
    required this.feeSat,
    required this.rateSatPerKvb,
    required this.change,
    required this.dvSizeEstimate,
    required this.targetSat,
    required this.recipientScriptLength,
    required this.changeScriptLength,
  });

  final String policyAsset;
  final String payAsset;
  final List<LiquidUtxo> inputs;
  final BigInt feeSat;
  final BigInt rateSatPerKvb;
  final Map<String, BigInt> change; // per asset; only non-zero entries (DePix change always exists, §4)
  final int dvSizeEstimate;
  final BigInt targetSat;
  final int recipientScriptLength;
  final int changeScriptLength;

  Map<String, BigInt> get paidByAsset {
    final total = <String, BigInt>{};
    for (final u in inputs) {
      total[u.asset] = (total[u.asset] ?? BigInt.zero) + u.valueSat;
    }
    return total;
  }

  /// The blinded outputs this plan will carry: always at least the recipient, which is what §4's "≥1 output
  /// cegado" invariant means. An explicit recipient is refused by the decoder before it gets here.
  int get blindedOutputCount => 1 + change.length;

  /// Inputs == outputs + fee, per asset — the invariant the Rust crate re-checks before it returns a hex.
  bool get balances {
    final paid = paidByAsset;
    for (final asset in {...paid.keys, ...change.keys, policyAsset}) {
      final out = (asset == payAsset ? targetSat : BigInt.zero) +
          (change[asset] ?? BigInt.zero) +
          (asset == policyAsset ? feeSat : BigInt.zero);
      if ((paid[asset] ?? BigInt.zero) != out) return false;
    }
    return true;
  }

  /// The output script lengths, in the order the size model wants — the same list the plan will encode.
  List<int> get outputScripts => [recipientScriptLength, for (final _ in change.keys) changeScriptLength];
}

/// Selects coins and fee, iterating to the fixed point of §4. Returns `(selected, null)` or `(null, why)`;
/// every refusal is a named token, because the answer the user needs differs for each — "não há L-BTC
/// suficiente para pagar a taxa" is not the message for "demasiadas moedas pequenas".
(LiquidSelected?, String?) selectLiquidSend(LiquidSendRequest req, {String? labPolicyAsset}) {
  final policy = liquidPolicyAsset[req.network] ?? labPolicyAsset;
  if (policy == null) return (null, 'REDE');
  if (req.targetSat <= BigInt.zero) return (null, 'VALOR');
  if (req.recipientScriptLength != 22 && req.recipientScriptLength != 34) return (null, 'DESTINATARIO');
  if (req.targetSat >= liquidMaxValue) return (null, 'VALOR');
  // v1 change is our own P2WPKH, always 22 bytes. Every fee and fold number below trusts that length,
  // so any other value is a programming mistake reaching the money path — refused loudly, never modelled.
  if (req.changeScriptLength != 22) return (null, 'INTERNO');

  final rate = _clampRate(req.estimateSatPerKvb);
  final inputDust = liquidInputDustSat(rate);
  final fold = liquidFoldSat(rate, req.changeScriptLength);
  final forced = req.forced.toSet();
  final wanted = {req.payAsset, if (req.payAsset != policy) policy};

  // The pools, largest first, ONE row per coin — parseChainCoins already refuses a coins list with a
  // duplicate outpoint, and direct callers get the same canonicalisation, or a coin would be spent twice.
  final byOutpoint = {for (final u in req.utxos) u.outpoint: u};
  final pool = <String, List<LiquidUtxo>>{};
  // A RESERVED outpoint is resolved against the whole list first, whatever asset it is: §4 says a rebuild
  // is a superset of the inputs it replaces, and a coin reserved for this draft is still this draft's even
  // if the user changed what is being paid — it comes back to us as change. If it is not in the coins read any more
  // (or is no longer spendable), that is GASTA-FORA's path, not the selector's.
  for (final f in forced) {
    final u = byOutpoint[f];
    if (u == null || !u.spendable) return (null, 'RESERVA_FORA');
    pool.putIfAbsent(u.asset, () => []).add(u);
  }
  for (final u in byOutpoint.values) {
    if (!u.spendable || forced.contains(u.outpoint) || !wanted.contains(u.asset)) continue;
    if (u.asset == policy && u.valueSat <= inputDust) continue; // below the cost of spending it: shown, never spent (N5)
    pool.putIfAbsent(u.asset, () => []).add(u);
  }
  for (final rows in pool.values) {
    rows.sort((a, b) => b.valueSat.compareTo(a.valueSat));
  }
  List<LiquidUtxo> forcedOf(String asset) => [for (final u in pool[asset] ?? const <LiquidUtxo>[]) if (forced.contains(u.outpoint)) u];
  // Reserved rows that are neither the paid asset nor the fee asset: they are still this draft's inputs.
  final forcedOthers = [
    for (final asset in pool.keys)
      if (asset != policy && asset != req.payAsset) ...forcedOf(asset),
  ];

  // Whether the plan carries a change output is decided from the SURPLUS of the coins actually chosen, never
  // from an assumed fee. That is what makes this terminate: for a fixed set of inputs the decision is fixed,
  // so a round either returns a plan or raises [need] above what the current coins cover — and then the next
  // round must take strictly more of them. Two dead rounds per input count at most, so the bound below is a
  // guard with a proof behind it, not a hope. Deciding the shape from the assumed fee instead is the bug that
  // made the first version of this loop oscillate forever on a wallet of 100 000 sats and a 99 960 target:
  // 20-sat plan, 26-sat plan, 20-sat plan…
  var need = _feeAt(estimateDvSize(inputs: 1, outputScripts: [req.recipientScriptLength]), rate); // the cheapest real plan
  for (var round = 0; round < 2 * liquidMaxInputs + 4; round++) {
    // 1. the coins. The fee is ALWAYS paid in the policy asset, so a DePix send needs at least one L-BTC
    //    input (§4) and an L-BTC send needs target + fee.
    final forFee = _take(pool[policy] ?? const [], req.payAsset == policy ? req.targetSat + need : need, forcedOf(policy));
    if (forFee == null) return (null, req.payAsset == policy ? 'SALDO_INSUFICIENTE' : 'LBTC_NAO_COBRE_FEE');
    final forPay = req.payAsset == policy ? forFee : _take(pool[req.payAsset] ?? const [], req.targetSat, forcedOf(req.payAsset));
    if (forPay == null) return (null, 'SALDO_INSUFICIENTE');
    final inputs = <String, LiquidUtxo>{
      // The reserved coins of a third asset are in too (§4: the rebuild is a superset of what it replaces);
      // their value comes back to us as a change output below.
      for (final u in [...forFee, ...forPay, ...forcedOthers]) u.outpoint: u,
    }.values.toList();
    if (inputs.length > liquidMaxInputs) return (null, 'MUITAS_MOEDAS');

    final paid = <String, BigInt>{};
    for (final u in inputs) {
      paid[u.asset] = (paid[u.asset] ?? BigInt.zero) + u.valueSat;
    }

    // 2. every non-fee asset comes back in full: a DePix leftover is always a change output, of any value
    //    ≥ 1, because the fee output can only be L-BTC (§4). Reserved coins of a third asset too.
    final change = <String, BigInt>{};
    for (final entry in paid.entries) {
      if (entry.key == policy) continue;
      final left = entry.value - (entry.key == req.payAsset ? req.targetSat : BigInt.zero);
      if (left < BigInt.zero) return (null, 'INTERNO'); // the take above covers the target; a bug if it does not
      if (left > BigInt.zero) change[entry.key] = left;
    }

    // 3. the fee asset: what is left after the target, and which shape the plan has.
    final available = (paid[policy] ?? BigInt.zero) - (req.payAsset == policy ? req.targetSat : BigInt.zero);
    final bareOuts = [req.recipientScriptLength, for (final _ in change.keys) req.changeScriptLength];
    final bareFee = _feeAt(estimateDvSize(inputs: inputs.length, outputScripts: bareOuts), rate);
    final surplus = available - bareFee;
    if (surplus < BigInt.zero) {
      need = bareFee; // these coins cannot pay even the cheapest shape: ask for more next round
      continue;
    }
    if (surplus <= fold) {
      // No change output for the fee asset: the remainder goes into the fee. Cheaper than creating an output
      // we would one day have to spend again, and [fold] is the ceiling §4 writes the rule in.
      var feeSat = bareFee + surplus;
      if (req.feeAtLeastSat != null && req.feeAtLeastSat! > feeSat) {
        // §4's absolute 2× (the estimate is already at the rate ceiling): the remainder goes to the fee
        // anyway — reaching the target is just a bigger fee; if THESE coins cannot reach it, take more.
        if (req.feeAtLeastSat! > available) {
          need = req.feeAtLeastSat!;
          continue;
        }
        feeSat = req.feeAtLeastSat!;
      }
      if (feeSat > BigInt.from(liquidFeeCapSat)) return (null, 'FEE_ACIMA_TETO');
      return _accept(req, policy, rate, inputs, change, feeSat, bareOuts);
    }
    final outs = [...bareOuts, req.changeScriptLength];
    var withChange = _feeAt(estimateDvSize(inputs: inputs.length, outputScripts: outs), rate);
    if (req.feeAtLeastSat != null && req.feeAtLeastSat! > withChange) {
      final want = req.feeAtLeastSat!;
      if (available < want) {
        need = want; // the absolute target needs more coins — the same rule as the fee threshold above
        continue;
      }
      // the raised fee eats the change: when what remains could no longer be a valid change anyway, fold
      // it into the fee — the no-change shape, always cheaper than an output one day spent again.
      if (available - want <= fold) {
        if (available > BigInt.from(liquidFeeCapSat)) return (null, 'FEE_ACIMA_TETO');
        return _accept(req, policy, rate, inputs, change, available, bareOuts);
      }
      withChange = want;
    }
    if (available < withChange) {
      need = withChange; // §4's threshold says the output is worth paying for — take another coin for it
      continue;
    }
    if (withChange > BigInt.from(liquidFeeCapSat)) return (null, 'FEE_ACIMA_TETO');
    change[policy] = available - withChange;
    return _accept(req, policy, rate, inputs, change, withChange, outs);
  }
  return (null, 'SELECAO_NAO_CONVERGE');
}

/// The last gate before anything is handed to the caller: the plan must balance per asset, must carry at least
/// one blinded output, and every value in it must stay under the crate's 2^52. If it does not, the bug is
/// here and the send must not happen — the crate would refuse it anyway, and a refusal at the fee stage is a
/// rascunho death, never a stuck "verificando".
(LiquidSelected?, String?) _accept(
  LiquidSendRequest req,
  String policy,
  BigInt rate,
  List<LiquidUtxo> inputs,
  Map<String, BigInt> change,
  BigInt feeSat,
  List<int> outputScripts,
) {
  final sel = LiquidSelected(
    policyAsset: policy, payAsset: req.payAsset, inputs: inputs, feeSat: feeSat, rateSatPerKvb: rate,
    change: change, dvSizeEstimate: estimateDvSize(inputs: inputs.length, outputScripts: outputScripts),
    targetSat: req.targetSat, recipientScriptLength: req.recipientScriptLength, changeScriptLength: req.changeScriptLength,
  );
  if (!sel.balances) return (null, 'INTERNO');
  if (sel.blindedOutputCount < 1) return (null, 'INTERNO');
  if (sel.targetSat >= liquidMaxValue || sel.change.values.any((v) => v >= liquidMaxValue)) return (null, 'VALOR');
  return (sel, null);
}

/// Largest-first, stopping as soon as the target is covered, and always including the reserved inputs — so a
/// rebuild stays a superset of what it replaces. Null when the pool cannot cover the target at all.
List<LiquidUtxo>? _take(List<LiquidUtxo> rows, BigInt target, List<LiquidUtxo> forced) {
  final chosen = <String, LiquidUtxo>{for (final u in forced) u.outpoint: u};
  var total = forced.fold<BigInt>(BigInt.zero, (a, u) => a + u.valueSat);
  for (final u in rows) {
    if (total >= target) break;
    if (chosen.containsKey(u.outpoint)) continue;
    chosen[u.outpoint] = u;
    total += u.valueSat;
  }
  return total < target ? null : chosen.values.toList();
}

/// §4's "máximo" — the largest target THIS selector will actually build, so the confirmation sheet can offer
/// "tudo" and never be refused after the user presses it. The coin set is exactly what the selector builds —
/// every reserved pay-asset row, filled with the largest non-reserved ones the remaining input seats allow —
/// and every candidate is confirmed by the selector itself. For the policy asset the fee comes out of the same
/// coins, so the maximum lies within one worst-plan fee below the sum and a one-sat descent is exact (at
/// sum − fee(the most expensive plan the cap allows) the surplus equals the fee, surplus ≤ fold folds, the
/// plan is accepted). For a DePix send the fee is never DePix, so the candidates are the PREFIX SUMS of the
/// optional coins plus the reserved ones, highest first: a prefix endpoint carries no DePix change — the
/// cheapest plan for those coins — and when the L-BTC cannot fund a plan, the answer is the next prefix
/// (fewer inputs, a smaller fee), not a few DePix units lower.
/// ponytail: ≤ ~1.7k selector calls (20 inputs) at the ceiling rate, ~180 at the floor; bisect if ever slow.
BigInt liquidMaxPayable(LiquidSendRequest req, {String? labPolicyAsset}) {
  final policy = liquidPolicyAsset[req.network] ?? labPolicyAsset;
  if (policy == null) return BigInt.zero;
  final rate = _clampRate(req.estimateSatPerKvb);
  final inputDust = liquidInputDustSat(rate);
  final forced = req.forced.toSet(); // the selector dedups; so do we, or a row is charged twice
  // A reserved row that is not in the coins read (or not spendable) makes the selector refuse EVERY target with
  // RESERVA_FORA, so there is no maximum to offer — GASTA-FORA owns that path.
  final byOutpoint = {for (final u in req.utxos) u.outpoint: u};
  final forcedRows = {for (final o in forced) o: ?byOutpoint[o]}; // a null row skips the entry entirely
  if (forcedRows.length < forced.length || forcedRows.values.any((u) => !u.spendable)) return BigInt.zero;

  // Input seats for the pay asset: the cap is shared with the rows the plan needs for other reasons —
  // reserved rows of any OTHER asset, and (for a DePix send) one policy-asset coin to pay the fee in,
  // unless a reserved row already is that coin. Reserved rows of the PAID asset take pay seats like any
  // other pay coin; they are not charged twice.
  final foreignSeats = forcedRows.values.where((u) => u.asset != req.payAsset).length;
  final feeSeat = req.payAsset == policy || forcedRows.values.any((u) => u.asset == policy) ? 0 : 1;
  final seats = liquidMaxInputs - foreignSeats - feeSeat;
  if (seats < 1) return BigInt.zero;

  // The same pool the selector will see, one row per coin, its dust rule included — or the input count
  // (and so the fee) here would not be the one the plan actually carries.
  final eligible = [
    for (final u in byOutpoint.values)
      if (u.spendable && u.asset == req.payAsset && (u.asset != policy || u.valueSat > inputDust || forced.contains(u.outpoint))) u,
  ];
  final reservedPay = eligible.where((u) => forced.contains(u.outpoint)).toList();
  if (reservedPay.length > seats) return BigInt.zero; // the reserved rows alone exceed the cap: MUITAS_MOEDAS
  final optional = [for (final u in eligible) if (!forced.contains(u.outpoint)) u]..sort((a, b) => b.valueSat.compareTo(a.valueSat));
  final fill = optional.take(seats - reservedPay.length).toList();
  final base = reservedPay.fold<BigInt>(BigInt.zero, (a, u) => a + u.valueSat);

  // Every candidate is capped at the largest value the crate signs (its 2^52 limit is exclusive).
  BigInt cap(BigInt v) => v < liquidMaxValue ? v : liquidMaxValue - BigInt.one;
  bool accepted(BigInt target) => selectLiquidSend(req.withTarget(target), labPolicyAsset: labPolicyAsset).$1 != null;

  if (req.payAsset != policy) {
    var candidate = base + fill.fold<BigInt>(BigInt.zero, (a, u) => a + u.valueSat);
    for (var j = fill.length; j >= 0; j--) {
      final v = cap(candidate);
      if (v > BigInt.zero && accepted(v)) return v;
      if (j > 0) candidate -= fill[j - 1].valueSat; // the next prefix: one fewer DePix input, a smaller fee
    }
    return BigInt.zero; // the L-BTC cannot fund the fee at any target — no maximum exists for this draft
  }

  final sum = base + fill.fold<BigInt>(BigInt.zero, (a, u) => a + u.valueSat);
  if (sum <= BigInt.zero) return BigInt.zero;
  // The most expensive plan this request could carry: every input, the recipient, and a change output for
  // every asset that could come back. No real plan costs more, so no accepted target sits further below the
  // sum than this — the first accepted value in the descent is the true maximum.
  final window = _feeAt(
    estimateDvSize(inputs: liquidMaxInputs, outputScripts: [
      req.recipientScriptLength,
      req.changeScriptLength,
      for (var i = 0; i < foreignSeats; i++) req.changeScriptLength,
    ]),
    rate,
  );
  final upper = cap(sum);
  for (var candidate = upper; candidate >= upper - window && candidate > BigInt.zero; candidate -= BigInt.one) {
    if (accepted(candidate)) return candidate;
  }
  return BigInt.zero;
}

/// The plan JSON the Rust crate signs — the exact shape of rust/liquid-send/tests/plan_contract.rs, and the
/// contract of §6: the plan carries the NETWORK and the POLICY ASSET explicitly, because the regtest has
/// both different. The policy asset comes from [LiquidSelected] itself — the one the balances were checked
/// against — never a fresh argument that could drift from it. The secrets are arguments, never stored here:
/// the WIF of our key for every input (v1 has ONE key, so every row is ours), and our blinding private key
/// for our own change — which the crate REQUIRES for an output whose script equals an input script
/// (OUT_OWN_KEY_NO_BLINDER), the normal case.
String liquidPlanJson({
  required LiquidSelected sel,
  required String network,
  required String ownScriptPubKey,
  required String ownWif,
  required String recipientAddress,
  required String changeAddress,
  required String changeBlindingPrivateKey,
}) {
  int sat(BigInt v) => v.toInt(); // the caller is bounded by liquidMaxValue (2^52), the crate's own limit
  // The selector's own invariant, asserted at the trust boundary: an unbalanced plan is refused by the
  // crate anyway, but a bug that reaches HERE needs a name (and pays nothing).
  if (!sel.balances) throw StateError('INTERNO');
  return jsonEncode({
    'network': network,
    'policy_asset': sel.policyAsset,
    'inputs': [
      for (final u in sel.inputs)
        {
          'txid': u.txid,
          'vout': u.vout,
          'asset': u.asset,
          'value_sat': sat(u.valueSat),
          'script_pubkey': ownScriptPubKey,
          'private_key': ownWif,
          if (u.valueBlinder != null) 'value_blinder': u.valueBlinder,
          if (u.assetBlinder != null) 'asset_blinder': u.assetBlinder,
          if (u.valueCommitment != null) 'value_commitment': u.valueCommitment,
          if (u.assetCommitment != null) 'asset_commitment': u.assetCommitment,
        },
    ],
    'outputs': [
      {'address': recipientAddress, 'asset': sel.payAsset, 'value_sat': sat(sel.targetSat)},
      for (final entry in sel.change.entries)
        {'address': changeAddress, 'asset': entry.key, 'value_sat': sat(entry.value), 'blinding_private_key': changeBlindingPrivateKey},
    ],
    'fee_sat': sat(sel.feeSat),
  });
}
