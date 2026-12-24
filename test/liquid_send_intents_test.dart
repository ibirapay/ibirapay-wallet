// The state machine of docs/LIQUID-SEND.md §4 — the rules with qtp numbers ARE the test names. Money
// path: every terminal needs its guard, every restart resumes, nothing terminalises on infra noise.
// The decisions are pure; the driver is tested with a fake gate and MemoryLiquidIntentStore, and the
// clients are tested against a real fake HTTP gate (the /send body rule is a wire rule, not a pure one).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:wallet/liquid_balances.dart' show liquidGateUrl;
import 'package:wallet/liquid_chain.dart';
import 'package:wallet/liquid_send_gate.dart';
import 'package:wallet/liquid_send_intents.dart';
import 'package:wallet/liquid_send_policy.dart';
import 'package:wallet/wallet_seed.dart';

import 'memory_secret_store.dart';

final txA = 'cc' * 32, txB = 'dd' * 32, txC = 'ee' * 32;
final opA = '${'a' * 64}:0', opB = '${'b' * 64}:0', opC = '${'c' * 64}:0';

LiquidIntent intent(String id, {String status = liquidIntentVerificando, List<(List<String>, String, bool)> vs = const []}) =>
    LiquidIntent(
        id: id, asset: 'bb' * 32, recipient: 'lq1qqdummy', amountSat: '100000', status: status,
        variants: [for (final (ops, txid, posted) in vs) LiquidSendVariant(hex: 'ff$ops', txid: txid, outpoints: ops, posted: posted)]);

final hit2 = TxProbe.hitAt(2);
final hit0 = TxProbe.hitAt(0);
final neg = TxProbe.negative;
final conflicted = TxProbe.ofBody({'confirmations': -1}, status: 200); // the §3.3 third class, exactly as the client builds it

LiquidUtxo row(String txid, int vout) =>
    LiquidUtxo(txid: txid, vout: vout, asset: 'bb' * 32, valueSat: BigInt.from(100000), confirmations: 5);

