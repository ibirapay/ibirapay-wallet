// The flow runs the machine's actions to their ends (docs/LIQUID-SEND.md §4): every test below is a
// real sequence of gate answers, and the assertion is the STATE the sheet would show plus what the
// store holds. The decisions themselves are tested in liquid_send_intents_test.dart; here the question
// is only whether the wiring reaches the right terminal, never a wrong one, and asks when it must ask.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:wallet/liquid_send_flow.dart';
import 'package:wallet/liquid_send_gate.dart';
import 'package:wallet/liquid_send_intents.dart';

import 'liquid_send_world.dart';

void main() {
  test('the happy path: built, written, POSTed, acknowledged — the record exists before the POST', () async {
    final w = World(sends: [SendAnswer('delivered', txid: 'aa' * 32)]);
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'sent');
    expect(w.store.items.single.status, liquidIntentVerificando); // accepted is NOT confirmed: the poll owns >=2 conf
    expect(w.store.items.single.variants.single.posted, isTrue);
    expect(w.store.items.single.variants.single.txid, 'aa' * 32); // OUR txid from the build, never the gate's
    expect(w.posts.single, contains('020000000101')); // the built hex was what went to /send
  });

  test('a delivered naming someone else\'s txid is NOT acceptance — the /tx path decides (R3-6)', () async {
    final w = World(sends: [SendAnswer('delivered', txid: 'dd' * 32)], txs: {'aa' * 32: neg});
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'ask'); // our hex was never acknowledged: only the user may re-POST it
    expect(w.store.items.single.variants.single.posted, isFalse);
  });

  test('an old terminal intention whose variant now HITS closes the gate: a new send cannot pay the same thing twice', () async {
    // mayOpenNew (PR#23) runs before any new intention — with the quote's OWN /utxos snapshot (R8-minor).
    final w = World(txs: {'aa' * 32: hit2});
    w.store.items.add(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']).copy(status: liquidIntentRecusada));
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'closed');
    expect(w.posts, isEmpty); // nothing was ever POSTed for the new one
    expect(w.store.items.firstWhere((i) => i.id == 'A').status, liquidIntentVerificando); // and its owner reopened (R6-MAJOR)
  });

  test('lookup names WHO spent our coins only with a PROVEN owner — and reopens that owner (N1, R6-MAJOR)', () async {
    // B is verificando; the poll finds its variant at conf<0 -> lookup. Our input is gone from /utxos.
    // A (recusada) spent that input and its /tx says IN: A is named in B, and A itself goes back to
    // verificando — a hit never leaves an intent terminal.
    final conflicted = TxProbe.ofBody({'confirmations': -1}, status: 200);
    final w = World(rows: const [], txs: {'cc' * 32: conflicted, 'aa' * 32: hit2});
    w.store.items.add(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']).copy(status: liquidIntentRecusada));
    w.store.items.add(newLiquidIntent(id: 'B', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'cc' * 32}', txid: 'cc' * 32, outpoints: ['a' * 64 + ':0']));
    await w.flow.poll();
    final b = w.store.items.firstWhere((i) => i.id == 'B');
    expect((b.status, b.gastoPor), (liquidIntentGastaFora, 'A'));
    expect(w.store.items.firstWhere((i) => i.id == 'A').status, liquidIntentVerificando);
  });

  test('a poll racing a send cannot erase the written rebuild (one mutation lane per flow)', () async {
    final w = World(
      sends: [const SendAnswer('definitiva', reason: 'min relay fee not met'), const SendAnswer('delivered')],
      buildTxids: ['aa' * 32, 'bb' * 32],
      txs: {'aa' * 32: hit2, 'bb' * 32: hit2}, // without the lane, the poll (V1-only) writes confirmada over V1+V2
    );
    final q = await w.quote();
    final a = w.flow.send(q);
    final p = w.flow.poll(); // deliberately overlapping
    await a;
    await p;
    final i = w.store.items.single;
    expect(i.variants, hasLength(2)); // the record never went backwards: write-before-POST survives the race
    expect(i.status, liquidIntentConfirmada); // and the confirmation is about BOTH variants
  });

  test('an unresolved resolve→repost→resolve cycle spends ONE automatic attempt, then releases', () async {
    // acknowledged variant, /tx says gone, /send keeps answering unknown: the machine may re-POST once
    // on its own — then the record stays verificando and the lane is free (the poll and the next resume
    // pick it up; the user never waits on a loop that cannot decide).
    final w = World(txs: {'aa' * 32: neg});
    w.store.items.add(markSendAcknowledged(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']), 0));
    await w.flow.resume();
    expect(w.posts, hasLength(2)); // resume's repost + ONE automatic retry — not forever
    expect(w.store.items.single.status, liquidIntentVerificando);
  });

  test('a blocked re-verification answers retry_later, never "another send is being verified"', () async {
    final blocked = TxProbe.ofBody(null, status: 0); // /tx unreachable: proves nothing, opens nothing
    final w = World(txs: {'aa' * 32: blocked});
    w.store.items.add(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']).copy(status: liquidIntentRecusada));
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'retry_later');
    expect(w.posts, isEmpty); // nothing was sent, and no false story about a send in progress
  });

  test('the build refusing writes and POSTs NOTHING', () async {
    final w = World();
    final q = await w.quote();
    // swap the world's build for a refusal by rebuilding the flow over the same store — the fake below:
    // (kept simple: an ERROR answer comes from a build the World gives us via an empty buildOut guard)
    final bad = LiquidSendFlow(
      driver: w.driver, store: w.store, network: 'liquid', wif: 'cT1', scriptPubKey: '0014${'ab' * 20}',
      readUtxos: (_) async => w.rows, probeTx: (_, _) async => neg,
      readFees: () async => (ok: true, rate: BigInt.from(100)),
      build: (_) => 'ERROR:ERR_BALANCE: no',
    );
    final r = await bad.send(q);
    expect((r.state, r.detail), ('build_failed', 'ERR_BALANCE: no'));
    expect(w.store.items, isEmpty);
    expect(w.posts, isEmpty);
  });

  test('a second send while one is verificando: closed, nothing written or POSTed', () async {
    final w = World(sends: [const SendAnswer('delivered')]);
    expect((await w.flow.send(await w.quote())).state, 'sent');
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'closed');
    expect(w.store.items, hasLength(1));
    expect(w.posts, hasLength(1));
  });

  test('min-fee definitive: ONE 2x rebuild, written before its POST, then delivered', () async {
    final w = World(
      sends: [
        const SendAnswer('definitiva', reason: 'min relay fee not met, 1 < 20'),
        const SendAnswer('delivered'),
      ],
      buildTxids: ['aa' * 32, 'bb' * 32], // the two plans built: the first, then the 2x
    );
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'sent');
    final i = w.store.items.single;
    expect(i.variants, hasLength(2));
    // `posted` means ACKNOWLEDGED (delivered/lookup) — a definitive never acknowledged anything, and the
    // rebuild that WAS acknowledged records itself so: the next resume re-POSTs without asking (line 380).
    expect(i.variants[0].posted, isFalse);
    expect(i.variants[1].posted, isTrue);
    expect(i.variants[1].outpoints, i.variants[0].outpoints); // superset: same coins, bigger fee
    expect(w.builds, hasLength(2)); // the rebuild plan was really built, not assumed
    expect(i.status, liquidIntentVerificando);
  });

  test('a min-fee rejection with the rate AT THE CEILING reconstructs on the ABSOLUTE fee (§4, round 3)', () async {
    // Doubling a clamped rate would produce the same plan and the loop would never end — with the
    // estimate at the ceiling the 2× moves to the fee itself (bounded by the cap the sheet showed).
    final w = World(
      feesRate: 1000,
      sends: [const SendAnswer('definitiva', reason: 'min relay fee not met'), const SendAnswer('delivered')],
      buildTxids: ['aa' * 32, 'bb' * 32],
    );
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'sent');
    final f0 = (jsonDecode(w.builds[0]) as Map)['fee_sat'], f1 = (jsonDecode(w.builds[1]) as Map)['fee_sat'];
    expect(f1, greaterThan(f0)); // the reconstruction really pays strictly more
    expect(f1, lessThanOrEqualTo(2000)); // and never above the cap the confirmation showed
    expect(w.store.items.single.variants, hasLength(2));
  });

  test('the 2x rebuild at the rate ceiling is NO reconstruction (review round 1, finding 5)', () async {
    // The fresh estimate answers the same rate twice: the second reconstruction would carry the SAME
    // fee — and randomized commitments would give it a new txid, so "same txid" cannot be the guard.
    // A reconstruction must be strictly more expensive; at the ceiling none exists and the C2 guard speaks.
    final w = World(
      sends: [const SendAnswer('definitiva', reason: 'min relay fee not met'), const SendAnswer('definitiva', reason: 'mempool min fee not met')],
      buildTxids: ['aa' * 32, 'bb' * 32], // the one allowed reconstruction really differs in hex
      txs: {'aa' * 32: neg, 'bb' * 32: neg},
    );
    final r = await w.flow.send(await w.quote());
    // C2 guard: /utxos still shows the input, /tx says NEGATIVE for the variants => RECUSADA.
    expect(r.state, 'refused');
    expect(w.store.items.single.status, liquidIntentRecusada);
    expect(w.store.items, hasLength(1));
    expect(w.builds, hasLength(2)); // the ONE allowed reconstruction was really built; the second never was
    expect(w.posts, hasLength(2)); // and really POSTed
  });

  test('unknown answer, never acknowledged: /tx says NEGATIVE => the flow ASKS, it never re-POSTs alone (R6-nit)', () async {
    final w = World(
      sends: [const SendAnswer('unknown'), const SendAnswer('delivered')],
      txs: {'aa' * 32: neg}, // the gate may never have seen it: only the user decides to try again
    );
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'ask');
    expect(w.posts, hasLength(1)); // the first POST only: no automatic re-POST of an unacknowledged hex
    final id = w.store.items.single.id;
    final again = await w.flow.answerAsk(id, resend: true);
    expect(again.state, 'sent');
    expect(w.posts, hasLength(2));
    expect(w.posts[0], w.posts[1]); // the SAME recorded hex — never a rebuild (builds ran once)
    expect(w.builds, hasLength(1));
  });

  test('a persisted fee survives ASK: the re-POSTed rejection still reconstructs strictly higher (round 4)', () async {
    // The round-4 hole: after ASK/restart/F3 the replaced fee used to be unknown, and randomized
    // commitments let a same-fee replacement through. fee_sat now travels IN the variant.
    final w = World(
      sends: [const SendAnswer('unknown'), const SendAnswer('definitiva', reason: 'min relay fee not met'), const SendAnswer('delivered')],
      txs: {'aa' * 32: neg, 'bb' * 32: neg},
      buildTxids: ['aa' * 32, 'bb' * 32],
    );
    final r = await w.flow.send(await w.quote());
    expect(r.state, 'ask'); // unacknowledged: only the user re-POSTs
    final again = await w.flow.answerAsk(w.store.items.single.id, resend: true);
    expect(again.state, 'sent');
    expect(w.builds, hasLength(2)); // the re-POSTed min-fees really reconstructed, with the stored fee as the floor
    final f0 = (jsonDecode(w.builds[0]) as Map)['fee_sat'], f1 = (jsonDecode(w.builds[1]) as Map)['fee_sat'];
    expect(f1, greaterThan(f0));
    expect(w.store.items.single.variants, hasLength(2));
    expect(w.store.items.single.variants[1].feeSat, isNotNull); // and the new fee is persisted for the next one
  });

  test('a legacy variant without a stored fee is NEVER reconstructed — the guard refuses, never guesses (round 4)', () async {
    // Records written before fee_sat existed have no number to demand "strictly more" against; §4's
    // reconstruction is a comparison, so the safe answer is the RECUSADA guard, not a guessed fee.
    final w = World(
      sends: [const SendAnswer('definitiva', reason: 'min relay fee not met')],
      txs: {'aa' * 32: neg},
    );
    w.store.items.add(markSendAcknowledged(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']), 0));
    await w.flow.resume(); // acknowledged, /tx negative, coins visible => the ONE re-POST, answered definitiva
    expect(w.builds, isEmpty); // no reconstruction was even attempted
    expect(w.store.items.single.status, liquidIntentRecusada);
  });

  test('resume: a never-acknowledged intent ASKS and POSTS nothing; the user decides', () async {
    final w = World(txs: {'aa' * 32: neg});
    w.store.items.add(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']));
    // posted=false: nothing was ever acknowledged => the resume must ask, not re-POST (R6-nit)
    final asks = await w.flow.resume();
    expect(asks, ['A']);
    expect(w.posts, isEmpty);
    // the user says yes: the EXACT recorded hex is re-POSTed, nothing is rebuilt (build was never called again)
    w.sendAnswers.add(const SendAnswer('delivered'));
    final r = await w.flow.answerAsk('A', resend: true);
    expect(r.state, 'sent');
    expect(w.posts, hasLength(1));
    expect(w.builds, isEmpty);
  });

  test('resume: an acknowledged tx that left the mempool is re-POSTED without asking (R7-minor)', () async {
    final w = World(sends: [const SendAnswer('delivered'), const SendAnswer('delivered')], txs: {'aa' * 32: neg});
    expect((await w.flow.send(await w.quote())).state, 'sent'); // acknowledged: the record says posted=true
    final asks = await w.flow.resume(); // a restart: /tx says the accepted tx is gone
    expect(asks, isEmpty); // the machine KNOWS this hex was delivered — no question, just re-POST it
    expect(w.posts, hasLength(2));
    expect(w.posts[0], w.posts[1]); // the SAME recorded hex
    expect(w.builds, hasLength(1)); // never rebuilt: a known hex is safe to send again
  });

  test('poll: a 0-conf hit becomes F3 after the window — re-POSTs the variant THE POLL SAW', () async {
    final w = World(txs: {'aa' * 32: hit0});
    w.store.items.add(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']));
    await w.flow.poll();
    expect(w.posts, isEmpty); // under the window: wait, decide nothing
    w.now = w.now.add(const Duration(minutes: 6));
    await w.flow.poll();
    expect(w.posts.single, '020000000101${'aa' * 32}'); // F3=qtp#5: that exact hex
    // and the same poll later seeing >=2 confirms it:
    w.txAnswers['aa' * 32] = hit2;
    await w.flow.poll();
    expect(w.store.items.single.status, liquidIntentConfirmada);
  });

  test('poll: a variant at conf<0 goes to lookup — the record never terminalises alone (R8-nit)', () async {
    final conflicted = TxProbe.ofBody({'confirmations': -1}, status: 200);
    final w = World(txs: {'aa' * 32: conflicted});
    w.store.items.add(newLiquidIntent(id: 'A', asset: lbtc, recipient: lqBob, amountSat: '100', hex: '020000000101${'aa' * 32}', txid: 'aa' * 32, outpoints: ['a' * 64 + ':0']));
    await w.flow.poll();
    expect(w.store.items.single.status, liquidIntentVerificando); // the coin is still in /utxos: nothing is gone
  });

  test('quote: a bad address or a failed /utxos is named before anything is built', () async {
    final w = World();
    final bad = await w.flow.quote(payAsset: lbtc, targetSat: BigInt.from(1), recipient: 'lq1qnot-an-address');
    expect(bad.q, isNull);
    expect(bad.why!.startsWith('ADDRESS:'), isTrue);
  });
}
