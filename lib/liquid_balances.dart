// The Liquid rail, read through OUR OWN gate (wallet-api /api/liquid on rpc.pagcoin.org). Since the chain
// self-register (12/2026) every Liquid call of this app speaks to the wallet's CHAIN (liquid_chain.dart:
// /chain/find|register, then /chain/balance, /chain/history and the send routes with the chain key in a header; the
// gate unblinds with the registered SLIP-77 master). ONE path (app delta #4): the node's /watch + token pair is gone
// from the app — the gate refuses `w_` chains there. What stays here is the shared plumbing: the gate exchange, the
// snapshot types, the amount formats.
// Fail-closed like every other read in this app: `scanning` and any error code are answers of their own, never a
// zero; a body we cannot parse is BAD_BODY, never a half-parsed number (the Fable review of 11-21 is this file's
// contract-test: an empty `assets` map in state ok means zero — the gate only lists assets that HAVE UTXOs — but
// any malformed field makes the whole read unknown).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'i18n.dart' show decimalSeparator;

/// Our gate (the same wallet-api that fronts the Polygon relay). An empty URL switches the rail off — the card then
/// shows it unreadable, never zero. A test points it at its local fake gate.
String liquidGateUrl = const String.fromEnvironment('LIQUID_GATE_URL', defaultValue: 'https://rpc.pagcoin.org/api/liquid');

/// The whole exchange — connect, send, read the body — must end inside this; a gate that answers headers then
/// stalls cannot freeze a home refresh forever (review M4). Tests shorten it.
Duration liquidTimeout = const Duration(seconds: 20);

/// The two assets of this rail, by EXACT hex — never by ticker or label (the plan's F13; DePix has no consensus name).
const lbtcAsset = '6f0279e9ed041c3d710a9f57d0c02928416460c4b722ae3457a11eec381c526d';
const depixAsset = '02f22f8d9c76ab41661a2729e4752e2c5d1a263012141b86ea98af5472df5189';

/// One asset's readable balance. `confirmed` is final (>= 2 blocks, Liquid finality); `pending` is < 2 confirmations
/// and is NEVER summed into it — the UI shows it as "aguardando confirmação" until it confirms.
class LiquidAsset {
  const LiquidAsset(this.confirmed, this.pending);
  final BigInt confirmed;
  final BigInt pending;
}

class LiquidTx {
  const LiquidTx({required this.asset, required this.amountSat, required this.pending, this.time});
  final String? asset; // null when the gate could not name it: shown as unknown, never guessed
  final BigInt amountSat; // signed as the gate reported it: receive positive, send negative
  final bool pending;
  final int? time; // unix seconds; null when the gate did not give one: shown as nothing, never as "690 months"
}

/// A read of the rail. [state] is 'ok', 'scanning' (the gate has not finished opening the chain's outputs —
/// CHAIN_WARMING) or 'unknown' with [why] holding the gate's own error code (NODE_STALE, CHAIN_DISABLED, ...). A state that is not
/// 'ok' has NO assets: the caller shows the state, never a number. In state 'ok', an asset the gate did not list
/// is ZERO (it only lists assets that have UTXOs); a body it cannot fully parse never reaches 'ok' at all.
/// [txs] null means the history could not be read — its own answer, not an empty history (review M2). [hiddenTxs]
/// counts the txs of a read history left out of [txs] because an output could not be opened (app delta #5).
/// State 'stale' is the one exception to "no assets": the LAST GOOD read, shown with its age ([at]) after a TRANSIENT read
/// failure ([why] holds that failure's code) — see [staleFallback]. It is a display state only: nothing that moves money reads it.
class LiquidSnapshot {
  const LiquidSnapshot(this.state, {this.assets = const {}, this.txs, this.hiddenTxs = 0, this.why, this.at});
  final String state;
  final Map<String, LiquidAsset> assets;
  final List<LiquidTx>? txs;
  final int hiddenTxs;
  final String? why;

  /// Unix seconds of the read these [assets] come from. Set on a 'stale' snapshot (the age the card shows); null elsewhere.
  final int? at;

  LiquidAsset? asset(String hex) => assets[hex];
}

/// How long the last good read may still be shown as stale. Older than this the declared state wins ('?').
const liquidStaleWindowSeconds = 24 * 3600;

/// The closed set of read failures that are the gate or the network having a bad moment (rate limit, timeout,
/// unreachable, a stale node, any 5xx) — NOT a statement about this wallet. Everything else (CHAIN_DISABLED, PROOF,
/// CHAIN_WARMING, NO_KEYS, BAD_BODY, other 4xx/3xx...) is a declared state and is never papered over with an old number.
bool isTransientLiquidWhy(String? why) {
  if (why == null) return false;
  if (why.startsWith('HTTP_5')) return true;
  return const {'RATE_LIMITED', 'GATE_TIMEOUT', 'GATE_UNREACHABLE', 'NODE_STALE', 'CHAIN_READ_TIMEOUT', 'HTTP_429', 'TIMEOUT'}.contains(why);
}

