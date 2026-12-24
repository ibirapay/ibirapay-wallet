// The home's unified list: SDK payments (BTC on-chain and Lightning), the Liquid rail (L-BTC and DePix, read from
// our gate) and the stablecoin rails (the app's own history) in ONE time-ordered feed.
//
// Ordering is by the seconds each source knows: the SDK payment's timestamp, the Liquid row's block time (null when
// the gate did not give one — sorted LAST, never faked), the stablecoin row's own time. Ties keep the order the
// sources were merged in (SDK, Liquid, stablecoin): Dart's sort is unstable, so the merge decorates with the position
// instead of relying on it.
import 'package:breez_sdk_spark_flutter/breez_sdk_spark.dart' as breez;

import 'liquid_balances.dart';
import 'stable_history.dart';

/// One row of the feed. [ts] is unix seconds, null when the source gave none.
sealed class FeedItem {
  const FeedItem(this.ts);
  final int? ts;
}

class SdkFeed extends FeedItem {
  SdkFeed(breez.Payment p) : payment = p, super(p.timestamp.toInt());
  final breez.Payment payment;
}

class LiquidFeed extends FeedItem {
  LiquidFeed(this.tx) : super(tx.time);
  final LiquidTx tx;
}

class StableFeed extends FeedItem {
  StableFeed(this.tx) : super(tx.tsMs ~/ 1000);
  final StableTx tx;
}

/// The three sources merged, newest first. [liquid] null (the history could not be read) contributes nothing: the
/// Liquid card says so in its own place; the feed never shows a hole it cannot explain.
List<FeedItem> mergeFeed({required List<breez.Payment> payments, required List<LiquidTx>? liquid, required List<StableTx> stable}) {
  final src = <FeedItem>[
    ...payments.map(SdkFeed.new),
    if (liquid != null) ...liquid.map(LiquidFeed.new),
    ...stable.map(StableFeed.new),
  ];
  final order = [for (var i = 0; i < src.length; i++) (i, src[i])];
  order.sort((a, b) {
    final ta = a.$2.ts;
    final tb = b.$2.ts;
    if (ta == null && tb == null) return a.$1.compareTo(b.$1); // both untimed: the order the sources were merged in
    if (ta == null) return 1; // no time at all: last, after everything that has one
    if (tb == null) return -1;
    final c = tb.compareTo(ta);
    return c != 0 ? c : a.$1.compareTo(b.$1); // tie: the order the sources were merged in
  });
  return [for (final o in order) o.$2];
}
