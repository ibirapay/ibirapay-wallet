import 'package:breez_sdk_spark_flutter/breez_sdk_spark.dart' as breez;
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/home_feed.dart';
import 'package:wallet/liquid_balances.dart';
import 'package:wallet/stable_history.dart';

breez.Payment pay(String id, int ts) => breez.Payment(
  id: id,
  paymentType: breez.PaymentType.receive,
  status: breez.PaymentStatus.completed,
  amount: BigInt.from(1000),
  fees: BigInt.zero,
  timestamp: BigInt.from(ts),
  method: breez.PaymentMethod.deposit,
);

LiquidTx lq(int? ts, int sat) => LiquidTx(asset: lbtcAsset, amountSat: BigInt.from(sat), pending: false, time: ts);

StableTx st(String id, int tsMs) => StableTx(id: id, net: 'polygon', symbol: 'USDT', amount: '1', dir: 'in', cp: '', tsMs: tsMs, status: 'confirmed');

/// What a feed item is, by source, for the assertions.
String kindOf(FeedItem f) => switch (f) {
  SdkFeed(:final payment) => 'sdk:${payment.id}',
  LiquidFeed(:final tx) => 'liquid:${tx.amountSat}',
  StableFeed(:final tx) => 'stable:${tx.id}',
};

void main() {
  test('one time-ordered list across the three rails, newest first', () {
    final feed = mergeFeed(
      payments: [pay('sdk-old', 100), pay('sdk-new', 300)],
      liquid: [lq(200, 5), lq(400, 7)],
      stable: [st('st-mid', 250 * 1000)],
    );
    expect(feed.map(kindOf).toList(), ['liquid:7', 'sdk:sdk-new', 'stable:st-mid', 'liquid:5', 'sdk:sdk-old']);
  });

  test('rows with no time go last, in source order, after everything dated', () {
    final feed = mergeFeed(
      payments: [pay('sdk', 100)],
      liquid: [lq(null, 1), lq(null, 2), lq(50, 3)],
      stable: [st('st', 10 * 1000)],
    );
    expect(feed.map(kindOf).toList(), ['sdk:sdk', 'liquid:3', 'stable:st', 'liquid:1', 'liquid:2']);
  });

  test('a tie keeps the order the sources were merged in: SDK, Liquid, stablecoin', () {
    final feed = mergeFeed(payments: [pay('sdk', 100)], liquid: [lq(100, 1)], stable: [st('st', 100 * 1000)]);
    expect(feed.map((f) => f.ts).toList(), [100, 100, 100]);
    expect(feed.map(kindOf).toList(), ['sdk:sdk', 'liquid:1', 'stable:st']);
  });

  test('null liquid contributes nothing; all sources empty is an empty feed', () {
    expect(mergeFeed(payments: const [], liquid: null, stable: const []).isEmpty, isTrue);
    final feed = mergeFeed(payments: [pay('sdk', 1)], liquid: null, stable: [st('st', 2000)]);
    expect(feed.map(kindOf).toList(), ['stable:st', 'sdk:sdk']);
  });
}