/// The snapshot to SHOW instead of [fresh], or null when [fresh] stands as it is. Pure: the home page calls it after its
/// merge logic. A 'stale' snapshot is returned only when ALL hold: [fresh] is 'unknown' with a code [transient] accepts;
/// [prev] is a good read ('ok') or one already shown stale (so the stale chains while the failures last); [prevAt] (unix
/// seconds of the last 'ok' read) is known, not in the future, and at most [liquidStaleWindowSeconds] old at [now]
/// (default: the clock). Anything else keeps the declared state — fail-closed, a number is never invented or kept past its window.
/// The assets are [prev]'s own, untouched: the age travels in [LiquidSnapshot.at] and the failure in [LiquidSnapshot.why].
LiquidSnapshot? staleFallback({
  required LiquidSnapshot fresh,
  required LiquidSnapshot? prev,
  int? prevAt,
  int? now,
  required bool Function(String? why) transient,
}) {
  if (fresh.state != 'unknown' || !transient(fresh.why)) return null;
  if (prev == null || (prev.state != 'ok' && prev.state != 'stale') || prevAt == null) return null;
  final age = (now ?? DateTime.now().millisecondsSinceEpoch ~/ 1000) - prevAt;
  if (age < 0 || age > liquidStaleWindowSeconds) return null;
  return LiquidSnapshot('stale', assets: prev.assets, txs: prev.txs, hiddenTxs: prev.hiddenTxs, why: fresh.why, at: prevAt);
}

Future<Map<String, Object?>?> _gate(String path, {Object? body, Map<String, String>? pathQuery, Map<String, String> headers = const {}, Duration? timeout, GateAbort? abort}) async {
  final http = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  abort?._attach(http);
  try {
    return await _exchange(http, path, body: body, pathQuery: pathQuery, headers: headers).timeout(timeout ?? liquidTimeout);
  } finally {
    abort?._detach(http);
    http.close(force: true);
  }
}

/// A handle to cut ONE long-held exchange short (the /chain/changes long-poll on stop): [abort] force-closes the
/// connection in flight, and an exchange attached after it is closed at once. The cut exchange answers like any
/// network failure (GATE_UNREACHABLE); whoever aborts discards that answer.
class GateAbort {
  HttpClient? _http;
  bool _aborted = false;

  bool get aborted => _aborted;

  void _attach(HttpClient http) {
    _http = http;
    if (_aborted) http.close(force: true);
  }

  void _detach(HttpClient http) {
    if (identical(_http, http)) _http = null;
  }

  void abort() {
    _aborted = true;
    _http?.close(force: true);
  }
}

Future<Map<String, Object?>?> _exchange(HttpClient http, String path, {Object? body, Map<String, String>? pathQuery, Map<String, String> headers = const {}}) async {
  final base = Uri.parse('$liquidGateUrl$path');
  final url = pathQuery == null || pathQuery.isEmpty ? base : base.replace(queryParameters: pathQuery);
  final req = body != null ? await http.postUrl(url) : await http.getUrl(url);
  // Never followed: the chain key and the proofs ride in headers and bodies built for THIS url, and a redirect (a CDN,
  // a proxy, an https→http downgrade) would carry them somewhere [liquidGateRefusal] never saw. A 3xx is
  // its own fail-closed answer, HTTP_3xx.
  req.followRedirects = false;
  headers.forEach(req.headers.set);
  if (body != null) {
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
  }
  final res = await req.close();
  final text = await res.transform(utf8.decoder).join();
  // the BODY decides, not the status alone: our gate answers its codes (NODE_STALE, UNKNOWN_ADDRESS...) WITH a body,
  // exactly like the Elements node answers its errors — the status is only the fallback.
  if (res.statusCode >= 300 && res.statusCode < 400) throw _GateStatus(res.statusCode); // whatever its body says
  if (res.statusCode != 200) {
    String? code;
    Map<String, Object?>? parsed;
    try {
      final b = jsonDecode(text);
      if (b is Map) {
        parsed = Map<String, Object?>.from(b);
        if (parsed['error'] is String) code = parsed['error'] as String;
      }
    } catch (_) {}
    throw _GateStatus(res.statusCode, code, parsed);
  }
  final decoded = jsonDecode(text);
  if (decoded is! Map) throw _GateStatus(200, 'BAD_BODY');
  return Map<String, Object?>.from(decoded);
}

class _GateStatus implements Exception {
  _GateStatus(this.status, [this.code, this.body]);
  final int status;
  final String? code;

