// The WebSocket transport of LiquidChangesLoop (liquid_changes.dart + LiquidChainClient.openChangesSocket) against a
// fake gate that serves BOTH routes like the real one: GET /api/liquid/chain/ws (the same chain key header; a pre-upgrade
// answer is a plain HTTP error with {"error": CODE}; after the upgrade {"ready":true,"counter":N}, then
// {"changed":bool,"counter":M} messages, closed with 1011 when the follower falls) and GET /chain/changes (the long-poll
// fallback, answers scripted in order; with none left the poll is HELD, like the gate holds a poll with nothing new).
// The watchdog and the socket retry backoff are injected, so nothing here sleeps for real.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/liquid_balances.dart';
import 'package:wallet/liquid_chain.dart';
import 'package:wallet/liquid_changes.dart';
import 'package:wallet/wallet_seed.dart';

import 'liquid_chain_test.dart' show chainId, gateMbk, gateProof, gateXpub, keyMaterial;

typedef _Hit = ({String path, Map<String, String> query, String? key});
typedef _Script = Future<void> Function(HttpRequest req);

class _Gate {
  final hits = <_Hit>[];

  /// What /chain/changes answers next, in order; when it runs out the poll is held.
  final answers = <(int, Map<String, Object?>)>[];

  /// What each /chain/ws connection does, in order; when it runs out the gate refuses with 503 FOLLOWER_OFF.
  final scripts = <_Script>[];
  final wsStarts = <DateTime>[];
  final sockets = <WebSocket>[];
  late final HttpServer server;

  List<_Hit> get polls => hits.where((h) => h.path == '/chain/changes').toList();
  List<_Hit> get wsHits => hits.where((h) => h.path == '/chain/ws').toList();
  List<int> get sinces => [for (final h in polls) int.parse(h.query['since']!)];

  static Future<void> _refuse(HttpRequest req, int status, String code) async {
    req.response.statusCode = status;
    req.response.write(jsonEncode({'error': code}));
    await req.response.close();
  }

  /// A connection refused BEFORE the upgrade, like the gate's 401 / 429 / 503.
  _Script refuse(int status, String code) => (req) => _refuse(req, status, code);

  /// A connection that upgrades and then runs [body] (not awaited: it may keep talking while the test checks).
  _Script session(FutureOr<void> Function(WebSocket ws) body) => (req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.listen((_) {}, onError: (_) {});
        unawaited(Future<void>.sync(() => body(ws)).catchError((_) {}));
      };

  Future<String> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path.substring('/api/liquid'.length);
      hits.add((path: path, query: req.uri.queryParameters, key: req.headers.value('x-liquid-chain-key')));
      if (path == '/chain/ws') {
        wsStarts.add(DateTime.now());
        if (!WebSocketTransformer.isUpgradeRequest(req)) return _refuse(req, 400, 'NOT_WS');
        if (req.headers.value('x-liquid-chain-key') == null) return _refuse(req, 401, 'CHAIN_KEY');
        final run = scripts.isEmpty ? refuse(503, 'FOLLOWER_OFF') : scripts.removeAt(0);
        return run(req);
      }
      final text = await utf8.decoder.bind(req).join();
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

Future<void> _until(bool Function() ok, {Duration within = const Duration(seconds: 8)}) async {
  final end = DateTime.now().add(within);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('condition not reached within $within');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle([int ms = 150]) => Future<void>.delayed(Duration(milliseconds: ms));

(int, Map<String, Object?>) _ok(bool changed, int counter) => (200, {'changed': changed, 'counter': counter});

String _ready(int counter) => jsonEncode({'ready': true, 'counter': counter});
String _chg(int counter) => jsonEncode({'changed': true, 'counter': counter});
String _beat(int counter) => jsonEncode({'changed': false, 'counter': counter});

/// A text frame (a String) or a binary one (a `List<int>`), only while the socket is still open.
void _send(WebSocket ws, Object m) {
  if (ws.readyState == WebSocket.open) ws.add(m);
}

void main() {
  final seed = mnemonicToSeed([...List.filled(11, 'abandon'), 'about']);
  late _Gate gate;
  late LiquidChainClient client;
  LiquidChangesLoop? loop;
  var changed = 0;
  var health = 0;

  LiquidChangesLoop make({
    Duration watchdog = const Duration(seconds: 45),
    List<Duration> wsBackoff = const [Duration(seconds: 10)],
    Duration backoff = const Duration(seconds: 30),
    Duration minGap = Duration.zero,
  }) =>
      loop = LiquidChangesLoop(
          chain: client, onChanged: () => changed++, onHealth: () => health++, backoff: () => backoff, minGap: minGap, wsWatchdog: watchdog, wsBackoff: wsBackoff);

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
    for (final s in gate.sockets) {
      try {
        unawaited(s.close().catchError((_) {}));
      } catch (_) {}
    }
    liquidGateUrl = keepUrl;
    await gate.server.close(force: true);
  });

