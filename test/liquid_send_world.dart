// The shared Liquid world for the flow and sheet tests: fixed coins, a script of gate answers, a
// script of build answers, a clock on a leash. Same fixture, same assumptions, for both layers.
import 'package:flutter_test/flutter_test.dart';

import 'package:wallet/liquid_balances.dart' show lbtcAsset;
import 'package:wallet/liquid_send_flow.dart';
import 'package:wallet/liquid_send_gate.dart';
import 'package:wallet/liquid_send_intents.dart';
import 'package:wallet/liquid_send_policy.dart';

const lqBob = 'lq1qqvxk052kf3qtkxmrakx50a9gc3smqad2ync54hzntjt980kfej9kkfe0247rp5h4yzmdftsahhw64uy8pzfe7cpg4fgykm7cv'; // the pinned vector address (20-byte program)
final lbtc = lbtcAsset;

LiquidUtxo row(String txid, int vout, BigInt value) => LiquidUtxo(
    txid: txid, vout: vout, asset: lbtc, valueSat: value, confirmations: 5,
    assetBlinder: '11' * 32, valueBlinder: '22' * 32, assetCommitment: '08${'33' * 32}', valueCommitment: '0c${'44' * 32}');

final hit2 = TxProbe.hitAt(2), hit0 = TxProbe.hitAt(0), neg = TxProbe.negative;

class World {
  World({
    List<LiquidUtxo>? rows,
    List<SendAnswer> sends = const [],
    Map<String, TxProbe> txs = const {},
    List<String> buildTxids = const [],
    this.feesRate = 100, // the floor — pass 1000 (the ceiling) to pin §4's absolute-2× path
  })  : rows = rows ?? [row('a' * 64, 0, BigInt.from(200000))],
        sendAnswers = [...sends],
        txAnswers = Map.of(txs),
        buildOut = [for (final t in buildTxids) t],
        store = MemoryLiquidIntentStore() {
    // `this.rows`, not `rows`: in the constructor body the bare name is the (null) parameter, not the
    // initialized field — the first version of this fixture handed every reader a null.
    driver = LiquidSendDriver(store: store, address: 'lq1qown', blinder: 'bl',
        readUtxos: (_) async => this.rows,
        probeTx: (_, t) async => txAnswers[t] ?? neg,
        send: (_, h) async {
          posts.add(h);
          return sendAnswers.isEmpty ? const SendAnswer('unknown') : sendAnswers.removeAt(0);
        });
    flow = LiquidSendFlow(
      driver: driver, store: store, network: 'liquid', wif: 'cT1', scriptPubKey: '0014${'ab' * 20}',
      readUtxos: (_) async => this.rows, probeTx: (_, t) async => txAnswers[t] ?? neg,
      readFees: () async => (ok: true, rate: BigInt.from(feesRate)),
      build: (planJson) {
        builds.add(planJson);
        // an empty script repeats the first txid: a rebuild at the ceiling then CANNOT change the hex,
        // which is exactly the "no reconstruction exists" case one flow test pins.
        final txid = buildOut.isEmpty ? 'aa' * 32 : buildOut.removeAt(0);
        return '{"hex":"020000000101$txid","txid":"$txid"}';
      },
      clock: () => now,
      f3Window: const Duration(minutes: 5),
    );
  }

  final List<LiquidUtxo> rows;
  final List<SendAnswer> sendAnswers;
  final Map<String, TxProbe> txAnswers;
  final List<String> buildOut;
  final int feesRate;
  final MemoryLiquidIntentStore store;
  final List<String> posts = [];
  final List<String> builds = [];
  late final LiquidSendDriver driver;
  late final LiquidSendFlow flow;
  DateTime now = DateTime(2026, 11, 24);

  Future<LiquidQuote> quote() async {
    final r = await flow.quote(payAsset: lbtc, targetSat: BigInt.from(100000), recipient: lqBob);
    expect(r.why, isNull, reason: 'the quote must build: ${r.why}');
    return r.q!;
  }
}
