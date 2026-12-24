// The shared Liquid gate plumbing against a FAKE gate that answers with the real wallet-api /api/liquid shapes. Every
// Liquid call of the app speaks to the wallet's chain (test/liquid_chain_test.dart, app delta #4 — the node's /watch
// + token pair is gone); what is tested here is the exchange itself, the balance map and the amount formats.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/i18n.dart' show Lang, lang;
import 'package:wallet/liquid_balances.dart';

/// A fake gate answering each path from a per-path script (the last answer repeats), recording every request.
class _FakeGate {
  _FakeGate(Map<String, List<(int, Map<String, Object?>)>> script) {
    _queue.addAll({for (final e in script.entries) e.key: [...e.value]});
  }
  final _queue = <String, List<(int, Map<String, Object?>)>>{};
  final hits = <({String path, String? key, Map<String, Object?>? body})>[];
  late final HttpServer server;

  Future<String> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final path = req.uri.path.substring('/api/liquid'.length);
      hits.add((path: path, key: req.headers.value('x-liquid-chain-key'), body: body.isEmpty ? null : jsonDecode(body)));
      final q = _queue[path]!;
      final (status, resp) = q.length > 1 ? q.removeAt(0) : q.first;
      req.response.statusCode = status;
      final location = resp['__location']; // a redirect's target (the rest of the map is its body)
      if (location is String) req.response.headers.set(HttpHeaders.locationHeader, location);
      req.response.write(jsonEncode(resp));
      await req.response.close();
    });
    return 'http://127.0.0.1:${server.port}/api/liquid';
  }

  int countOf(String path) => hits.where((h) => h.path == path).length;
}

final okBalance = {
  'state': 'ok',
  'assets': {
    lbtcAsset: {'confirmed_sat': 100000, 'pending_sat': 0},
    depixAsset: {'confirmed_sat': 250000000000, 'pending_sat': 1050000000},
  },
  'utxo_count': 2,
  'tip': {'height': 4155100},
};

void main() {
  final open = <_FakeGate>[];
  setUp(() {
    liquidTimeout = const Duration(seconds: 20);
  });
  tearDown(() async {
    liquidTimeout = const Duration(seconds: 20);
    for (final g in open) {
      await g.server.close(force: true);
    }
    open.clear();
  });
  Future<_FakeGate> use(Map<String, List<(int, Map<String, Object?>)>> script) async {
    final g = _FakeGate(script);
    open.add(g);
    liquidGateUrl = await g.start();
    return g;
  }

  test('liquidGateExchange: 200 object, the gate\'s body code, HTTP_<n> without one, BAD_BODY for a non-object', () async {
    final gate = await use({
      '/a': [(200, {'x': 1})],
      '/b': [(503, {'error': 'NODE_STALE'})],
      '/c': [(404, <String, Object?>{})],
    });
    final a = await liquidGateExchange('/a', headers: {'x-liquid-chain-key': 'k'});
    expect((a.status, a.code), (200, null));
    expect(a.body, {'x': 1});
    expect((gate.hits.single.path, gate.hits.single.key), ('/a', 'k'), reason: 'a key travels in the header, never in the URL');
    final b = await liquidGateExchange('/b');
    expect((b.status, b.code), (503, 'NODE_STALE'));
    final c = await liquidGateExchange('/c', body: {'p': 1});
    expect((c.status, c.code), (404, 'HTTP_404'));
    liquidGateUrl = 'http://127.0.0.1:1/api/liquid';
    expect((await liquidGateExchange('/a')).code, 'GATE_UNREACHABLE');
  });

  test('a 3xx is never followed: HTTP_3xx whatever its body says, and the chain key never reaches the target', () async {
    final gate = await use({'/a': [(200, {'x': 1})]});
    final target = '$liquidGateUrl/a';
    for (final status in [301, 302, 303, 307, 308]) {
      gate._queue['/r$status'] = [(status, {'__location': target, 'error': 'NO_CHAIN'})];
    }
    for (final status in [301, 302, 303, 307, 308]) {
      final got = await liquidGateExchange('/r$status', headers: {'x-liquid-chain-key': 'k'}, body: status == 307 ? {'p': 1} : null);
      expect((got.status, got.code, got.body), (status, 'HTTP_$status', null), reason: 'a body code on a redirect is not the gate speaking');
    }
    expect(gate.countOf('/a'), 0, reason: 'the redirect target never saw the request, nor its key');
  });

  test('parseLiquidAssets: sats parse, pending stays apart; one bad field makes the WHOLE map unreadable (H2)', () {
    final a = parseLiquidAssets(okBalance['assets'])!;
    expect(a[lbtcAsset]!.confirmed, BigInt.from(100000));
    expect(a[depixAsset]!.confirmed, BigInt.from(250000000000));
    expect(a[depixAsset]!.pending, BigInt.from(1050000000));
    expect(parseLiquidAssets(<String, Object?>{}), isEmpty); // a real zero: the gate lists only assets with UTXOs
    expect(parseLiquidAssets(null), isNull);
    expect(parseLiquidAssets({depixAsset: {'confirmed_sat': '250000000000', 'pending_sat': 0}}), isNull);
    expect(parseLiquidAssets({depixAsset: {'confirmed_sat': -1, 'pending_sat': 0}}), isNull);
    expect(parseLiquidAssets({depixAsset: {'confirmed_sat': 1}}), isNull);
    expect(parseLiquidAssets({depixAsset: 5}), isNull);
  });

  test('amounts print 8 decimals, truncated, comma separator; a negative keeps its sign (never Euclidean)', () {
    expect(liquidAmount(BigInt.from(100000)), '0,00100000');
    expect(liquidAmount(BigInt.from(250000000000)), '2500,00000000');
    expect(liquidAmount(BigInt.from(1)), '0,00000001');
    expect(liquidAmount(BigInt.zero), '0,00000000');
    expect(liquidAmount(-BigInt.one), '-0,00000001');
  });

  test('the reading form drops the trailing zeros of the fraction and the comma when nothing is left, never rounds', () {
    String s(int sat) => liquidAmountShort(BigInt.from(sat));
    expect(s(830000000), '8,3');
    expect(s(0), '0');
    expect(s(100000000), '1');
    expect(s(1000000000), '10'); // the zeros of the INTEGER part stay
    expect(s(250000000000), '2500');
    expect(s(100000), '0,001');
    expect(s(1), '0,00000001'); // a digit that is not a zero stays, in its place
    expect(s(100000001), '1,00000001');
    expect(liquidAmountShort(-BigInt.one), '-0,00000001');
    expect(liquidAmountShort(-BigInt.from(830000000)), '-8,3');
  });

  test('in English the reading form uses the point, so 1.234 is never read as one thousand two hundred thirty-four', () {
    addTearDown(() => lang.value = Lang.pt);
    lang.value = Lang.en;
    expect(liquidAmountShort(BigInt.from(123400000)), '1.234');
    expect(liquidAmountShort(BigInt.from(830000000)), '8.3');
    expect(liquidAmount(BigInt.from(123400000)), '1.23400000'); // the amount the user authorizes reads the same way
    expect(liquidAmountShort(BigInt.zero), '0');
    lang.value = Lang.pt;
    expect(liquidAmountShort(BigInt.from(123400000)), '1,234');
  });
}