  group('liquidWsUri', () {
    test('http becomes ws, https becomes wss, with /chain/ws and the chain id in the query', () {
      expect(liquidWsUri('https://rpc.pagcoin.org/api/liquid', 'w_abc').toString(), 'wss://rpc.pagcoin.org/api/liquid/chain/ws?chain_id=w_abc');
      expect(liquidWsUri('http://127.0.0.1:8080/api/liquid', 'w_abc').toString(), 'ws://127.0.0.1:8080/api/liquid/chain/ws?chain_id=w_abc');
      expect(liquidWsUri('https://rpc.pagcoin.org/api/liquid/', 'x').toString(), 'wss://rpc.pagcoin.org/api/liquid/chain/ws?chain_id=x');
    });

    test('any other scheme (or none) has no socket URL', () {
      expect(liquidWsUri('ftp://rpc.pagcoin.org/api/liquid', 'x'), isNull);
      expect(liquidWsUri('wss://rpc.pagcoin.org/api/liquid', 'x'), isNull);
      expect(liquidWsUri('', 'x'), isNull);
    });
  });

  test('the socket carries the chain id in the query and the chain key in the header — never the mbk', () async {
    gate.scripts.add(gate.session((ws) => _send(ws, _ready(5))));
    make().start();
    await _until(() => gate.wsHits.isNotEmpty);
    final w = gate.wsHits.first;
    expect(w.query, {'chain_id': chainId});
    expect(w.key, chainKey(chainId, keyMaterial, gateMbk));
    expect(gate.hits.map((h) => h.query.values.join()).join(), isNot(contains(gateMbk)));
  });

  test('ready fires onChanged once (since moved from 0), then changed:true fires again; the long-poll is never asked', () async {
    gate.scripts.add(gate.session((ws) async {
      _send(ws, _ready(5));
      await _settle(300);
      _send(ws, _chg(6));
    }));
    make().start();
    await _until(() => changed == 1);
    expect(loop!.since, 5, reason: 'the ready counter');
    expect(loop!.healthy, isTrue);
    await _until(() => changed == 2);
    expect(loop!.since, 6);
    expect(gate.polls, isEmpty);
    expect(loop!.healthy, isTrue);
    expect(loop!.running, isTrue);
  });

  test('a ready that carries the counter we already have is not a change', () async {
    gate.scripts.add(gate.session((ws) => _send(ws, _ready(0))));
    make().start();
    await _until(() => loop!.healthy);
    await _settle(200);
    expect(changed, 0);
    expect(loop!.since, 0);
  });

  test('changed:false (the heartbeat) fires nothing and keeps the channel healthy past the watchdog', () async {
    gate.scripts.add(gate.session((ws) async {
      _send(ws, _ready(5));
      for (var i = 0; i < 10; i++) {
        await _settle(100);
        _send(ws, _beat(5));
      }
    }));
    make(watchdog: const Duration(milliseconds: 300)).start();
    await _until(() => changed == 1);
    await _settle(700); // more than two watchdogs: only the heartbeats kept it alive
    expect(changed, 1);
    expect(loop!.healthy, isTrue);
    expect(gate.polls, isEmpty, reason: 'still in socket mode');
    expect(gate.wsStarts.length, 1);
  });

