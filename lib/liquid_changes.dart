// The gate's coin-counter channel (same chain key and exchange as every other chain call). It is ONLY a trigger: a
// change tells the home to refresh now, it never carries a balance and never feeds a send (the send re-reads its own
// coins fresh). Fail-closed in the boring direction: whatever goes wrong, the loop is silent and the home's own timer
// (20 s) keeps reading — nothing is shown from here.
//
// TWO transports, ONE counter ([since], shared — a mode never zeroes what the other saw):
//   WebSocket (primary)  GET /api/liquid/chain/ws, one JSON object per message: {"ready":true,"counter":N} once on open,
//                        then {"changed":true,"counter":M} when the chain moves and {"changed":false,"counter":N} as a
//                        30 s heartbeat. A ready whose counter is not [since] is a change (the first ready of a fresh app
//                        is a normal refresh, like the first long-poll). Any valid message keeps the channel healthy;
//                        45 s of silence ([wsWatchdog]), a close (1011 = the gate's follower fell), an error or a message
//                        that is not what the protocol says (not JSON, no int counter, a change before ready...) ends it
//                        — never read as a change — and the long-poll takes over.
//   long-poll (fallback) GET /api/liquid/chain/changes, below. It runs while the socket is down; between two polls the
//                        loop tries the socket again, with its own short backoff ([wsBackoff]: 5 s, 15 s, 60 s, then 60 s
//                        again). When a socket reaches ready the long-poll stops and the socket is the mode again.
//
// The long-poll: the gate holds a poll up to ~55 s and answers {changed, counter}. The counter has an epoch per gate
// boot, so the FIRST poll of a fresh app (since = 0) answers changed:true once: a normal refresh, not an error.
//   changed:true      -> onChanged() at once, since = the new counter
//   changed:false     -> poll again with the SAME since (the hold ended with nothing new)
//   client timeout    -> the same: poll again with the same since
//   429, 5xx, network -> SHORT backoff ([LiquidChainClient.shortBackoff], 60-120 s), then poll again; since is kept
//   other 4xx, 3xx    -> a configuration or chain problem (401 CHAIN_KEY, a bad id...): logged, and the loop STOPS until
//                        the next start() (the home's resumed); the home's timer carries on alone
// (A failed WebSocket upgrade does not stop anything by itself: the long-poll gets the same answer WITH its code and
// decides — so a 401 CHAIN_KEY stops the loop there, never a hot loop here.)
import 'dart:async';
import 'dart:convert';
import 'dart:io' show WebSocket;
import 'dart:math' show min;

import 'package:flutter/foundation.dart' show debugPrint;

import 'liquid_balances.dart';
import 'liquid_chain.dart';

class LiquidChangesLoop {
  LiquidChangesLoop({
    required this.chain,
    required this.onChanged,
    this.onHealth,
    Duration Function()? backoff,
    this.minGap = const Duration(seconds: 2),
    this.ws = true,
    this.wsWatchdog = const Duration(seconds: 45),
    this.wsBackoff = const [Duration(seconds: 5), Duration(seconds: 15), Duration(seconds: 60)],
  })  : assert(wsBackoff.isNotEmpty),
        _backoff = backoff ?? LiquidChainClient.shortBackoff;

  final LiquidChainClient chain;

  /// A change on the chain: the caller refreshes now. Never awaited; an exception it throws is swallowed.
  final void Function() onChanged;

  /// Called when [healthy] flips while the loop runs (never from [stop]). The home re-arms its safety-net timer.
  final void Function()? onHealth;

  final Duration Function() _backoff;

  /// The least time between two polls: a gate that answered at once (a bug, a proxy) must not become a hot loop.
  final Duration minGap;

  /// False = the long-poll only (the WebSocket is never tried).
  final bool ws;

  /// No message from the socket for this long (the gate's heartbeat is 30 s, plus a margin) = a dead channel: it is
  /// closed and the long-poll takes over. Tests shorten it.
  final Duration wsWatchdog;

  /// The wait before the NEXT socket attempt after one ends or fails: the n-th consecutive failure waits element n
  /// (the last one repeats). A socket that reached ready starts the list over. Tests shorten it.
  final List<Duration> wsBackoff;

  int _since = 0;
  int _gen = 0; // bumped by every start()/stop(): an old run that wakes up sees it is no longer the current one
  bool _running = false;
  bool _healthy = false;
  GateAbort? _abort;
  Completer<void>? _wake;
  final Stopwatch _mono = Stopwatch()..start();
  Duration _wsNextAt = Duration.zero; // on [_mono]'s scale: no socket attempt before it
  int _wsFails = 0;
  void Function()? _wsEnd; // ends the socket session in flight (stop())

  /// The counter the next poll asks from (and the one the socket last saw: the two transports share it).
  int get since => _since;

  bool get running => _running;

  /// True while the channel works: the socket is ready and has not gone silent, or the last poll got a good answer
  /// from the gate (a hold the gate ended itself, or a change). A timeout, any error, a stop or a loop that has not
  /// answered yet is NOT healthy — the home then keeps its short timer.
  bool get healthy => _running && _healthy;

  /// Starts the channel (no-op while already running): the socket first, the long-poll while it is down. A stopped
  /// loop keeps its [since]: a resume does not replay what it already refreshed for — the first answer after it says
  /// whether anything moved meanwhile.
  void start() {
    if (_running) return;
    _running = true;
    _healthy = false;
    _wsNextAt = Duration.zero; // a fresh start tries the socket at once
    _wsFails = 0;
    final gen = ++_gen;
    unawaited(_run(gen));
  }

