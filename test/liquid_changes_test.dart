// The /chain/changes long-poll (liquid_changes.dart + LiquidChainClient.changes) against a fake gate that answers like the
// real route: 200 {changed, counter} (a hold the gate ended, or a change), 429 RATE_LIMITED / CHANGES_TOO_MANY, 503
// FOLLOWER_OFF / CHAIN_NOT_FOLLOWED / CHANGES_BUSY, 401 CHAIN_KEY — every error as {"error": CODE}. A poll the script has no
// answer for is HELD (the response stays open), exactly like the gate holds a poll with nothing new for ~55 s.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/liquid_balances.dart';
import 'package:wallet/liquid_chain.dart';
import 'package:wallet/liquid_changes.dart';
import 'package:wallet/wallet_seed.dart';

import 'liquid_chain_test.dart' show chainId, gateMbk, gateProof, gateXpub, keyMaterial;

typedef _Hit = ({String path, Map<String, String> query, String? key});

class _Gate {
  final hits = <_Hit>[];

  /// What /chain/changes answers next, in order; when it runs out the poll is held.
  final answers = <(int, Map<String, Object?>)>[];
  late final HttpServer server;

  List<_Hit> get polls => hits.where((h) => h.path == '/chain/changes').toList();
  List<int> get sinces => [for (final h in polls) int.parse(h.query['since']!)];

  Future<String> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final path = req.uri.path.substring('/api/liquid'.length);
      hits.add((path: path, query: req.uri.queryParameters, key: req.headers.value('x-liquid-chain-key')));
      (int, Map<String, Object?>)? out;
      if (path == '/chain/find') {
        final b = text.isEmpty ? const {} : jsonDecode(text) as Map;
        out = b['proof'] == gateProof ? (200, {'chain_id': chainId, 'active': true}) : (404, {'error': 'NO_CHAIN'});
      } else if (path == '/chain/changes') {
        if (answers.isEmpty) return; // held until the test ends
        out = answers.removeAt(0);
      } else {
        out = (404, {});
      }
      req.response.statusCode = out.$1;
      req.response.write(jsonEncode(out.$2));
      await req.response.close();
    });
    return 'http://127.0.0.1:${server.port}/api/liquid';
  }
}