  test('watchdog: silence past the limit closes the socket and the long-poll takes over from the SAME since', () async {
    gate.scripts.add(gate.session((ws) => _send(ws, _ready(7)))); // then silence
    gate.answers.add(_ok(false, 7));
    make(watchdog: const Duration(milliseconds: 300)).start();
    await _until(() => changed == 1);
    await _until(() => gate.polls.isNotEmpty);
    expect(gate.sinces.first, 7, reason: 'the since is shared: the poll asks from what the socket saw');
    await _until(() => gate.sockets.first.readyState == WebSocket.closed);
    await _until(() => loop!.healthy); // the poll answered
    expect(loop!.running, isTrue);
    expect(changed, 1);
  });

  test('close 1011 (the follower fell) goes straight to the long-poll', () async {
    gate.scripts.add(gate.session((ws) async {
      _send(ws, _ready(3));
      await _settle(50);
      await ws.close(WebSocketStatus.internalServerError, 'FOLLOWER_OFF');
    }));
    gate.answers.add(_ok(false, 3));
    make().start();
    await _until(() => gate.polls.isNotEmpty);
    expect(gate.sinces.first, 3);
    expect(changed, 1);
    expect(loop!.running, isTrue);
    await _until(() => loop!.healthy);
  });

  for (final e in [(401, 'CHAIN_KEY'), (429, 'RATE_LIMITED'), (429, 'CHANGES_TOO_MANY'), (503, 'FOLLOWER_OFF'), (503, 'CHAIN_NOT_FOLLOWED'), (503, 'CHANGES_BUSY')]) {
    test('pre-upgrade ${e.$1} ${e.$2}: the long-poll takes over, and the socket is not retried in a hot loop', () async {
      gate.scripts.add(gate.refuse(e.$1, e.$2));
      gate.answers.addAll([for (var i = 0; i < 100; i++) _ok(false, 0)]);
      make(minGap: const Duration(milliseconds: 30)).start(); // the polls turn fast: the socket's own backoff (10 s) is what holds it back
      await _until(() => gate.polls.length >= 3);
      await _settle(300);
      expect(gate.wsStarts.length, 1);
      expect(loop!.running, isTrue);
      expect(changed, 0);
      await _until(() => loop!.healthy);
    });
  }

  test('a refused socket and an unreachable gate both fall back without throwing', () async {
    liquidGateUrl = 'http://127.0.0.1:1/api/liquid'; // nothing listens
    make().start();
    await _settle(300);
    expect(loop!.running, isTrue);
    expect(loop!.healthy, isFalse);
    expect(gate.hits, isEmpty);
  });

  test('a gate that is not https (and not loopback) is refused: no socket, no poll, nothing sent', () async {
    liquidGateUrl = 'http://gate.invalid/api/liquid';
    make().start();
    await _settle(250);
    expect(gate.hits, isEmpty);
    expect(loop!.healthy, isFalse);
  });

  test('socket retry backoff: each failed attempt waits the next step, and the last step is the ceiling', () async {
    const steps = [Duration(milliseconds: 150), Duration(milliseconds: 300), Duration(milliseconds: 600)];
    gate.answers.addAll([for (var i = 0; i < 400; i++) _ok(false, 0)]); // polls that answer at once: the fallback's turns
    make(wsBackoff: steps, minGap: const Duration(milliseconds: 20)).start(); // every attempt is refused (no script): 503 FOLLOWER_OFF
    await _until(() => gate.wsStarts.length >= 5);
    final gaps = [for (var i = 1; i < 5; i++) gate.wsStarts[i].difference(gate.wsStarts[i - 1])];
    const slack = Duration(milliseconds: 20);
    expect(gaps[0], greaterThanOrEqualTo(steps[0] - slack));
    expect(gaps[1], greaterThanOrEqualTo(steps[1] - slack));
    expect(gaps[2], greaterThanOrEqualTo(steps[2] - slack));
    expect(gaps[3], greaterThanOrEqualTo(steps[2] - slack), reason: 'the ceiling repeats');
    expect(gaps[3], lessThan(const Duration(milliseconds: 1400)), reason: 'and does not keep growing');
    expect(changed, 0);
  });