  /// Stops the loop and cuts the connection in flight (the socket AND the long-poll); whatever that poll, that socket
  /// or a pending backoff would have said is discarded.
  void stop() {
    _gen++;
    _running = false;
    _healthy = false; // silently: the caller is stopping everything
    _abort?.abort();
    _abort = null;
    final end = _wsEnd;
    _wsEnd = null;
    end?.call();
    final w = _wake;
    if (w != null && !w.isCompleted) w.complete();
  }

  void _setHealthy(bool v) {
    if (_healthy == v) return;
    _healthy = v;
    try {
      onHealth?.call();
    } catch (_) {}
  }

  void _fire() {
    try {
      onChanged();
    } catch (_) {}
  }

  Future<void> _sleep(Duration d) {
    final c = _wake = Completer<void>();
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future.whenComplete(t.cancel);
  }

  /// A status the loop must not retry on its own: 3xx and every 4xx but 429 (401 CHAIN_KEY, 404, a validation error).
  static bool _fatal(ChainChanges r) => r.status >= 300 && r.status < 500 && r.status != 429;

  /// One socket session: connect, wait for the gate's ready, then trigger on its messages until it ends (a close, an
  /// error, silence past [wsWatchdog], a message the protocol does not allow, or [stop]). Returns true when it reached
  /// ready. Whatever ends it, the caller falls to the long-poll; the socket is closed here. NEVER throws.
  Future<bool> _wsSession(int gen) async {
    final o = await chain.openChangesSocket();
    final sock = o.socket;
    if (sock == null) {
      debugPrint('liquid changes ws: no socket (${o.code})');
      return false;
    }
    if (_gen != gen) {
      _closeQuietly(sock); // stopped while connecting
      return false;
    }
    final done = Completer<void>();
    Timer? dog;
    var ready = false;
    void end(String why) {
      if (done.isCompleted) return;
      debugPrint('liquid changes ws: ended ($why)');
      done.complete();
    }

    void arm() {
      dog?.cancel();
      dog = Timer(wsWatchdog, () => end('silent for ${wsWatchdog.inMilliseconds} ms'));
    }

    _wsEnd = () => end('stopped');
    arm(); // the watchdog covers the wait for ready too
    sock.listen((data) {
      if (done.isCompleted || _gen != gen) return;
      final m = _parseWsMessage(data);
      if (m == null) {
        end('malformed message');
        return;
      }
      if (!ready) {
        if (!m.ready) {
          end('a message before ready');
          return;
        }
        ready = true;
        _wsFails = 0;
        _setHealthy(true);
        if (m.counter != _since) {
          _since = m.counter;
          _fire();
        }
      } else if (m.ready) {
        end('a second ready');
        return;
      } else {
        _setHealthy(true);
        if (m.changed) {
          _since = m.counter;
          _fire();
        }
      }
      arm();
    }, onError: (Object _) => end('error'), onDone: () => end('closed ${sock.closeCode}'), cancelOnError: true);
    await done.future;
    dog?.cancel();
    if (_gen == gen) {
      _wsEnd = null;
      if (ready) _setHealthy(false); // the channel is gone; the long-poll says whether the gate still answers
    }
    _closeQuietly(sock);
    return ready;
  }

  static void _closeQuietly(WebSocket s) {
    try {
      unawaited(s.close().catchError((_) {}));
    } catch (_) {}
  }

  /// One socket message, strictly: a JSON object with an int counter >= 0 and EITHER `ready: true` OR `changed: bool`.
  /// Null for anything else (binary, not JSON, a missing or non-int counter, a ready that is not true...).
  static ({bool ready, bool changed, int counter})? _parseWsMessage(Object? data) {
    if (data is! String) return null;
    try {
      final b = jsonDecode(data);
      if (b is! Map) return null;
      final counter = b['counter'];
      if (counter is! int || counter < 0) return null;
      if (b.containsKey('ready')) return b['ready'] == true ? (ready: true, changed: false, counter: counter) : null;
      final changed = b['changed'];
      if (changed is! bool) return null;
      return (ready: false, changed: changed, counter: counter);
    } catch (_) {
      return null;
    }
  }

  Future<void> _run(int gen) async {
    while (_gen == gen) {
      if (ws && _mono.elapsed >= _wsNextAt) {
        final reached = await _wsSession(gen);
        if (_gen != gen) return;
        _wsNextAt = _mono.elapsed + wsBackoff[min(_wsFails, wsBackoff.length - 1)];
        if (!reached) _wsFails++; // a socket that reached ready reset the count itself: the next try is the short one
        // falls to ONE long-poll pass: the fallback's turn, after which the socket is tried again once its backoff ends
      }
      final abort = _abort = GateAbort();
      final clock = Stopwatch()..start();
      final r = await chain.changes(_since, abort: abort);
      if (_gen != gen) return; // stopped (or restarted) while the poll was held: its answer is not ours to use
      if (r.code == null) {
        _setHealthy(true);
        if (r.changed) {
          _since = r.counter;
          _fire();
        }
        final left = minGap - clock.elapsed;
        if (left > Duration.zero) await _sleep(left);
        continue;
      }
      _setHealthy(false);
      if (r.code == 'CHANGES_TIMEOUT') continue; // the hold never answered: reopen it with the same since (70 s apart)
      if (_fatal(r)) {
        debugPrint('liquid changes: stopped on ${r.status} ${r.code}');
        if (_gen == gen) _running = false; // a later start() (the home's resumed) tries again
        return;
      }
      await _sleep(_backoff()); // 429, 5xx, BAD_BODY, an unusable chain, the network: since is kept
    }
  }
}