Future<void> _until(bool Function() ok, {Duration within = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(within);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('condition not reached within $within');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle([int ms = 150]) => Future<void>.delayed(Duration(milliseconds: ms));

(int, Map<String, Object?>) _ok(bool changed, int counter) => (200, {'changed': changed, 'counter': counter});

void main() {
  final seed = mnemonicToSeed([...List.filled(11, 'abandon'), 'about']);
  late _Gate gate;
  late LiquidChainClient client;
  LiquidChangesLoop? loop;
  var changed = 0;
  var health = 0;

  LiquidChangesLoop make({Duration backoff = const Duration(seconds: 30), Duration minGap = Duration.zero}) =>
      loop = LiquidChangesLoop(chain: client, onChanged: () => changed++, onHealth: () => health++, backoff: () => backoff, minGap: minGap, ws: false); // the long-poll alone; the socket is test/liquid_ws_test.dart's

  final keepUrl = liquidGateUrl;
  setUp(() async {
    gate = _Gate();
    changed = 0;
    health = 0;
    liquidTimeout = const Duration(seconds: 20);
    liquidGateUrl = await gate.start();
    client = LiquidChainClient(xpub: gateXpub, mbkHex: gateMbk, registerSig: chainRegisterSig(seed, gateXpub, gateMbk));
  });
  tearDown(() async {
    loop?.stop();
    loop = null;
    LiquidChainClient.changesTimeout = const Duration(seconds: 70);
    liquidGateUrl = keepUrl;
    await gate.server.close(force: true);
  });

  test('the poll carries the chain id, the counter it asks from and the chain key — in the query and the header, never the mbk', () async {
    gate.answers.add(_ok(false, 0));
    make().start();
    await _until(() => gate.polls.isNotEmpty);
    final p = gate.polls.first;
    expect(p.query, {'chain_id': chainId, 'since': '0'});
    expect(p.key, chainKey(chainId, keyMaterial, gateMbk));
    expect(gate.hits.map((h) => h.query.values.join()).join(), isNot(contains(gateMbk)));
  });

  test('changed:true fires onChanged at once and the next poll asks from the new counter', () async {
    gate.answers.addAll([_ok(true, 1700000123456)]);
    make().start();
    await _until(() => gate.polls.length >= 2);
    expect(changed, 1);
    expect(gate.sinces.take(2), [0, 1700000123456]); // the first poll of a fresh app (since 0) is a change, not an error
    expect(loop!.since, 1700000123456);
  });

  test('changed:false re-polls with the SAME since and fires nothing', () async {
    gate.answers.addAll([_ok(true, 7), _ok(false, 7), _ok(false, 7)]);
    make().start();
    await _until(() => gate.polls.length >= 4);
    expect(gate.sinces.take(4), [0, 7, 7, 7]);
    expect(changed, 1, reason: 'only the first answer was a change');
  });

  test('a later change moves since again', () async {
    gate.answers.addAll([_ok(true, 5), _ok(false, 5), _ok(true, 9)]);
    make().start();
    await _until(() => gate.polls.length >= 4);
    expect(gate.sinces.take(4), [0, 5, 5, 9]);
    expect(changed, 2);
  });

  for (final e in [
    (429, 'RATE_LIMITED'),
    (429, 'CHANGES_TOO_MANY'),
    (503, 'FOLLOWER_OFF'),
    (503, 'CHAIN_NOT_FOLLOWED'),
    (503, 'CHANGES_BUSY'),
    (500, 'INTERNAL'),
  ]) {
    test('${e.$1} ${e.$2}: the short backoff first, then the same since again (never zeroed)', () async {
      gate.answers.addAll([_ok(true, 4), (e.$1, {'error': e.$2}), _ok(true, 8)]);
      make(backoff: const Duration(milliseconds: 400)).start();
      await _until(() => gate.polls.length >= 2); // 0, then 4
      final failedAt = DateTime.now();
      await _until(() => gate.polls.length >= 3);
      expect(DateTime.now().difference(failedAt), greaterThanOrEqualTo(const Duration(milliseconds: 300)), reason: 'backoff before the re-poll');
      expect(gate.sinces.take(3), [0, 4, 4], reason: 'the error keeps since');
      await _until(() => changed == 2);
      expect(loop!.running, isTrue);
    });
  }

  test('a body that is not {changed: bool, counter: int} is an error: backoff, no change fired', () async {
    gate.answers.addAll([(200, {'changed': 'yes', 'counter': 3}), (200, {'changed': true}), (200, {'changed': true, 'counter': -1})]);
    make(backoff: const Duration(milliseconds: 30)).start();
    await _until(() => gate.polls.length >= 4);
    expect(changed, 0);
    expect(gate.sinces.take(4), [0, 0, 0, 0]);
  });

  test('a network failure backs off too (the gate is not there)', () async {
    liquidGateUrl = 'http://127.0.0.1:1/api/liquid'; // nothing listens
    make(backoff: const Duration(seconds: 30)).start();
    await _settle(300);
    expect(loop!.running, isTrue);
    expect(loop!.healthy, isFalse);
    expect(gate.polls, isEmpty);
    expect(changed, 0);
  });

  test('401 CHAIN_KEY (after the one fresh find a stale key gets) stops the loop until the next start()', () async {
    gate.answers.addAll([(401, {'error': 'CHAIN_KEY'}), (401, {'error': 'CHAIN_KEY'}), _ok(true, 3)]);
    make(backoff: const Duration(milliseconds: 20)).start();
    await _until(() => !loop!.running);
    await _settle(250); // longer than any backoff: a loop that retried would have polled again
    expect(gate.polls.length, 2);
    expect(gate.hits.where((h) => h.path == '/chain/find').length, 2, reason: 'one find to start, one re-find on the stale key');
    expect(changed, 0);
    expect(loop!.healthy, isFalse);
    loop!.start(); // the home's resumed
    await _until(() => changed == 1);
    expect(loop!.since, 3);
  });

  test('another 4xx (a validation error) stops the loop; a 404 UNKNOWN_CHAIN twice does too', () async {
    gate.answers.add((400, {'error': 'BAD_REQUEST'}));
    make(backoff: const Duration(milliseconds: 20)).start();
    await _until(() => !loop!.running);
    await _settle(200);
    expect(gate.polls.length, 1);
    loop!.stop();

    gate.answers.addAll([(404, {'error': 'UNKNOWN_CHAIN'}), (404, {'error': 'UNKNOWN_CHAIN'})]);
    loop!.start();
    await _until(() => !loop!.running);
    await _settle(200);
    expect(gate.polls.length, 3);
  });

  test('the client giving up on a hold re-polls with the same since and NO backoff', () async {
    LiquidChainClient.changesTimeout = const Duration(milliseconds: 150);
    gate.answers.add(_ok(true, 6));
    make(backoff: const Duration(minutes: 5)).start(); // a backoff here would show as no third poll
    await _until(() => gate.polls.length >= 4);
    expect(gate.sinces.take(4), [0, 6, 6, 6]);
    expect(changed, 1);
    expect(loop!.running, isTrue);
  });

  test('healthy only after a good answer; an error, a timeout or a stop clears it, and onHealth tells each flip', () async {
    gate.answers.addAll([_ok(false, 0), (503, {'error': 'FOLLOWER_OFF'})]);
    make(backoff: const Duration(seconds: 30), minGap: const Duration(milliseconds: 400)).start(); // the gap keeps "healthy" visible
    expect(loop!.healthy, isFalse, reason: 'no answer yet');
    await _until(() => loop!.healthy);
    expect(health, 1);
    await _until(() => !loop!.healthy); // the 503 comes right after
    expect(health, 2);
    expect(loop!.running, isTrue, reason: 'in backoff, not stopped');
  });

  test('a timeout while healthy flips it back to unhealthy, a later answer to healthy again', () async {
    LiquidChainClient.changesTimeout = const Duration(milliseconds: 200);
    gate.answers.add(_ok(false, 0));
    make().start();
    await _until(() => loop!.healthy);
    await _until(() => !loop!.healthy); // the second poll is held past the client's timeout
    gate.answers.add(_ok(false, 0));
    await _until(() => loop!.healthy);
  });

  test('stop() ends the loop: the held poll is cut and nothing more is asked, its late answer is ignored', () async {
    gate.answers.add(_ok(true, 2));
    make().start();
    await _until(() => gate.polls.length >= 2); // the second one is held
    final before = health;
    loop!.stop();
    expect(loop!.running, isFalse);
    expect(loop!.healthy, isFalse);
    expect(health, before, reason: 'stop is silent: the home is stopping everything itself');
    await _settle(300);
    expect(gate.polls.length, 2);
    expect(changed, 1);
  });

  test('stop() also ends a backoff in progress', () async {
    gate.answers.addAll([(503, {'error': 'FOLLOWER_OFF'}), _ok(true, 1)]);
    make(backoff: const Duration(milliseconds: 300)).start();
    await _until(() => gate.polls.isNotEmpty);
    await _settle(50);
    loop!.stop();
    await _settle(500); // past the backoff: the re-poll must not happen
    expect(gate.polls.length, 1);
    expect(changed, 0);
  });

  test('start() after stop() resumes from the counter it had (no replay) and polls again', () async {
    gate.answers.add(_ok(true, 11));
    make().start();
    await _until(() => gate.polls.length >= 2);
    loop!.stop();
    await _settle(100);
    expect(loop!.running, isFalse);
    loop!.start();
    loop!.start(); // a second start while running is nothing
    gate.answers.add(_ok(true, 12));
    await _until(() => gate.polls.length >= 3);
    expect(gate.sinces.sublist(0, 3), [0, 11, 11]);
    await _until(() => changed == 2);
    expect(loop!.since, 12);
    expect(loop!.running, isTrue);
  });

  test('minGap: a gate that answers at once does not become a hot loop', () async {
    gate.answers.addAll([for (var i = 0; i < 50; i++) _ok(false, 0)]);
    make(minGap: const Duration(milliseconds: 100)).start();
    await _settle(350);
    expect(gate.polls.length, inInclusiveRange(2, 5));
  });

  test('an onChanged that throws does not kill the loop', () async {
    gate.answers.addAll([_ok(true, 1), _ok(true, 2)]);
    var calls = 0;
    loop = LiquidChangesLoop(chain: client, onChanged: () { calls++; throw StateError('boom'); }, minGap: Duration.zero, ws: false);
    loop!.start();
    await _until(() => calls == 2);
    expect(loop!.since, 2);
  });

  test('a gate that is not https (and not loopback) is refused: nothing is sent', () async {
    liquidGateUrl = 'http://gate.invalid/api/liquid';
    make(backoff: const Duration(seconds: 30)).start();
    await _settle(200);
    expect(gate.hits, isEmpty);
    expect(loop!.healthy, isFalse);
  });
}