  /// The parsed body of a non-200 answer, when the gate sent one. §3.2: the gate classifies a send IN
  /// THE BODY ("O gate decide ... pelo code no body que ele próprio emite, não pelo HTTP status"), so
  /// POST /send must be able to read it; every read path still treats a non-200 as a failed read.
  final Map<String, Object?>? body;
}

/// Null when [liquidGateUrl] may carry key material; otherwise the code that says why not. Key material (a blinder,
/// the SLIP-77 master, a chain key) leaves this process ONLY over https, or to a loopback test gate (review L3).
String? liquidGateRefusal() {
  if (liquidGateUrl.isEmpty) return 'GATE_OFF';
  final gate = Uri.parse(liquidGateUrl);
  if (gate.scheme != 'https' && gate.host != '127.0.0.1' && gate.host != 'localhost') return 'INSECURE_GATE';
  return null;
}

/// One gate exchange for the chain client (liquid_chain.dart). [code] is null only on a 200 whose body is a JSON
/// object (in [body]); otherwise it is the gate's own body code, `HTTP_<status>` when it sent none, BAD_BODY for a
/// 200 that is not an object, GATE_TIMEOUT or GATE_UNREACHABLE ([status] 0). Never throws.
Future<({int status, String? code, Map<String, Object?>? body})> liquidGateExchange(
  String path, {
  Object? body,
  Map<String, String> headers = const {},
  Map<String, String>? query,
  Duration? timeout, // the whole exchange; null = [liquidTimeout] (only the long-poll asks for more)
  GateAbort? abort,
}) async {
  try {
    final got = await _gate(path, body: body, pathQuery: query, headers: headers, timeout: timeout, abort: abort);
    if (got == null) return (status: 200, code: 'BAD_BODY', body: null);
    return (status: 200, code: null, body: got);
  } on _GateStatus catch (g) {
    return (status: g.status, code: g.code ?? 'HTTP_${g.status}', body: g.body);
  } on TimeoutException {
    return (status: 0, code: 'GATE_TIMEOUT', body: null);
  } catch (_) {
    return (status: 0, code: 'GATE_UNREACHABLE', body: null);
  }
}

/// The `assets` map of a balance answer (`{hex: {confirmed_sat, pending_sat}}`), strictly: one field that is not a
/// non-negative JSON integer makes the WHOLE map null — a half-parsed balance is a fail-closed violation (H2). An
/// empty map is a real answer: the gate only lists assets that have UTXOs.
Map<String, LiquidAsset>? parseLiquidAssets(Object? raw) {
  if (raw is! Map) return null;
  final assets = <String, LiquidAsset>{};
  for (final entry in raw.entries) {
    final v = entry.value;
    if (v is! Map) return null;
    final confirmed = _sat(v['confirmed_sat']);
    final pending = _sat(v['pending_sat']);
    if (confirmed == null || pending == null || confirmed < BigInt.zero || pending < BigInt.zero) return null;
    assets['${entry.key}'] = LiquidAsset(confirmed, pending);
  }
  return assets;
}

/// A satoshi count as the gate sends it: a JSON integer. Anything else is null — the CALLER decides whether that
/// makes the read unknown; it is never silently zero.
BigInt? _sat(Object? v) => v is int ? BigInt.from(v) : null;

/// 8 decimals, the separator of the language (comma in Portuguese and Spanish, point in English) — Liquid amounts are satoshi; the
/// places are a display concern only. A negative prints its sign and its absolute fraction (a bare `-1 % 1e8` would be Euclidean and
/// print `0,99999999`).
String liquidAmount(BigInt sat) => _liquidWithComma(sat).replaceFirst(',', decimalSeparator());

String _liquidWithComma(BigInt sat) {
  final sign = sat < BigInt.zero ? '-' : '';
  final s = sat.abs();
  return '$sign${s ~/ BigInt.from(10).pow(8)},${(s % BigInt.from(10).pow(8)).toString().padLeft(8, '0')}';
}

/// The same amount for READING (balances, history): the exact value of [liquidAmount] without the trailing zeros of the
/// fraction, and without the comma when nothing is left (`8,3`, `2500`, `0`). Never rounds: a digit that is not a zero stays.
/// Anything the user AUTHORIZES (the send sheet) keeps the full 8 places of [liquidAmount].
String liquidAmountShort(BigInt sat) {
  var s = _liquidWithComma(sat);
  while (s.endsWith('0')) {
    s = s.substring(0, s.length - 1);
  }
  s = s.endsWith(',') ? s.substring(0, s.length - 1) : s;
  // the separator of the language: "1,234" in English reads as one thousand two hundred thirty-four, so there it is "1.234"
  return s.replaceFirst(',', decimalSeparator());
}
