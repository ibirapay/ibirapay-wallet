// P7 slice 5 — the orchestrator between the "Enviar" sheet and the reviewed machine.
// The decisions stay exactly where PR#23 put them (liquid_send_intents.dart, pure); the driver stays
// the only thing that talks to the gate; the build stays the FFI contract of §6. This file only runs
// the actions the decisions name, and maps them to a handful of states the UI can render. The states
// are ASCII tokens — the sheet maps every one of them through tr(), per the i18n gate.
//
// States the sheet gets back:
//   sent          the node accepted the hex; the poll owns >=2 conf (the record says "em verificação")
//   refused       RECUSADA reached with its C2 guard proven (§4) — nothing was paid
//   gasta_fora    GASTA-FORA proven (the §3.2 pairing) — the money left through another spend
//   ask           a variant nothing ever acknowledged: only the user can decide to re-POST (R6-nit)
//   verificando   still unresolved (infra, 0-conf, retry scheduled) — the record exists, nothing to pay again
//   closed        another intention is verificando — this send never started (one at a time, §4)
//   retry_later   re-verification itself was blocked (infra): nothing was sent, try again shortly
//   build_failed  the local build refused; detail names the reason token — nothing was written or POSTed
import 'package:liquid_send_flutter/liquid_send_flutter.dart';

import 'blech32.dart';
import 'i18n.dart';
import 'liquid_send_build.dart';
import 'liquid_send_gate.dart';
import 'liquid_send_intents.dart';
import 'liquid_send_policy.dart';
import 'stable_send.dart' show SendError;

typedef FeesReader = Future<({bool ok, BigInt? rate})> Function();

/// "1", "1,5", "0,00000001" -> satoshi. Never a double; the same rule as stable amounts refuses what
/// could be read two ways ("1.000") instead of guessing. 8 places — Liquid amounts are satoshi (§5: the
/// places are a display concern, the input field is where they exist).
BigInt parseLiquidAmount(String text) {
  final t = text.trim();
  if (t.isEmpty) throw SendError(tr('st.enterAmount'));
  final m = RegExp(r'^(\d+)(?:[.,](\d+))?$').firstMatch(t);
  if (m == null) throw SendError(tr('st.badAmount'));
  final frac = m[2] ?? '';
  if (frac.length > 8) throw SendError(tr('st.decimals', {'n': 8}));
  if (frac.length == 3 && m[1]!.length <= 3 && !m[1]!.startsWith('0')) {
    final decimal = frac.replaceFirst(RegExp(r'0+$'), '');
    throw SendError(tr('st.ambiguous', {'t': t, 'a': '${m[1]}$frac', 'b': '${m[1]}${decimalSeparator()}${decimal.isEmpty ? '0' : decimal}'}));
  }
  final v = BigInt.parse(m[1]!) * BigInt.from(100000000) + BigInt.parse(frac.padRight(8, '0'));
  if (v == BigInt.zero) throw SendError(tr('st.zero'));
  return v;
}

class LiquidQuote {
  const LiquidQuote({required this.selected, required this.planJson, required this.recipient, required this.payAsset, required this.targetSat, required this.utxos});
  final LiquidSelected selected;
  final String planJson; // quoted, then signed — the confirmation sheet shows exactly what submit will build
  final String recipient;
  final String payAsset;
  final BigInt targetSat;
  final List<LiquidUtxo> utxos; // the exact coins read (/chain/balance, index 0) the plan was made from — mayOpenNew re-verifies against THIS snapshot (R8-minor: fixed order)
}

typedef LiquidFlowResult = ({String state, String? detail});

class LiquidSendFlow {
  LiquidSendFlow({
    required this.driver,
    required this.store,
    required this.network, // 'liquid' | 'liquidtestnet' — the plan carries it explicitly (§6)
    required this.wif,
    required this.scriptPubKey,
    UtxosReader? readUtxos,
    TxProber? probeTx,
    FeesReader? readFees,
    this._build,
    DateTime Function()? clock,
    this.f3Window = const Duration(minutes: 5),
  })  : _utxos = readUtxos ?? ((_) async => await driver.gate?.coins()),
        _tx = probeTx ?? ((a, t) async => await driver.gate?.probe(address: a, txid: t) ?? TxProbe.blocked),
        _fees = readFees ?? (() async => await driver.gate?.fees(address: driver.address) ?? (ok: false, rate: null)),
        _clock = clock ?? DateTime.now;