void main() {
  test('the client classifies /tx into exactly three answers, and conf<0 keeps its number (§3.3)', () {
    expect(conflicted.isNegative, isTrue);
    expect(conflicted.isConflicted, isTrue); // the number survives: conflicted != not-found (R8-nit)
    expect(neg.isConflicted, isFalse);
    // the gate's OWN body code is the only 404 that means not-found; a bare one is infra (F4=qtp#4):
    expect(TxProbe.ofBody(null, status: 0, code: 'BTC_NOT_FOUND').isNegative, isTrue);
    expect(TxProbe.ofBody(null, status: 0, code: 'BTC_UPSTREAM_404'), same(TxProbe.blocked));
    expect(TxProbe.ofBody(null, status: 0, code: 'UNKNOWN_ADDRESS'), same(TxProbe.blocked));
    expect(TxProbe.ofBody({'confirmations': 'x'}, status: 200), same(TxProbe.blocked)); // unreadable body = unknown
  });

  group('the /send wire: the STATUS is read from the body, not from the HTTP code (§3.2)', () {
    final gates = <HttpServer>[];
    final hits = <({String path, String? key, Object? body})>[];
    late LiquidSendGate gate;
    setUp(() {
      hits.clear();
      final (xpub, mbk) = liquidChainMaterial(mnemonicToSeed([...List.filled(11, 'abandon'), 'about']));
      gate = LiquidSendGate(chain: LiquidChainClient(xpub: xpub, mbkHex: mbk, registerSig: 'unused'), ownScriptPubKey: '0014${'ab' * 20}');
    });
    tearDown(() async {
      for (final s in gates) {
        await s.close(force: true);
      }
      gates.clear();
    });
    // the chain is found (find answers it), then /send answers [code] + [body]: no /watch exists any more
    Future<void> answerWith(int code, Map<String, Object?> body) async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      gates.add(s);
      s.listen((req) async {
        final text = await utf8.decoder.bind(req).join();
        final path = req.uri.path.substring('/api/liquid'.length);
        hits.add((path: path, key: req.headers.value('x-liquid-chain-key'), body: text.isEmpty ? null : jsonDecode(text)));
        if (path == '/chain/find') {
          req.response.write(jsonEncode({'chain_id': 'w_0123456789abcdef', 'active': true}));
        } else {
          req.response.statusCode = code;
          req.response.write(jsonEncode(body));
        }
        await req.response.close();
      });
      liquidGateUrl = 'http://127.0.0.1:${s.port}/api/liquid';
    }

    test('a 4xx carrying a definitiva IS a definitiva — treating it as unknown re-POSTs the same hex forever', () async {
      await answerWith(400, {'status': 'definitiva', 'reason': 'bad-txns-in-belowout'});
      final a = await gate.send(address: 'lq1qx', hex: 'dead');
      expect((a.status, a.reason), ('definitiva', 'bad-txns-in-belowout'));
      expect(a.isMinFee, isFalse);
      final post = hits.singleWhere((h) => h.path == '/send');
      expect(post.body, {'address': 'lq1qx', 'hex': 'dead'});
      expect(post.key, matches(RegExp(r'^[0-9a-f]{64}$')), reason: 'the chain key, never a /watch token');
      expect(hits.map((h) => h.path), isNot(contains('/watch')));
    });
    test('a 4xx with the min-fee reason still drives the 2x rebuild', () async {
      await answerWith(400, {'status': 'definitiva', 'reason': 'min relay fee not met', 'rpc_code': -26});
      final a = await gate.send(address: 'lq1qx', hex: 'dead');
      expect(a.isMinFee, isTrue);
      expect(a.rpcCode, -26);
    });
    test('an answer with no status of the four is unknown, never a guess', () async {
      await answerWith(503, {'error': 'NODE_STALE'});
      expect((await gate.send(address: 'lq1qx', hex: 'dead')).status, 'unknown');
    });
    test('a stale chain key (401 CHAIN_KEY) re-finds and re-POSTs the SAME hex once — then it is the answer', () async {
      await answerWith(401, {'error': 'CHAIN_KEY'});
      expect((await gate.send(address: 'lq1qx', hex: 'dead')).status, 'unknown');
      expect(hits.where((h) => h.path == '/send').map((h) => (h.body as Map)['hex']), ['dead', 'dead']);
      expect(hits.where((h) => h.path == '/chain/find'), hasLength(2));
    });
  });

  test('the min-fee rule matches the MEASURED wording and never the bare -26 (lab probe_minfee.py)', () {
    // measured on our node: "min relay fee not met, 1 < 20" — the numbers are IN the message, so the
    // match is a prefix; and -26 is Core's generic bad-transaction code, which must not trigger a rebuild:
    expect(const SendAnswer('definitiva', reason: 'min relay fee not met, 1 < 20', rpcCode: -26).isMinFee, isTrue);
    expect(const SendAnswer('definitiva', reason: 'mempool min fee not met, 12 < 300').isMinFee, isTrue);
    expect(const SendAnswer('definitiva', reason: 'bad-txns-in-ne-out, value in != value out', rpcCode: -26).isMinFee, isFalse);
    expect(const SendAnswer('definitiva', reason: 'bad-txns-in-belowout').isMinFee, isFalse);
    expect(const SendAnswer('unknown', reason: 'min relay fee not met, 1 < 20').isMinFee, isFalse); // only a definitiva rebuilds
  });

  test('an intention is BORN WRITTEN — hex, txid and inputs, verificando, POST pending (R6-MAJOR)', () {
    final i = newLiquidIntent(id: 'A', asset: 'bb' * 32, recipient: 'lq1qx', amountSat: '500', hex: 'deadbeef', txid: txA, outpoints: [opA, opB]);
    expect(i.status, liquidIntentVerificando);
    expect(i.variants.single.txid, txA); // our own txid, never the gate's: we must always be able to ask /tx
    expect(i.variants.single.posted, isFalse); // the POST has not even been attempted
    expect(i.reservations, {opA, opB});
    expect(markSendAcknowledged(i, 0).variants.single.posted, isTrue);
  });

  test('a variant with no txid cannot be asked about, so it cannot be stored (review round 1)', () {
    expect(() => LiquidSendVariant(hex: 'ff', txid: '', outpoints: [opA]), throwsArgumentError);
    expect(() => LiquidSendVariant(hex: 'ff', txid: 'ZZ', outpoints: [opA]), throwsArgumentError);
    expect(
        () => LiquidIntent.fromJson({'id': 'a', 'asset': 'x', 'recipient': 'y', 'amountSat': '1', 'status': 'verificando', 'variants': [{'hex': 'ff', 'outpoints': [opA], 'posted': false}]}),
        throwsFormatException);
  });

  test('no persisted rascunho; an unreadable record THROWS, never defaults (F1=qtp#1)', () {
    expect(
        () => LiquidIntent.fromJson({'id': 'a', 'asset': 'x', 'recipient': 'y', 'amountSat': '1', 'status': 'rascunho', 'variants': [{'hex': 'ff', 'txid': txA, 'outpoints': [], 'posted': true}]}),
        throwsFormatException);
    expect(() => LiquidIntent.fromJson({'id': 'a', 'asset': 'x', 'recipient': 'y', 'amountSat': '1', 'status': 'verificando', 'variants': []}), throwsFormatException);
    final json = intent('A', vs: [([opA], txA, true)]).toJson();
    expect(LiquidIntent.fromJson(json as Map<String, dynamic>).variants.single.posted, isTrue); // round-trips exactly
    // fee_sat round-trips too, and survives an ack — the strict-increase guard needs it after a restart.
    final feeJson = LiquidSendVariant(hex: 'ff', txid: txA, outpoints: [opA], feeSat: BigInt.from(321)).acknowledged().toJson();
    expect(LiquidSendVariant.fromJson(feeJson).feeSat, BigInt.from(321));
    expect(LiquidSendVariant.fromJson({'hex': 'ff', 'txid': txA, 'outpoints': [opA], 'posted': false}).feeSat, isNull); // a legacy record: no fee, never a guess
  });

  test('the app store round-trips: a pending POST survives the store', () async {
    final store = SecretLiquidIntentStore(MemorySecretStore());
    await store.put(intent('A', vs: [([opA], txA, false)]));
    final back = await store.all();
    expect(back.single.id, 'A');
    expect(back.single.variants.single.posted, isFalse);
  });

  test('RECUSADA needs the C2 guard — coins present AND every variant the §3.3 NEGATIVE', () {
    final i = intent('A', vs: [([opA], txA, true)]);
    final ok = refuseDefinitiva(i, utxosOk: true, visibleOutpoints: {opA}, ownProbes: [neg]);
    expect(ok.intent!.status, liquidIntentRecusada);
    expect(ok.actions, isEmpty);
    // a route/Cloudflare 404 must not terminalise anything (F4=qtp#4):
    expect(refuseDefinitiva(i, utxosOk: true, visibleOutpoints: {opA}, ownProbes: [TxProbe.blocked]).actions, ['lookup']);
    // an input gone from /utxos: the coins may be spent — lookup, never "recusada":
    expect(refuseDefinitiva(i, utxosOk: true, visibleOutpoints: {}, ownProbes: [neg]).actions, ['lookup']);
    // a failed /utxos read proves nothing (it is not "no coins"):
    expect(refuseDefinitiva(i, utxosOk: false, visibleOutpoints: {opA}, ownProbes: [neg]).actions, ['lookup']);
    // and the guard is exactly reachable: a definitiva of the gate + a clean read ENDS the intention,
    // it cannot leave it verificando forever (review round 1).
    final d = onSendAnswer(i, 0, const SendAnswer('definitiva', reason: 'bad-txns-in-belowout'),
        rebuildPossible: false, utxosOk: true, visibleOutpoints: {opA}, ownProbes: [neg]);
    expect(d.intent!.status, liquidIntentRecusada);
  });

  test('CONFIRMADA only at >=2 conf; a 0-conf hit waits, and F3 re-POSTs THAT variant after ~5 min', () {
    final i = intent('A', vs: [([opA], txA, true)]);
    expect(applyPoll(i, [hit2]).intent!.status, liquidIntentConfirmada);
    final kept = applyPoll(i, [hit0]);
    expect(kept.intent!.status, liquidIntentVerificando);
    expect(kept.actions, isEmpty);
    expect(f3RepostIndex([hit0], windowElapsed: false), isNull); // under the window: wait
    expect(f3RepostIndex([hit0], windowElapsed: true), 0); // F3=qtp#5: that hex, always safe to repeat
    // R7-minor: in the N1 case the live variant is the OLD one at 0-conf, the newest is not-found —
    // "the most recent variant" would re-POST the wrong hex and F3 would never fire:
    expect(f3RepostIndex([hit0, neg], windowElapsed: true), 0);
    expect(f3RepostIndex([neg, hit2], windowElapsed: true), isNull); // a >=2 hit is decided, not re-POSTed
  });

  test('a variant the poll finds conf<0 goes to lookup — a poller that ignores -1 breaks (R8-nit)', () {
    final i = intent('A', vs: [([opA], txA, true)]);
    final d = applyPoll(i, [conflicted]);
    expect(d.actions, ['lookup']);
    expect(d.intent!.status, liquidIntentVerificando); // lookup is not a terminal
  });

  test('recusada/gasta_fora reopen on a later hit; CONFIRMADA never does (R6-MAJOR, N1, review round 1)', () {
    for (final s in [liquidIntentRecusada, liquidIntentGastaFora]) {
      final i = intent('A', status: s, vs: [([opA], txA, true)]);
      expect(reopenOnHit(i).intent!.status, liquidIntentVerificando); // never straight to confirmada
    }
    final done = intent('A', status: liquidIntentConfirmada, vs: [([opA], txA, true)]);
    expect(reopenOnHit(done).intent!.status, liquidIntentConfirmada); // >=2 conf is final; a confirmada is not re-probed
  });

  test('restart: /tx every variant FIRST; the question is ONLY for a POST nothing ever acknowledged', () {
    final asked = intent('A', vs: [([opA], txA, false)]); // written, POST never answered
    final known = intent('A', vs: [([opA], txA, true)]); // the gate acknowledged it
    // kill-(b): V1 accepted by the node, app died before the answer — a 0-conf hit is recognised, NO question (R7-minor):
    expect(resumeIntent(asked, ownProbes: [hit0], utxosOk: true, visibleOutpoints: {opA}).actions, isEmpty);
    // acknowledged, now the gate's NEGATIVE, coins all present: the tx was accepted and left the mempool —
    // re-POST the same hex (safe: a known hex answers delivered). NOT a question (R7-minor: recognised):
    expect(resumeIntent(known, ownProbes: [neg], utxosOk: true, visibleOutpoints: {opA}).actions, ['repost']);
    // never acknowledged, all-negative, coins present: ask the human (R6-nit), never auto-re-POST:
    expect(resumeIntent(asked, ownProbes: [neg], utxosOk: true, visibleOutpoints: {opA}).actions, ['ask']);
    // an input already gone => lookup, no question (R8-nit: spent coins make "reenvio?" the wrong ask):
    expect(resumeIntent(asked, ownProbes: [neg], utxosOk: true, visibleOutpoints: {}).actions, ['lookup']);
    // conf<0 on any variant => lookup, no question:
    expect(resumeIntent(known, ownProbes: [conflicted], utxosOk: true, visibleOutpoints: {opA}).actions, ['lookup']);
    // an infra answer or a dead /utxos read: repeat the query, decide nothing (a 404 of deploy is not "not found"):
    expect(resumeIntent(known, ownProbes: [TxProbe.blocked], utxosOk: true, visibleOutpoints: {opA}).actions, ['retry-query']);
    expect(resumeIntent(known, ownProbes: [neg], utxosOk: false, visibleOutpoints: {opA}).actions, ['retry-query']);
  });

  test('lookup: NO terminal before the §3.2 pairing is proven — not even when we know who spent them', () {
    final i = intent('B', vs: [([opC], txB, true)]);
    // an infra answer or a HIT of our own must not terminalise (review round 1): the screen would say
    // "not paid, the coins left in send A" while our own tx is in the mempool and later confirms.
    for (final p in [TxProbe.blocked, hit0]) {
      final d = lookupOutcome(i, ownProbes: [p], visibleOutpoints: {}, utxosOk: true, spentByOtherIntentId: 'A');
      expect(d.actions, ['retry-query']);
      expect(d.intent!.status, liquidIntentVerificando);
    }
    expect(lookupOutcome(i, ownProbes: [neg], visibleOutpoints: {}, utxosOk: false, spentByOtherIntentId: 'A').actions, ['retry-query']);
    // proven: every own variant NEGATIVE, a successful /utxos read, and another intention of ours spent them
    // => GASTA-FORA NAMING WHO (N1, R8-nit; persisted, a restart must not lose the explanation):
    final d = lookupOutcome(i, ownProbes: [neg], visibleOutpoints: {}, utxosOk: true, spentByOtherIntentId: 'A');
    expect((d.intent!.status, d.intent!.gastoPor), (liquidIntentGastaFora, 'A'));
    // same, without knowing who: GASTA-FORA because an input is demonstrably not ours to spend:
    expect(lookupOutcome(i, ownProbes: [neg], visibleOutpoints: {}, utxosOk: true).intent!.status, liquidIntentGastaFora);
    // every input STILL in /utxos: the money is not gone — never GASTA-FORA (RECUSADA's caller has those facts):
    expect(lookupOutcome(i, ownProbes: [neg], visibleOutpoints: {opC}, utxosOk: true).intent!.status, liquidIntentVerificando);
  });

  test('a status change never inherits the old explanation (R8-nit)', () {
    final g = intent('B', status: liquidIntentGastaFora, vs: [([opC], txB, true)]).copy(gastoPor: 'A');
    expect(g.gastoPor, 'A');
    final reopened = reopenOnHit(g).intent!; // back to verificando: the old attribution is gone
    expect(reopened.gastoPor, isNull);
    final again = lookupOutcome(reopened, ownProbes: [neg], visibleOutpoints: {}, utxosOk: true).intent!;
    expect((again.status, again.gastoPor), (liquidIntentGastaFora, null)); // it must not keep naming A
  });

  test('POST answers go through ONE dispatcher — no screen can wire §3.2 wrong', () {
    final i = intent('A', vs: [([opA], txA, false)]);
    // delivered: acknowledged, nothing else (the poll owns the >=2 conf rule):
    final d = onSendAnswer(i, 0, SendAnswer('delivered', txid: txA), rebuildPossible: true, utxosOk: true, visibleOutpoints: {opA}, ownProbes: []);
    expect(d.intent!.variants.single.posted, isTrue);
    expect(d.actions, isEmpty);
    // a delivered about a DIFFERENT txid is not an answer about our transaction: not applied (review round 1):
    final wrong = onSendAnswer(i, 0, SendAnswer('delivered', txid: txB), rebuildPossible: true, utxosOk: true, visibleOutpoints: {opA}, ownProbes: []);
    expect(wrong.actions, ['resolve']);
    expect(wrong.intent!.variants.single.posted, isFalse);
    // lookup from the GATE means one of our inputs is already spent: the lookup path, immediately:
    expect(onSendAnswer(i, 0, const SendAnswer('lookup'), rebuildPossible: true, utxosOk: true, visibleOutpoints: {opA}, ownProbes: []).actions, ['lookup']);
    // unknown (timeout/5xx): nothing is concluded, the /tx path resolves it (R3-6):
    final u = onSendAnswer(i, 0, const SendAnswer('unknown'), rebuildPossible: true, utxosOk: true, visibleOutpoints: {opA}, ownProbes: []);
    expect(u.actions, ['resolve']);
    expect(u.intent!.variants.single.posted, isFalse);
    // min-fee definitiva with a possible 2x rebuild: a NEW variant, written here, POST pending, action post:
    final rb = onSendAnswer(i, 0, const SendAnswer('definitiva', reason: 'min relay fee not met'),
        rebuildPossible: true, rebuildHex: 'beef', rebuildTxid: txB, rebuildOutpoints: [opA, opB], utxosOk: true, visibleOutpoints: {opA, opB}, ownProbes: []);
    expect(rb.intent!.variants, hasLength(2));
    expect(rb.intent!.variants.last.posted, isFalse); // written BEFORE its own POST (R6-MAJOR)
    expect(rb.intent!.status, liquidIntentVerificando);
    expect(rb.actions, ['post']);
    // the same definitiva with no possible rebuild (rate at the ceiling, or L-BTC cannot cover it): the C2
    // guard decides, and with no probes it is unproven => lookup, never a silent wait:
    expect(onSendAnswer(i, 0, const SendAnswer('definitiva', reason: 'min relay fee not met'), rebuildPossible: false, utxosOk: true, visibleOutpoints: {opA}, ownProbes: []).actions, ['lookup']);
  });

  test('a rebuild that is NOT a superset of the earlier variants is a bug, and it throws (§4)', () {
    final i = intent('A', vs: [([opA, opB], txA, true)]);
    expect(() => addRebuildVariant(i, hex: 'ff', txid: txB, outpoints: [opA]), throwsArgumentError); // dropping opB would let the old hex confirm beside the new one
    final ok = addRebuildVariant(i, hex: 'ff', txid: txB, outpoints: [opA, opB, opC]);
    expect(ok.intent!.variants.last.outpoints, [opA, opB, opC]);
  });

  test('opening a new intent: ALLOWLIST over the reopenable terminals, any non-NEGATIVE answer blocks (R8-minor)', () async {
    final a = intent('A', status: liquidIntentRecusada, vs: [([opA], txA, true)]);
    var r = await gateOpenForNew(all: [a], utxosOk: true, visibleOutpoints: {opA}, probe: (_, _) async => neg);
    expect(r.open, isTrue);
    expect(r.updated, isEmpty);
    // a hit reopens its owner and keeps the gate closed:
    r = await gateOpenForNew(all: [a], utxosOk: true, visibleOutpoints: {opA}, probe: (_, _) async => hit0);
    expect(r.open, isFalse);
    expect(r.updated.single.status, liquidIntentVerificando);
    // infra noise blocks, and decides nothing:
    r = await gateOpenForNew(all: [a], utxosOk: true, visibleOutpoints: {opA}, probe: (_, _) async => TxProbe.blocked);
    expect(r.open, isFalse);
    expect(r.updated, isEmpty);
    // a failed /utxos read cannot open anything:
    r = await gateOpenForNew(all: [a], utxosOk: false, visibleOutpoints: {}, probe: (_, _) async => neg);
    expect(r.open, isFalse);
    // a CONFIRMADA is not probed at all: its inputs are spent on-chain, so its own HIT would otherwise
    // reopen it and close the gate after the first confirmed send, forever (review round 1):
    var calls = 0;
    final done = intent('A', status: liquidIntentConfirmada, vs: [([opA], txA, true)]);
    r = await gateOpenForNew(all: [done], utxosOk: true, visibleOutpoints: {}, probe: (_, _) async { calls++; return hit2; });
    expect((r.open, calls), (true, 0));
  });

  test('an absent reserved outpoint: NEGATIVE everywhere => EVERY recusada that reserved it goes gasta_fora (R10-nit)', () async {
    final a = intent('A', status: liquidIntentRecusada, vs: [([opC], txA, true)]);
    final b = intent('B', status: liquidIntentRecusada, vs: [([opC], txB, true)]);
    final r = await gateOpenForNew(all: [a, b], utxosOk: true, visibleOutpoints: {opA}, probe: (_, _) async => neg);
    expect(r.open, isTrue); // and the input stops blocking: both owners terminalised, nothing re-probes them as open
    expect(r.updated.map((i) => (i.id, i.status)), {(a.id, liquidIntentGastaFora), (b.id, liquidIntentGastaFora)});
  });

  test('driver: forced = reserved AND still visible; a confirmed send is over, a refused one is not', () async {
    final store = MemoryLiquidIntentStore();
    store.items
      ..add(intent('A', vs: [([opA], txA, true)]))
      ..add(intent('B', status: liquidIntentGastaFora, vs: [([opC], txB, true)]))
      ..add(intent('C', status: liquidIntentConfirmada, vs: [([opB], txC, true)]));
    final d = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl',
        readUtxos: (_) async => [row('a' * 64, 0), row('c' * 64, 0), row('b' * 64, 0)]);
    // opA (verificando) and opC (gasta_fora, its coin reappeared — N3 re-forces) are forced;
    // opB is a CONFIRMADA input: that reservation is over.
    expect(await d.forcedOutpoints(), {opA, opC});
    final d2 = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl', readUtxos: (_) async => null);
    expect(await d2.forcedOutpoints(), isNull); // a failed read is never "no reservations"
  });

  test('driver: while any intent is verificando no new one opens; a terminal hit reopens it, persisted', () async {
    final store = MemoryLiquidIntentStore();
    store.items.add(intent('A', vs: [([opA], txA, true)]));
    final d = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl', probeTx: (_, _) async => hit2);
    expect(await d.mayOpenNew(planUtxos: [row('a' * 64, 0)]), isFalse);
    store.items.clear();
    store.items.add(intent('A', status: liquidIntentRecusada, vs: [([opA], txA, true)]));
    final d2 = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl', probeTx: (_, _) async => hit0);
    expect(await d2.mayOpenNew(planUtxos: [row('a' * 64, 0)]), isFalse); // the hit reopened A...
    expect(store.items.single.status, liquidIntentVerificando); // ...persisted, and verificando blocks by its own rule
    // a null plan read (the selection had no coins to begin with) opens nothing:
    expect(await d2.mayOpenNew(planUtxos: null), isFalse);
  });

  test('the chain key never leaves over a plain-http gate, on ANY send path — not just the home card (L3)', () async {
    final https = liquidGateUrl;
    try {
      final (xpub, mbk) = liquidChainMaterial(mnemonicToSeed([...List.filled(11, 'abandon'), 'about']));
      final g = LiquidSendGate(chain: LiquidChainClient(xpub: xpub, mbkHex: mbk, registerSig: 'unused'), ownScriptPubKey: '0014${'ab' * 20}');
      liquidGateUrl = 'http://gate.invalid/api/liquid'; // an http build flag: the display path already refused this
      expect(await g.coins(), isNull);
      expect((await g.send(address: 'lq1qx', hex: 'ff')).status, 'unknown');
      expect(await g.probe(address: 'lq1qx', txid: txA), same(TxProbe.blocked));
      expect((await g.fees(address: 'lq1qx')).ok, isFalse);
      expect((await g.chain.keyed('/send', body: {'hex': 'ff'})).code, 'INSECURE_GATE');
      liquidGateUrl = '';
      expect((await g.chain.keyed('/tx')).code, 'GATE_OFF');
      // and a driver with no gate at all fails closed on every read: no coins, blocked, unknown
      final d = LiquidSendDriver(store: MemoryLiquidIntentStore(), address: 'lq1qx', blinder: 'bl');
      expect(await d.forcedOutpoints(), isNull);
      expect((await d.postVariant(intent('A', vs: [([opA], txA, false)]), 0)).status, 'unknown');
    } finally {
      liquidGateUrl = https;
    }
  });

  test('driver: the record is written BEFORE the POST; a store failure stops the send (never skip the record)', () async {
    final store = MemoryLiquidIntentStore();
    final d = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl', send: (_, _) async {
      // at POST time the record must ALREADY be in the store:
      expect(store.items, hasLength(1));
      return SendAnswer('delivered', txid: txA);
    });
    final fresh = newLiquidIntent(id: 'A', asset: 'bb' * 32, recipient: 'lq1qx', amountSat: '500', hex: 'dead', txid: txA, outpoints: [opA]);
    final r = await d.createAndPost(fresh);
    expect(r!.intent.variants.single.posted, isTrue);
    expect(store.items.single.variants.single.txid, txA);
    // store refuses writes => createAndPost throws and NO hex is ever POSTed:
    final bad = MemoryLiquidIntentStore();
    bad.failWrites = true;
    var posted = 0;
    final d2 = LiquidSendDriver(store: bad, address: 'el1qx', blinder: 'bl', send: (_, _) async {
      posted++;
      return const SendAnswer('unknown');
    });
    await expectLater(d2.createAndPost(fresh), throwsStateError);
    expect(posted, 0);
  });

  test('driver: two confirmation flows never both open — the store decides, in one step (review round 2)', () async {
    final store = MemoryLiquidIntentStore();
    final hexes = <String>[];
    final d = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl',
        send: (_, h) async {
          hexes.add(h);
          return SendAnswer('delivered', txid: txA);
        });
    final a = newLiquidIntent(id: 'A', asset: 'bb' * 32, recipient: 'lq1qx', amountSat: '500', hex: 'hexA', txid: txA, outpoints: [opA]);
    final b = newLiquidIntent(id: 'B', asset: 'bb' * 32, recipient: 'lq1qy', amountSat: '700', hex: 'hexB', txid: txB, outpoints: [opB]);
    // mayOpenNew is only a pre-filter (a snapshot): the second flow passed it too, and the store is what
    // decides. A double-tapped confirm POSTs one hex, never two.
    expect(await d.createAndPost(a), isNotNull);
    expect(await d.createAndPost(b), isNull);
    expect(hexes, ['hexA']);
    expect(store.items.map((i) => i.id), ['A']);
    // and once A is finished, B opens normally (the rule is one-at-a-time, not one-forever):
    store.items.clear();
    store.items.add(intent('A', status: liquidIntentConfirmada, vs: [([opA], txA, true)]));
    expect(await d.createAndPost(b), isNotNull);
  });

  test('driver: postVariant POSTS the hex of THAT variant (F3, the 2x rebuild, an evicted re-POST)', () async {
    final store = MemoryLiquidIntentStore();
    final i = intent('A', vs: [([opA], txA, true), ([opA, opB], txB, true)]);
    final hexes = <String>[];
    final d = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl', send: (_, h) async {
      hexes.add(h);
      return const SendAnswer('delivered');
    });
    await d.postVariant(i, 0);
    await d.postVariant(i, 1);
    expect(hexes, ['ff[$opA]', 'ff[$opA, $opB]']); // the old hex, then the new one — never "the latest" by accident
  });

  test('driver: after a restart each verificando intent gets its resume answer, and the ask is only for the unacknowledged', () async {
    final store = MemoryLiquidIntentStore();
    store.items
      ..add(intent('A', vs: [([opA], txA, true)])) // acknowledged
      ..add(intent('B', vs: [([opB], txB, false)])) // the POST was killed mid-answer
      ..add(intent('C', status: liquidIntentConfirmada, vs: [([opC], txC, true)])); // not resumed at all
    final d = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl',
        probeTx: (_, t) async => t == txA ? hit0 : neg);
    final answers = await d.resumeAfterRestart(utxos: [row('a' * 64, 0), row('b' * 64, 0), row('c' * 64, 0)]);
    expect(answers, {'A': 'none', 'B': 'ask'}); // A recognised by its hit; B never acknowledged and coins present => ask
    expect(answers.containsKey('C'), isFalse);
    expect(store.items.map((i) => i.status).toSet(), {liquidIntentVerificando, liquidIntentConfirmada}); // resume never terminalises by itself
    // A acknowledged, now not-found, coins present => re-POST the same hex, no question:
    final d2 = LiquidSendDriver(store: store, address: 'el1qx', blinder: 'bl', probeTx: (_, _) async => neg);
    expect((await d2.resumeAfterRestart(utxos: [row('a' * 64, 0), row('b' * 64, 0)]))['A'], 'repost');
    // B's input gone => lookup, not ask; and a dead /utxos read decides nothing:
    expect((await d2.resumeAfterRestart(utxos: [row('a' * 64, 0)]))['B'], 'lookup');
    expect((await d2.resumeAfterRestart(utxos: null))['B'], 'retry-query');
  });
}