  test('back to the socket: the since is shared both ways (socket saw 7 → poll asks 7 → ready 9 fires at once) and the poll stops', () async {
    gate.scripts.addAll([
      gate.session((ws) async {
        _send(ws, _ready(7));
        await _settle(50);
        await ws.close(WebSocketStatus.internalServerError, 'FOLLOWER_OFF');
      }),
      gate.session((ws) => _send(ws, _ready(9))), // then silence
    ]);
    gate.answers.addAll([for (var i = 0; i < 300; i++) _ok(false, 7)]);
    make(wsBackoff: const [Duration(milliseconds: 200)], minGap: const Duration(milliseconds: 30)).start();
    await _until(() => changed == 1);
    expect(loop!.since, 7);
    await _until(() => changed == 2, within: const Duration(seconds: 10));
    expect(loop!.since, 9);
    expect(gate.sinces, isNotEmpty);
    expect(gate.sinces.every((s) => s == 7), isTrue, reason: 'every fallback poll asked from what the first socket saw');
    expect(gate.wsStarts.length, 2);
    final polled = gate.polls.length;
    await _settle(300);
    expect(gate.polls.length, polled, reason: 'in socket mode again the long-poll is not asked');
    expect(loop!.healthy, isTrue);
    expect(loop!.running, isTrue);
  });

  test('the other way: what the poll saw is what the next ready is compared with (same counter = no second change)', () async {
    gate.scripts.addAll([gate.refuse(503, 'FOLLOWER_OFF'), gate.session((ws) => _send(ws, _ready(12)))]);
    gate.answers.addAll([_ok(true, 12), for (var i = 0; i < 300; i++) _ok(false, 12)]);
    make(wsBackoff: const [Duration(milliseconds: 150)], minGap: const Duration(milliseconds: 30)).start();
    await _until(() => changed == 1);
    expect(loop!.since, 12);
    await _until(() => gate.sockets.isNotEmpty);
    await _settle(250);
    expect(changed, 1, reason: 'the socket opened on the very counter the poll had already refreshed for');
    expect(loop!.since, 12);
  });

  test('stop() in socket mode closes the socket and nothing more is asked', () async {
    gate.scripts.add(gate.session((ws) => _send(ws, _ready(2))));
    make(wsBackoff: const [Duration(milliseconds: 100)]).start();
    await _until(() => changed == 1);
    final before = health;
    loop!.stop();
    expect(loop!.running, isFalse);
    expect(loop!.healthy, isFalse);
    expect(health, before, reason: 'stop is silent: the home is stopping everything itself');
    await _until(() => gate.sockets.first.readyState == WebSocket.closed);
    await _settle(400); // past the socket backoff: no new attempt, no poll
    expect(gate.wsStarts.length, 1);
    expect(gate.polls, isEmpty);
    expect(changed, 1);
  });

  test('stop() in fallback mode cuts the held poll and no socket attempt follows', () async {
    gate.scripts.add(gate.refuse(503, 'FOLLOWER_OFF'));
    make(wsBackoff: const [Duration(milliseconds: 100)]).start();
    await _until(() => gate.polls.isNotEmpty); // held: no answer scripted
    loop!.stop();
    expect(loop!.running, isFalse);
    await _settle(400);
    expect(gate.wsStarts.length, 1);
    expect(gate.polls.length, 1);
    expect(changed, 0);
  });

  test('stop() while the socket is still connecting leaves nothing open', () async {
    gate.scripts.add((req) async {
      await _settle(150); // the upgrade lands after the stop
      await gate.session((ws) => _send(ws, _ready(4)))(req);
    });
    make().start();
    await _until(() => gate.wsStarts.isNotEmpty);
    loop!.stop();
    await _until(() => gate.sockets.isNotEmpty && gate.sockets.first.readyState == WebSocket.closed);
    expect(changed, 0, reason: 'a ready that arrives after the stop is not ours to use');
    expect(loop!.since, 0);
  });