  final LiquidSendDriver driver;
  final LiquidIntentStore store;
  final String network;
  final String wif;
  final String scriptPubKey;
  final UtxosReader _utxos;
  final TxProber _tx;
  final FeesReader _fees;
  final NativeBuild? _build;
  final DateTime Function() _clock;
  final Duration f3Window;

  /// The real library, opened on first use — not at startup, and never in tests (which inject [build]).
  static LiquidSendLib? _lib;
  String _defaultBuild(String planJson) => (_lib ??= LiquidSendLib.open()).buildAndSign(planJson);

  String get _hrp => network == 'liquid' ? 'lq' : 'tlq'; // v1 pays lq1 only (§5)

  /// The decoder's last step is re-encoding and comparing (§5), so a refusal here means the string is
  /// not payable — nothing is quoted, let alone signed. The plan will carry this exact string.
  Future<({LiquidQuote? q, String? why})> quote({required String payAsset, required BigInt targetSat, required String recipient}) async {
    final (dec, why) = blech32Decode(recipient, hrp: _hrp);
    if (dec == null) return (q: null, why: 'ADDRESS:$why');
    final rows = await _utxos(driver.address);
    if (rows == null) return (q: null, why: 'UTXOS');
    final fees = await _fees();
    // one snapshot for everything: reservations forced, selection, and the mayOpenNew re-verification
    // in send() all rest on THIS read (round 3: a second read could force a coin the plan never saw).
    final forced = await driver.forcedOutpoints(utxos: rows);
    if (forced == null) return (q: null, why: 'UTXOS');
    final (sel, refusal) = selectLiquidSend(LiquidSendRequest(
      network: network,
      payAsset: payAsset,
      targetSat: targetSat,
      recipientScriptLength: dec.program.length == 32 ? 34 : 22,
      utxos: rows,
      estimateSatPerKvb: fees.rate,
      forced: forced.toList(),
    ));
    if (sel == null) return (q: null, why: 'SELECT:$refusal');
    final planJson = liquidPlanJson(
      sel: sel, network: network,
      ownScriptPubKey: scriptPubKey, ownWif: wif,
      recipientAddress: recipient,
      changeAddress: driver.address, changeBlindingPrivateKey: driver.blinder,
    );
    return (q: LiquidQuote(selected: sel, planJson: planJson, recipient: recipient, payAsset: payAsset, targetSat: targetSat, utxos: rows), why: null);
  }

