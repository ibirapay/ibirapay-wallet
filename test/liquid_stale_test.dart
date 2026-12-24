// The stale fallback of the Liquid card (staleFallback, a pure function): which failures may keep the last good values on
// screen, for how long, and how it chains. The wallet never invents a number: anything outside the rules keeps the declared state.
//
// NOT covered here: the home page's lifecycle pause (WidgetsBindingObserver cancels the refresh timer (20 s, or 60 s while the /chain/changes long-poll is healthy)
// and stops the long-poll on paused/hidden/detached, and restarts both plus a quiet refresh on resumed). HomePage needs a live Breez SDK + derived wallet and the repo has no
// widget harness for it (no test builds a HomePage), so a test would need a fake SDK of its own; the logic is a six-line switch.
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/liquid_balances.dart';

void main() {
  const now = 1800000000;
  final good = LiquidSnapshot('ok', assets: {lbtcAsset: LiquidAsset(BigInt.from(123), BigInt.from(4))}, txs: const []);
  LiquidSnapshot bad(String why) => LiquidSnapshot('unknown', why: why);
  LiquidSnapshot? run(LiquidSnapshot fresh, LiquidSnapshot? prev, int? prevAt, {int at = now}) =>
      staleFallback(fresh: fresh, prev: prev, prevAt: prevAt, now: at, transient: isTransientLiquidWhy);

  test('the transient set is closed: gate/network trouble only', () {
    for (final w in ['RATE_LIMITED', 'GATE_TIMEOUT', 'GATE_UNREACHABLE', 'NODE_STALE', 'CHAIN_READ_TIMEOUT', 'HTTP_429', 'TIMEOUT', 'HTTP_500', 'HTTP_502', 'HTTP_503']) {
      expect(isTransientLiquidWhy(w), isTrue, reason: w);
    }
    for (final w in ['CHAIN_DISABLED', 'PROOF', 'CHAIN_WARMING', 'NO_KEYS', 'BAD_BODY', 'HTTP_301', 'HTTP_400', 'HTTP_401', 'HTTP_403', 'HTTP_404', 'GATE_OFF', 'INSECURE_GATE', '']) {
      expect(isTransientLiquidWhy(w), isFalse, reason: w);
    }
    expect(isTransientLiquidWhy(null), isFalse);
  });

  test('a transient failure after a good read becomes stale with the same assets, the age and the failure code', () {
    final s = run(bad('RATE_LIMITED'), good, now - 600)!;
    expect(s.state, 'stale');
    expect(s.why, 'RATE_LIMITED');
    expect(s.at, now - 600);
    expect(s.assets[lbtcAsset]!.confirmed, BigInt.from(123));
    expect(s.assets[lbtcAsset]!.pending, BigInt.from(4));
  });

  test('a non-transient failure keeps the declared state (null = the fresh snapshot stands)', () {
    for (final w in ['CHAIN_DISABLED', 'PROOF', 'CHAIN_WARMING', 'NO_KEYS', 'BAD_BODY', 'HTTP_404']) {
      expect(run(bad(w), good, now - 60), isNull, reason: w);
    }
    expect(run(const LiquidSnapshot('scanning'), good, now - 60), isNull);
    expect(run(const LiquidSnapshot('unknown'), good, now - 60), isNull, reason: 'no code, no stale');
  });

  test('a read that is ok never falls back', () {
    expect(run(good, good, now - 60), isNull);
  });

  test('the window is 24 h: at the edge it shows, past it the declared state wins', () {
    expect(run(bad('TIMEOUT'), good, now - liquidStaleWindowSeconds), isNotNull);
    expect(run(bad('TIMEOUT'), good, now - liquidStaleWindowSeconds - 1), isNull);
  });

  test('no known time of the last ok read, or one in the future (clock moved back), or no previous snapshot: no stale', () {
    expect(run(bad('TIMEOUT'), good, null), isNull);
    expect(run(bad('TIMEOUT'), good, now + 5), isNull);
    expect(run(bad('TIMEOUT'), null, now - 60), isNull);
  });

  test('a previous snapshot that is itself unknown or scanning is nothing to show', () {
    expect(run(bad('TIMEOUT'), bad('RATE_LIMITED'), now - 60), isNull);
    expect(run(bad('TIMEOUT'), const LiquidSnapshot('scanning'), now - 60), isNull);
  });

  test('chaining: ok -> stale -> stale keeps the ORIGINAL age; ok again returns to ok; a non-transient failure after stale is declared', () {
    final t0 = now - 3600;
    final s1 = run(bad('RATE_LIMITED'), good, t0)!;
    final s2 = run(bad('GATE_TIMEOUT'), s1, t0)!; // the home keeps _liquidAt at the last OK read, not at the last stale
    expect(s2.state, 'stale');
    expect(s2.at, t0);
    expect(s2.why, 'GATE_TIMEOUT');
    expect(s2.assets[lbtcAsset]!.confirmed, BigInt.from(123));
    // a good read: the fallback steps aside (the home then takes the fresh ok and moves _liquidAt)
    expect(run(good, s2, t0), isNull);
    // after stale, a failure that is NOT transient is shown as that state, never as old numbers
    expect(run(bad('CHAIN_DISABLED'), s2, t0), isNull);
    // and a stale chain does not outlive the window
    expect(run(bad('TIMEOUT'), s2, t0, at: t0 + liquidStaleWindowSeconds + 1), isNull);
  });
}