  test('start() twice opens one socket; stop() then start() resumes with the counter it had', () async {
    gate.scripts.addAll([gate.session((ws) => _send(ws, _ready(4))), gate.session((ws) => _send(ws, _ready(4)))]);
    make().start();
    loop!.start();
    await _until(() => changed == 1);
    await _settle(150);
    expect(gate.wsStarts.length, 1);
    loop!.stop();
    loop!.start();
    await _until(() => gate.wsStarts.length == 2);
    await _until(() => loop!.healthy);
    await _settle(100);
    expect(changed, 1, reason: 'no replay: the second ready carries the counter the first one already refreshed for');
    expect(loop!.since, 4);
  });

  group('a message the protocol does not allow is a failure of the channel, never a change', () {
    final cases = <(String, bool, Object)>[
      ('not JSON', false, 'hello'),
      ('not an object', false, '[1,2]'),
      ('no counter', false, jsonEncode({'ready': true})),
      ('a string counter', false, jsonEncode({'ready': true, 'counter': '5'})),
      ('a float counter', false, jsonEncode({'ready': true, 'counter': 5.5})),
      ('a negative counter', false, jsonEncode({'ready': true, 'counter': -1})),
      ('ready that is not true', false, jsonEncode({'ready': false, 'counter': 1})),
      ('a change before ready', false, _chg(6)),
      ('a binary frame', false, <int>[1, 2, 3]),
      ('after ready: not JSON', true, '{changed'),
      ('after ready: no counter', true, jsonEncode({'changed': true})),
      ('after ready: changed not a bool', true, jsonEncode({'changed': 'yes', 'counter': 3})),
      ('after ready: a string counter', true, jsonEncode({'changed': true, 'counter': '3'})),
      ('after ready: a second ready', true, _ready(0)),
      ('after ready: a binary frame', true, <int>[9]),
    ];
    for (final c in cases) {
      test(c.$1, () async {
        gate.scripts.add(gate.session((ws) async {
          if (c.$2) {
            _send(ws, _ready(0)); // the counter we already have: ready itself fires nothing
            await _settle(50);
          }
          _send(ws, c.$3);
        }));
        make().start();
        await _until(() => gate.polls.isNotEmpty); // the fallback took over
        expect(changed, 0);
        expect(loop!.since, 0);
        await _until(() => gate.sockets.first.readyState == WebSocket.closed);
      });
    }
  });

  // The review HIGH of 12-19: dart:io's WebSocket.connect follows 3xx and re-sends every header except a fixed
  // sensitive list — x-liquid-chain-key is NOT in it — to the redirect target. The manual handshake must never do that.
  group('the manual handshake never leaks the chain key', () {
    test('RFC6455: the sample key of the RFC produces the sample accept', () {
      expect(LiquidChainClient.wsAccept('dGhlIHNhbXBsZSBub25jZQ=='), 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=');
    });

    test('a 3xx is NOT followed: the target never sees a request, and the loop falls back to the long-poll', () async {
      final steal = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var stealHits = 0;
      steal.listen((req) {
        stealHits++;
        req.response.close();
      });
      gate.scripts.add((req) async {
        req.response.statusCode = 302;
        req.response.headers.set('location', 'http://127.0.0.1:${steal.port}/steal');
        await req.response.close();
      });
      gate.answers.add(_ok(false, 0)); // the long-poll fallback answers
      make().start();
      await _until(() => gate.polls.isNotEmpty);
      await _settle(250);
      expect(stealHits, 0, reason: 'the redirect target must never be contacted — the key rides only the header');
      expect(gate.wsHits.length, 1, reason: 'one attempt, no redirect hop');
      await steal.close(force: true);
    });

    test('a 101 that is not the gate (wrong Sec-WebSocket-Accept) never becomes a socket', () async {
      gate.scripts.add((req) async {
        req.response.statusCode = 101;
        req.response.headers.set('upgrade', 'websocket');
        req.response.headers.set('connection', 'Upgrade');
        req.response.headers.set('sec-websocket-accept', base64.encode(utf8.encode('not-the-gate')));
        await req.response.close();
      });
      gate.answers.add(_ok(false, 0));
      make().start();
      await _until(() => gate.polls.isNotEmpty); // no socket: the fallback took over
      expect(gate.sockets, isEmpty, reason: 'a fake 101 never upgrades');
      expect(loop!.running, isTrue);
    });
  });
}