  // One mutation lane per flow: every operation that reads the store and writes it back (send, resume,
  // poll, answerAsk) runs serialized, so a poll that loaded V1 can never overwrite a V1+V2 a rebuild
  // just wrote. The app holds exactly one flow; that is the whole scope of the race.
  Future<void> _tail = Future.value();
  Future<T> _locked<T>(Future<T> Function() body) {
    final run = _tail.then((_) => body());
    _tail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  /// Build, write, POST — in that order, which is the whole anti-double-pay design (R6-MAJOR).
  Future<LiquidFlowResult> send(LiquidQuote q) => _locked(() async {
    // The re-verification before ANY new intention (driver.mayOpenNew, PR#23): a terminal one whose coins
    // reappear or whose variant hits decides itself first; a hit means this same payment would confirm
    // twice, and nothing opens. The snapshot is the quote's own read — the reviewed fixed-order rule.
    if (!await driver.mayOpenNew(planUtxos: q.utxos)) {
      // two different NOs: another send being verified (the user waits for IT) vs the re-verification
      // itself being blocked by infrastructure (nothing is happening — try again, nothing was sent).
      final anyVerificando = (await store.all()).any((o) => o.status == liquidIntentVerificando);
      return anyVerificando ? (state: 'closed', detail: null) : (state: 'retry_later', detail: null);
    }
    final (pair, err) = liquidReadBuilt(_build ?? _defaultBuild, q.planJson);
    if (pair == null) return (state: 'build_failed', detail: err);
    final fresh = newLiquidIntent(
      id: _clock().microsecondsSinceEpoch.toRadixString(36),
      asset: q.payAsset, recipient: q.recipient, amountSat: q.targetSat.toString(),
      hex: pair.hex, txid: pair.txid,
      outpoints: [for (final u in q.selected.inputs) u.outpoint],
      feeSat: q.selected.feeSat, // persisted with the variant: a later reconstruction must beat THIS number, even after a restart
    );
    final posted = await driver.createAndPost(fresh);
    if (posted == null) return (state: 'closed', detail: null); // the store refused: one at a time is ENFORCED there
    return _afterPost(posted.intent, posted.intent.variants.length - 1, posted.answer);
  });

  // ---------------------------------------------------------------- POST answers

  /// One entry point for every POST answer, then RUN the actions the decision names. The loop is short
  /// by construction: a rebuild only happens with a strictly higher fee than the variant it replaces —
  /// and that fee travels IN the record (LiquidSendVariant.feeSat), so ASK, restart and F3 re-POSTs are
  /// guarded exactly like a fresh send (round 4). lookup/resolve each re-enter once with fresh gate facts.
  Future<LiquidFlowResult> _afterPost(LiquidIntent i, int variantIndex, SendAnswer answer, {int resolveBudget = 1}) async {
    switch (answer.status) {
      case 'delivered':
      case 'lookup':
        {
          // The ack of a re-POST (a rebuild, an F3, an ask) must be WRITTEN like createAndPost writes the
          // first one — an acknowledged variant that records itself unacknowledged would be ASKed about
          // on the next resume. Same ack-only application as the driver's; its actions decide the rest:
          // a `delivered` naming a txid that is NOT ours is not an acceptance (resolve, R3-6).
          final d = onSendAnswer(i, variantIndex, answer, rebuildPossible: false, utxosOk: false, visibleOutpoints: const {}, ownProbes: const []);
          if (d.intent != null) await store.put(d.intent!);
          final base = d.intent ?? i;
          if (d.actions.contains('resolve')) return _resolve(base, resolveBudget);
          if (answer.status == 'delivered') return (state: 'sent', detail: null); // the poll owns >=2 conf from here
          return _doLookup(base);
        }
      case 'definitiva':
        {
          final rows = await _utxos(driver.address);
          final probes = await _ownProbes(i);
          final rebuild = answer.isMinFee ? await _rebuild(i) : null;
          final d = onSendAnswer(i, variantIndex, answer,
              rebuildPossible: rebuild != null,
              rebuildHex: rebuild?.$1, rebuildTxid: rebuild?.$2, rebuildOutpoints: rebuild?.$3, rebuildFeeSat: rebuild?.$4,
              utxosOk: rows != null,
              visibleOutpoints: {for (final r in rows ?? const <LiquidUtxo>[]) r.outpoint},
              ownProbes: probes);
          if (d.intent != null) await store.put(d.intent!);
          if (d.actions.contains('post')) {
            final next = d.intent!;
            final again = await driver.postVariant(next, next.variants.length - 1);
            return _afterPost(next, next.variants.length - 1, again);
          }
          if (d.actions.contains('lookup')) return _doLookup(d.intent!);
          if (d.actions.contains('resolve')) return _resolve(d.intent!, resolveBudget);
          return _stateOf(d.intent ?? i);
        }
      default:
        return _resolve(i, resolveBudget); // unknown: the /tx path decides, nothing is concluded here (R3-6)
    }
  }

  Future<List<TxProbe>> _ownProbes(LiquidIntent i) async => [for (final v in i.variants) await _tx(driver.address, v.txid)];

  /// The 2x rebuild (§4): re-select at TWICE the estimated rate, forcing every input of every earlier
  /// variant — the superset makes the old hex unable to confirm beside the new one. EXACTLY one
  /// reconstruction exists per intention (a second min-fee faces the RECUSADA guard, not another loop),
  /// and when we know the fee it replaces, the replacement must be strictly more expensive: commitments
  /// are randomized, so a same-fee "reconstruction" would be a new txid forever rejected by the same
  /// min fee — an endless loop of identical economics, and at the rate ceiling it means none exists.
  Future<(String, String, List<String>, BigInt)?> _rebuild(LiquidIntent i) async {
    if (i.variants.length != 1) return null; // EXACTLY one reconstruction per intention (§4); the second rejection faces the guard, not another loop
    // The number the replacement must beat travels in the record it replaces — always the LAST variant,
    // the only one whose POST can be answered here. A record written before fees were persisted has no
    // known fee: a reconstruction is declined, never guessed at (§4's guard is a comparison, not a hope).
    final lastFee = i.variants.last.feeSat;
    if (lastFee == null) return null;
    final rows = await _utxos(driver.address);
    if (rows == null) return null;
    final (dec, why) = blech32Decode(i.recipient, hrp: _hrp);
    if (dec == null) return null;
    final fees = await _fees();
    // §4, measured off the spec's own words: the 2× is on the RATE with a clamp at the ceiling; if the
    // estimate is ALREADY at the ceiling, the 2× moves to the ABSOLUTE fee (up to the cap) — doubling a
    // clamped rate would produce the same plan and the loop would never end.
    final rate = fees.rate;
    final atCeiling = rate != null && rate >= BigInt.from(liquidFeeCeilingSatPerKvb);
    final feeAtLeast = atCeiling
        ? (lastFee * BigInt.two < BigInt.from(liquidFeeCapSat) ? lastFee * BigInt.two : BigInt.from(liquidFeeCapSat))
        : null;
    final forced = {for (final v in i.variants) ...v.outpoints};
    final (sel, _) = selectLiquidSend(LiquidSendRequest(
      network: network, payAsset: i.asset, targetSat: BigInt.parse(i.amountSat),
      recipientScriptLength: dec.program.length == 32 ? 34 : 22,
      utxos: rows,
      estimateSatPerKvb: rate == null ? null : rate * BigInt.two,
      forced: forced.toList(),
      feeAtLeastSat: feeAtLeast,
    ));
    if (sel == null) return null;
    if (sel.feeSat <= lastFee) return null; // no strictly more expensive plan exists: no reconstruction
    final planJson = liquidPlanJson(
      sel: sel, network: network, ownScriptPubKey: scriptPubKey, ownWif: wif,
      recipientAddress: i.recipient, changeAddress: driver.address, changeBlindingPrivateKey: driver.blinder,
    );
    final (pair, _) = liquidReadBuilt(_build ?? _defaultBuild, planJson);
    if (pair == null) return null;
    if (i.variants.any((v) => v.txid == pair.txid)) return null; // same hex: no reconstruction exists
    return (pair.hex, pair.txid, [for (final u in sel.inputs) u.outpoint], sel.feeSat);
  }

  /// `lookup`: what /tx says about OUR variants, what /utxos proves about OUR inputs, and whether
  /// another intention of OURS reserved the inputs that are gone (N1: name who — the machine persists it).
  Future<LiquidFlowResult> _doLookup(LiquidIntent i) async {
    final rows = await _utxos(driver.address);
    final probes = await _ownProbes(i);
    final visible = {for (final r in rows ?? const <LiquidUtxo>[]) r.outpoint};
    String? spentBy;
    if (rows != null) {
      // N1: name WHO spent our coins — but only a PROVEN owner. A shared reservation that is gone proves
      // nothing by itself (an outside spend erases it too); the owner is the other intention whose variant
      // SPENT a gone input and whose /tx says that variant is IN. A terminal owner of a hit reopens for
      // its own poll (the reviewed rule: a hit returns the owner to verificando, never straight to confirmada).
      final gone = {for (final op in i.reservations) if (!visible.contains(op)) op};
      for (final other in await store.all()) {
        if (other.id == i.id || !other.reservations.any((op) => gone.contains(op))) continue;
        final op2 = await _ownProbes(other);
        for (var k = 0; k < other.variants.length; k++) {
          if (op2[k].isHit && other.variants[k].outpoints.any((op) => gone.contains(op))) {
            spentBy = other.id;
            final rd = reopenOnHit(other);
            if (rd.intent != null) await store.put(rd.intent!);
            break;
          }
        }
        if (spentBy != null) break;
      }
    }
    final d = lookupOutcome(i, ownProbes: probes, visibleOutpoints: visible, utxosOk: rows != null, spentByOtherIntentId: spentBy);
    if (d.intent != null) await store.put(d.intent!);
    return _stateOf(d.intent ?? i);
  }

  /// `resolve` (the answer never arrived, or named another txid): ask /tx about every variant first,
  /// then the resume rule — which knows the difference between recognised, re-POSTable, and ASKable.
  /// The automatic re-POST has ONE attempt per entering operation ([resolveBudget]): an unresolved
  /// resolve→repost→resolve cycle releases the lane and leaves the record verificando — the poll and the
  /// next resume pick it up, and the user is never made to wait on a loop that cannot decide.
  Future<LiquidFlowResult> _resolve(LiquidIntent i, int resolveBudget) async {
    final rows = await _utxos(driver.address);
    final probes = await _ownProbes(i);
    final d = resumeIntent(i,
        ownProbes: probes,
        utxosOk: rows != null,
        visibleOutpoints: {for (final r in rows ?? const <LiquidUtxo>[]) r.outpoint});
    if (d.intent != null) await store.put(d.intent!);
    final base = d.intent ?? i;
    switch (d.actions.isEmpty ? 'none' : d.actions.first) {
      case 'repost':
        if (resolveBudget <= 0) return _stateOf(base); // the ONE automatic attempt is spent: release the lane, the poll decides later
        final again = await driver.postVariant(base, base.variants.length - 1);
        return _afterPost(base, base.variants.length - 1, again, resolveBudget: resolveBudget - 1);
      case 'lookup':
        return _doLookup(base);
      case 'ask':
        return (state: 'ask', detail: base.id);
      default:
        return _stateOf(base); // 'none' (a hit — the poll owns it) or retry-query: the record stays verificando
    }
  }

  /// The user answered the ask (R6-nit): yes re-POSTs the EXACT last-written hex the record holds —
  /// never a rebuild, never a new plan; no leaves the record verificando, where every later resume asks again.
  Future<LiquidFlowResult> answerAsk(String intentId, {required bool resend}) => _locked(() async {
    final i = (await store.all()).where((o) => o.id == intentId).firstOrNull;
    if (i == null || i.status != liquidIntentVerificando || !resend) return (state: 'verificando', detail: null);
    final again = await driver.postVariant(i, i.variants.length - 1);
    return _afterPost(i, i.variants.length - 1, again); // the replaced fee comes from the record itself, so the rebuild guards apply after an ask too
  });

  LiquidFlowResult _stateOf(LiquidIntent i) => (
        state: switch (i.status) {
          liquidIntentConfirmada => 'sent',
          liquidIntentRecusada => 'refused',
          liquidIntentGastaFora => 'gasta_fora',
          _ => 'verificando',
        },
        // the §3.2 message names WHO spent our coins — the record holds it (gastoPor), the sheet shows it.
        detail: i.status == liquidIntentGastaFora ? i.gastoPor : null,
      );

  // ---------------------------------------------------------------- the background loop

  /// After a start/restart: run the resume for every verificando intention. Returns the ids the UI must
  /// ASK about — nothing may be re-POSTed on those without the user (R6-nit).
  Future<List<String>> resume() => _locked(() async {
    final rows = await _utxos(driver.address);
    final answers = await driver.resumeAfterRestart(utxos: rows);
    final ask = <String>[];
    for (final entry in answers.entries) {
      final i = (await store.all()).firstWhere((o) => o.id == entry.key);
      switch (entry.value) {
        case 'repost':
          final again = await driver.postVariant(i, i.variants.length - 1);
          await _afterPost(i, i.variants.length - 1, again);
        case 'ask':
          ask.add(entry.key);
        case 'lookup':
          await _doLookup(i);
        default: // 'none', 'retry-query': the driver already proved nothing else may be decided now
          break;
      }
    }
    return ask;
  });

  /// The poll: /tx every variant of every verificando intention. >=2 conf CONFIRMS, conf<0 looks up,
  /// and a 0-conf hit older than [f3Window] re-POSTS THAT variant — the one the poll SAW, not the
  /// newest (F3=qtp#5, R7-minor). "Seen at 0-conf since" is in memory only on purpose: losing it across
  /// a restart only delays a re-POST that is always safe to repeat.
  final Map<String, DateTime> _zeroSince = {};
  Future<void> poll() => _locked(() async {
    for (final i in await store.all()) {
      if (i.status != liquidIntentVerificando) continue;
      final probes = await _ownProbes(i);
      final d = applyPoll(i, probes);
      final base = d.intent ?? i;
      if (d.intent != null) await store.put(d.intent!);
      if (probes.any((p) => p.isHit && (p.confirmations ?? -1) == 0)) {
        _zeroSince.putIfAbsent(base.id, _clock);
      } else {
        _zeroSince.remove(base.id);
      }
      if (d.actions.contains('lookup')) {
        await _doLookup(base);
        continue;
      }
      final seen = _zeroSince[base.id];
      final idx = f3RepostIndex(probes, windowElapsed: seen != null && !_clock().isBefore(seen.add(f3Window)));
      if (idx != null) {
        _zeroSince.remove(base.id);
        final again = await driver.postVariant(base, idx);
        await _afterPost(base, idx, again);
      }
    }
  });
}
