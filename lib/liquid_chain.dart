// The wallet's Liquid CHAIN on our own gate (wallet-api /api/liquid/chain/*): the app registers its own account
// (m/84'/1776'/0' xpub + SLIP-0077 master) and reads the balance and the history of the whole chain. Owner decisions
// (gate spec /chain/register, 12/2026): registration is open to any holder of the key material — proven twice: the
// find proof (the mbk) and an ECDSA signature by the account's PRIVATE key (anti-squatting, gate 07/12) — and the gate
// receives the mbk and unblinds for us (same as for shops).
// ONE receive address per wallet, DERIVED HERE (app delta #5): m/84'/1776'/0'/0/0, the only key the send path holds —
// for a `w_` chain and a shop chain alike. The app never asks the gate for an address (/chain/next is the PDV's):
// /chain/find also matches shop chains, whose allocations start at index >= 1, so an allocated address would be
// money the send path cannot spend. The balance is the whole chain's window (/chain/balance); the send spends
// index 0 only (liquid_send_policy.dart parseChainCoins). ONE path (app delta #4): the card's history is
// /chain/history and the send path's coins, fees, probes and broadcasts go with the same chain key ([keyed],
// liquid_send_gate.dart) — the node's /watch + token pair is gone from the app (the gate refuses `w_` chains there).
//
// Key material leaves this process ONLY over https (or to a loopback test gate) and ONLY in a body or a header,
// never in a URL: the mbk travels once, in the /chain/register body; every later call carries the derived chain key
// in `x-liquid-chain-key`. Fail-closed: a refused proof, a 503, a body we cannot read — each is a declared state,
// never a zero.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, WebSocket;
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' show SHA256Digest, SHA1Digest;

import 'liquid_balances.dart';
import 'wallet_seed.dart';

/// The chain's key material from the BIP-39 seed: (xpub of m/84'/1776'/0', SLIP-0077 master in lowercase hex).
(String, String) liquidChainMaterial(Uint8List seed) => (liquidAccountXpub(seed), slip77MasterHex(seed));

/// sha256(xpub string || mbk bytes) in lowercase hex: the gate's `LiquidChain::fingerprint`, which names ONE
/// (xpub, mbk) pair. The register signature is over it, so a signature cannot be replayed under another mbk.
String chainFingerprint(String xpub, String mbkHex) {
  final mbk = [for (var i = 0; i < mbkHex.length; i += 2) int.parse(mbkHex.substring(i, i + 2), radix: 16)];
  return _hexOf(SHA256Digest().process(Uint8List.fromList([...utf8.encode(xpub), ...mbk])));
}

/// /chain/register's `sig`: the account key's signature over sha256("pagcoin-liquid-chain-register-v1\n" ||
/// fingerprint) (the gate's `register_digest`). Deterministic, so it is made ONCE per run while the seed is in
/// memory and the client keeps only the signature — it authorizes nothing but registering this exact pair.
String chainRegisterSig(Uint8List seed, String xpub, String mbkHex) {
  final digest = SHA256Digest().process(Uint8List.fromList(utf8.encode('pagcoin-liquid-chain-register-v1\n${chainFingerprint(xpub, mbkHex)}')));
  return liquidAccountSignDerHex(seed, digest);
}

String _hexOf(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
String _sha256Hex(String s) => _hexOf(SHA256Digest().process(Uint8List.fromList(utf8.encode(s))));

/// sha256("pagcoin-liquid-chain-find-v1\n" || key_material_hex || "\n" || mbk_hex): proves the seed without naming
/// a chain id (the gate's `liquid_chain::find_proof`).
String chainFindProof(String keyMaterialHex, String mbkHex) => _sha256Hex('pagcoin-liquid-chain-find-v1\n$keyMaterialHex\n$mbkHex');

/// sha256("pagcoin-liquid-chain-v2\n" || chain_id || "\n" || key_material_hex || "\n" || mbk_hex): the
/// `x-liquid-chain-key` of /chain/balance, /chain/history and the send routes (the gate's `liquid_chain::chain_key`).
String chainKey(String chainId, String keyMaterialHex, String mbkHex) => _sha256Hex('pagcoin-liquid-chain-v2\n$chainId\n$keyMaterialHex\n$mbkHex');

final _validId = RegExp(r'^[a-z0-9_-]{1,64}$');

/// What [LiquidChainClient.ensureChain] found. [why] null = usable. [active] false = the gate holds the chain but
/// records it as NOT watched: [why] is then CHAIN_DISABLED, a declared state (never read around it).
typedef ChainState = ({String? chainId, bool active, String? why});


/// The card's history as [parseChainHistory] reads it: the drawable rows, and how many txs were left out because an
/// output of theirs could not be opened ([hidden] — the card says how many, never a silent gap).
typedef ChainHistory = ({List<LiquidTx> txs, int hidden});

/// One /chain/changes answer ([LiquidChainClient.changes]): [counter] is the gate's coin counter ([since] itself when
/// there is no answer), [changed] whether it moved past `since`. [code] null = a good 200.
typedef ChainChanges = ({int status, String? code, bool changed, int counter});

class LiquidChainClient {
  LiquidChainClient({required this.xpub, required String mbkHex, required String registerSig})
      : _mbk = mbkHex,
        _sig = registerSig,
        _material = xpubKeyMaterialHex(xpub);

  /// The account xpub (public: it can see the scripts, never spend).
  final String xpub;

  /// The SLIP-0077 master in hex: in memory for the run, like the blinder; sent once in /chain/register, never stored.
  final String _mbk;
  final String _material;

  /// [chainRegisterSig]: proof of the xpub's private key, sent only in the /chain/register body.
  final String _sig;

  /// The usable chain id of this run, once found or registered.
  String? _chainId;
  Future<ChainState>? _inFlight;

  /// The /chain/register answers that are held LONG (30 min ± 10): the gate's register budget, a full chains file,
  /// its register rate limit, a refused proof. Only a REGISTER answer starts this hold (app delta #5): the same code
  /// from any other route is a short hold at most.
  static const backoffCodes = {'REG_BUDGET', 'CHAINS_FULL', 'RATE_LIMITED', 'PROOF'};

  /// Time for the holds, on TWO clocks: the elapsed time of one process-wide [Stopwatch] (monotonic) and the wall clock.
  /// Each alone is wrong: a device clock set back would stretch a wall-only hold by however far it went back, and on
  /// Android the Stopwatch does not count suspend, so a monotonic-only hold begun before the lock would resume where
  /// it stopped and keep the rail shut long after it should end. A hold ends when EITHER clock has advanced its
  /// duration (a wall clock that went back counts as zero): set-back and sleep cannot stretch one, and set-forward only
  /// shortens a client-side pause the gate enforces on its own anyway. Tests move both and pin the jitter.
  static Duration Function() elapsed = monotonic;
  static DateTime Function() wallNow = DateTime.now;
  static final Stopwatch _since = Stopwatch()..start();
  static Duration monotonic() => _since.elapsed;
  static Random backoffRandom = Random();

  /// The long hold of a /chain/register refusal in [backoffCodes]: 20–40 min, jittered so a fleet of wallets does
  /// not come back on the same tick.
  static Duration backoffFor(String code) => Duration(seconds: 1200 + backoffRandom.nextInt(1201));

  /// The short hold (60–120 s, jittered) after a 429 or a network failure on find/balance/history: the gate's read
  /// bucket refills in a minute, and a rail held for half an hour by one busy minute is a rail that looks dead.
  static Duration shortBackoff() => Duration(seconds: 60 + backoffRandom.nextInt(61));

  /// A 429 (any code) or a gate we could not reach: worth a short pause, never the long one.
  static bool _shortHeld(({int status, String? code, Map<String, Object?>? body}) r) =>
      r.status == 429 || r.code == 'GATE_TIMEOUT' || r.code == 'GATE_UNREACHABLE';

  String? _heldWhy;
  Duration? _heldFor;
  Duration? _heldAtMono; // on [elapsed]'s scale
  DateTime? _heldAtWall; // on [wallNow]'s scale

  void _hold(String why, Duration d) {
    _heldWhy = why;
    _heldFor = d;
    _heldAtMono = elapsed();
    _heldAtWall = wallNow();
  }

  /// The code still being held, or null (the hold is cleared once it ends). While held nothing is sent.
  String? _held() {
    final why = _heldWhy;
    if (why == null) return null;
    final mono = elapsed() - _heldAtMono!;
    final wallRaw = wallNow().difference(_heldAtWall!);
    final wall = wallRaw.isNegative ? Duration.zero : wallRaw;
    if (mono < _heldFor! && wall < _heldFor!) return why;
    _heldWhy = null;
    _heldFor = null;
    _heldAtMono = null;
    _heldAtWall = null;
    return null;
  }

  void _forget() => _chainId = null;

  /// find(proof); a 404 NO_CHAIN registers it. Concurrent callers (the home's balance and history reads) share one
  /// exchange. A usable id is kept for the run; every failure is asked again on the next call (after its hold).
  Future<ChainState> ensureChain() {
    final id = _chainId;
    if (id != null) return Future.value((chainId: id, active: true, why: null));
    return _inFlight ??= _ensure().whenComplete(() => _inFlight = null);
  }

  Future<ChainState> _ensure() async {
    ChainState fail(String why) => (chainId: null, active: false, why: why);

    final held = _held();
    if (held != null) return fail(held); // no POST
    final refused = liquidGateRefusal();
    if (refused != null) return fail(refused);
    final proof = chainFindProof(_material, _mbk);
    final found = await liquidGateExchange('/chain/find', body: {'proof': proof});
    String id;
    bool active;
    if (found.code == null) {
      // the gate answers {chain_id, active} (delta #2, 07/12): a missing or non-bool `active` is a body we cannot
      // read, never a guessed "active"
      final got = found.body!['chain_id'];
      final act = found.body!['active'];
      if (got is! String || !_validId.hasMatch(got) || act is! bool) return fail('BAD_BODY');
      id = got;
      active = act;
    } else if (found.status == 404 && found.code == 'NO_CHAIN') {
      // only the gate's OWN "not registered" registers: a bare 404 is the route or the deploy, never "register now"
      final reg = await liquidGateExchange('/chain/register', body: {'xpub': xpub, 'mbk': _mbk, 'proof': proof, 'sig': _sig});
      if (reg.code != null) {
        // PROOF, RATE_LIMITED, CHAINS_FULL, ELECTRUM_DISABLED, STATE...
        if (backoffCodes.contains(reg.code)) {
          _hold(reg.code!, backoffFor(reg.code!));
        } else if (_shortHeld(reg)) {
          _hold(reg.code!, shortBackoff());
        }
        return fail(reg.code!);
      }
      final got = reg.body!['chain_id'];
      final act = reg.body!['active'];
      if (got is! String || !_validId.hasMatch(got) || act is! bool || reg.body!['known'] is! bool) return fail('BAD_BODY');
      id = got;
      active = act;
    } else {
      if (_shortHeld(found)) _hold(found.code!, shortBackoff()); // a busy find is a minute's pause, never half an hour
      return fail(found.code!);
    }
    if (!active) return (chainId: id, active: false, why: 'CHAIN_DISABLED');
    _chainId = id;
    return (chainId: id, active: true, why: null);
  }

  /// A 401 CHAIN_KEY or 404 UNKNOWN_CHAIN on a keyed call: the chains file moved under us (id renamed, entry
  /// dropped). Worth ONE fresh find; a second one is the answer.
  static bool _stale(({int status, String? code, Map<String, Object?>? body}) r) =>
      (r.status == 401 && r.code == 'CHAIN_KEY') || (r.status == 404 && r.code == 'UNKNOWN_CHAIN');

  /// The card's history: GET /chain/history?chain_id= with the chain key (app delta #4 — one path, no /watch, no
  /// token). The gate lists the txs that touch the chain's window, newest first, with what each one `received` and
  /// `sent` opened with the blinder ([parseChainHistory]). Asked only while the chain itself is usable (a
  /// CHAIN_DISABLED chain shows no rows). Null = unavailable — the card says so, never an empty list. NEVER throws.
  Future<ChainHistory?> history() async {
    try {
      final r = await _chainRead('/chain/history');
      final b = r.body;
      return b == null ? null : parseChainHistory(b);
    } catch (_) {
      return null;
    }
  }

  /// How long the history may hold the home's Liquid read: past it the card keeps the balance and says the history
  /// is unavailable — a slow history never costs the balance (the home bounds the whole read at 30 s). Tests
  /// shorten it.
  static Duration historyTimeout = const Duration(seconds: 25);

  /// The card's read: the chain balance ([chainBalance]) and, when [withHistory], the chain's history attached. The
  /// home asks the history only on some refreshes (it does not spend the gate's read bucket every 20 s); without it
  /// [LiquidSnapshot.txs] is null and the caller keeps the rows it has. A failed or slow history leaves `txs` null.
  /// NEVER throws.
  Future<LiquidSnapshot> read({bool withHistory = true}) async {
    final histF = withHistory ? history().timeout(historyTimeout, onTimeout: () => null) : Future<ChainHistory?>.value(null);
    final bal = await chainBalance();
    if (bal.state != 'ok') return bal; // the history is not drawn without a balance: no reason to wait for it
    final h = await histF;
    return LiquidSnapshot('ok', assets: bal.assets, txs: h?.txs, hiddenTxs: h?.hidden ?? 0);
  }

  /// GET /chain/balance?chain_id= with the chain key in the header: the whole chain's balance, as the same snapshot
  /// the card has always drawn. CHAIN_WARMING (the gate is still opening outputs) is `scanning`; CHAIN_MOVING (the
  /// chain moved mid-read) is asked once more; every other failure is `unknown` with its code. NEVER throws.
  /// History: the balance has none, so [LiquidSnapshot.txs] is null here — [read] attaches [history].
  Future<LiquidSnapshot> chainBalance() async {
    try {
      final r = await _chainRead('/chain/balance');
      if (r.warming) return const LiquidSnapshot('scanning');
      final b = r.body;
      if (b == null) return LiquidSnapshot('unknown', why: r.why);
      final assets = parseLiquidAssets(b['assets']);
      if (assets == null) return const LiquidSnapshot('unknown', why: 'BAD_BODY');
      return LiquidSnapshot('ok', assets: assets);
    } catch (_) {
      return const LiquidSnapshot('unknown', why: 'BAD_BODY');
    }
  }

  /// The send path's coins: the `/chain/balance` body itself (its `coins`, parsed by the send policy — index 0 only).
  /// Null = no coin list this time (warming, moving twice, a code, a body for another chain): the caller must not
  /// select, must not terminalise on it and must not read it as "no coins". NEVER throws.
  Future<Map<String, Object?>?> coinsBody() async {
    try {
      return (await _chainRead('/chain/balance')).body;
    } catch (_) {
      return null;
    }
  }

  /// One keyed chain READ (GET [path]?chain_id= with the chain key in the header), with the rules every chain read
  /// shares: a stale key re-finds ONCE, CHAIN_MOVING is asked once more, CHAIN_WARMING is [warming], a 429 or an
  /// unreachable gate holds every read SHORT (nothing is sent until it ends). [body] is set only for a `state: ok`
  /// answer about THIS chain id; otherwise [why] names the failure.
  Future<({Map<String, Object?>? body, String? why, bool warming})> _chainRead(String path) async {
    var staleRetried = false;
    var movingRetried = false;
    while (true) {
      final held = _held();
      if (held != null) return (body: null, why: held, warming: false);
      final c = await ensureChain();
      if (c.why != null) return (body: null, why: c.why, warming: false);
      final refused = liquidGateRefusal(); // the chain key leaves only over https, even with a chain id held
      if (refused != null) return (body: null, why: refused, warming: false);
      final id = c.chainId!;
      final r = await liquidGateExchange(path, query: {'chain_id': id}, headers: {'x-liquid-chain-key': chainKey(id, _material, _mbk)});
      if (_stale(r) && !staleRetried) {
        staleRetried = true;
        _forget();
        continue;
      }
      if (r.code == 'CHAIN_WARMING') return (body: null, why: 'CHAIN_WARMING', warming: true);
      if (r.code == 'CHAIN_MOVING' && !movingRetried) {
        movingRetried = true;
        continue;
      }
      if (r.code != null) {
        if (_shortHeld(r)) _hold(r.code!, shortBackoff());
        return (body: null, why: r.code, warming: false);
      }
      final b = r.body!;
      if (b['state'] != 'ok') return (body: null, why: '${b['error'] ?? b['state'] ?? '?'}', warming: false);
      if (b['chain_id'] != id) return (body: null, why: 'BAD_BODY', warming: false);
      return (body: b, why: null, warming: false);
    }
  }

  /// How long the client waits on one /chain/changes hold: the gate holds up to 55 s, so 70 s is a hold that never
  /// answered. Tests shorten it.
  static Duration changesTimeout = const Duration(seconds: 70);

  /// ONE long-poll of GET /chain/changes?chain_id=&since= with the chain key ([LiquidChangesLoop] is the caller). It
  /// starts NO hold of its own (a busy changes channel must not shut the balance reads) and never re-finds more than
  /// once on a stale key. [code] null = a 200 `{changed: bool, counter: int}` read strictly; otherwise [status] and
  /// the gate's code (status 0 = nothing came back: GATE_TIMEOUT is the client giving up on a hold, anything else a
  /// chain that is not usable or a network failure). NEVER throws.
  Future<ChainChanges> changes(int since, {GateAbort? abort}) async {
    ChainChanges fail(int status, String code) => (status: status, code: code, changed: false, counter: since);
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final c = await ensureChain();
        if (c.why != null) return fail(0, c.why!);
        final refused = liquidGateRefusal();
        if (refused != null) return fail(0, refused);
        final id = c.chainId!;
        final r = await liquidGateExchange('/chain/changes',
            query: {'chain_id': id, 'since': '$since'}, headers: {'x-liquid-chain-key': chainKey(id, _material, _mbk)}, timeout: changesTimeout, abort: abort);
        if (_stale(r) && attempt == 0) {
          _forget();
          continue;
        }
        // the hold itself never answered in time: its own code, so a slow FIND (also GATE_TIMEOUT) is not read as one
        if (r.code == 'GATE_TIMEOUT') return fail(0, 'CHANGES_TIMEOUT');
        if (r.code != null) return fail(r.status, r.code!);
        final changed = r.body!['changed'], counter = r.body!['counter'];
        if (changed is! bool || counter is! int || counter < 0) return fail(200, 'BAD_BODY');
        return (status: 200, code: null, changed: changed, counter: counter);
      }
      return fail(401, 'CHAIN_KEY');
    } catch (_) {
      return fail(0, 'GATE');
    }
  }

  /// How long the client waits for the WebSocket upgrade of [openChangesSocket] (connect + handshake). Tests shorten it.
  static Duration wsConnectTimeout = const Duration(seconds: 10);

  /// RFC6455's handshake GUID: the accept the gate must echo is base64(sha1(Sec-WebSocket-Key + GUID)).
  static const _wsGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

  static String wsAccept(String nonce) => base64.encode(SHA1Digest().process(utf8.encode(nonce + _wsGuid)));

  /// Opens GET /chain/ws?chain_id= (the push twin of [changes]: same chain key header, same gate ceilings). [socket] is
  /// the upgraded connection — the CALLER owns it and must close it; the gate's first message is `{"ready":true,
  /// "counter":N}` (read by [LiquidChangesLoop]). Null [socket] = no channel this time, [code] says why: a chain that
  /// is not usable or a gate that may not carry the key (nothing is sent), GATE_TIMEOUT, or GATE_UNREACHABLE for
  /// everything else — a 3xx (NEVER followed), a pre-upgrade 401/429/503, or a 101 that is not the gate's; the
  /// long-poll the caller falls back to gets the same refusals WITH their codes and decides what is fatal.
  ///
  /// The handshake is manual ON PURPOSE: dart:io's WebSocket.connect follows 3xx and re-sends every header except a
  /// fixed sensitive list — which does NOT include `x-liquid-chain-key` — to the redirect target, cross-origin and
  /// possibly https→http. The chain key is the bearer credential of /send, /tx and /fees: it reaches the vetted gate
  /// or nowhere (review HIGH of 12-19). A 101 whose Sec-WebSocket-Accept is not [wsAccept] never becomes a socket.
  /// Never re-finds on a stale key for the same reason. NEVER throws.
  Future<({WebSocket? socket, String? code})> openChangesSocket() async {
    try {
      final c = await ensureChain();
      if (c.why != null) return (socket: null, code: c.why);
      final refused = liquidGateRefusal(); // the chain key leaves only over https (wss) or to a loopback test gate
      if (refused != null) return (socket: null, code: refused);
      final id = c.chainId!;
      final uri = liquidWsUri(liquidGateUrl, id);
      if (uri == null) return (socket: null, code: 'BAD_GATE_URL');
      final http = HttpClient()..connectionTimeout = const Duration(seconds: 5);
      try {
        final rnd = Random.secure();
        final nonce = base64.encode(List<int>.generate(16, (_) => rnd.nextInt(256)));
        // openUrl speaks http/https only: the ws/wss scheme of [liquidWsUri] is swapped back for the request
        // (the socket is detached from any scheme below — fromUpgradedSocket takes the raw connection). The timeout
        // also bounds DNS: a stalled resolver must not hold the session past wsConnectTimeout (review F5).
        final req = await http.openUrl('GET', uri.replace(scheme: uri.scheme == 'wss' ? 'https' : 'http')).timeout(wsConnectTimeout);
        req.followRedirects = false; // a redirect never sees the key: a 3xx is just a non-101 refusal
        req.headers.set('x-liquid-chain-key', chainKey(id, _material, _mbk));
        req.headers.set('Connection', 'Upgrade');
        req.headers.set('Upgrade', 'websocket');
        req.headers.set('Sec-WebSocket-Version', '13');
        req.headers.set('Sec-WebSocket-Key', nonce);
        final res = await req.close().timeout(wsConnectTimeout);
        // the full 101 guard (review F4): the status, the accept of OUR nonce, and the handshake headers themselves —
        // a 101 that is not a real protocol upgrade never becomes a socket
        if (res.statusCode != 101 ||
            res.headers.value('sec-websocket-accept') != wsAccept(nonce) ||
            res.headers.value('upgrade')?.toLowerCase() != 'websocket' ||
            !(res.headers.value('connection')?.toLowerCase().contains('upgrade') ?? false)) {
          http.close(force: true); // the body (if any) is abandoned with the connection
          return (socket: null, code: 'GATE_UNREACHABLE');
        }
        final raw = await res.detachSocket();
        final ws = WebSocket.fromUpgradedSocket(raw, serverSide: false);
        http.close(); // the upgraded socket is detached from the client: this only retires the client itself
        return (socket: ws, code: null);
      } on TimeoutException {
        // the upgrade may still land after we gave up: the force-close takes that connection with it, no orphan socket
        http.close(force: true);
        return (socket: null, code: 'GATE_TIMEOUT');
      } catch (_) {
        http.close(force: true);
        return (socket: null, code: 'GATE_UNREACHABLE');
      }
    } catch (_) {
      return (socket: null, code: 'GATE');
    }
  }

  /// One keyed SEND-path exchange (/send, /tx, /fees — app delta #4: the chain key replaces the /watch token). The
  /// gate finds the chain by the address (it must be inside this chain's window) and checks the key against it. A
  /// stale key re-finds ONCE and repeats the call — for /send that re-POSTs the SAME hex, which the gate answers
  /// `delivered` if it already has it, so it cannot double-pay. A chain that is not usable answers status 0 with its
  /// code, nothing sent. A hold stops these only while no chain id is known (through [ensureChain]); their own
  /// answers start none. NEVER throws.
  Future<({int status, String? code, Map<String, Object?>? body})> keyed(String path, {Map<String, String>? query, Object? body}) async {
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final c = await ensureChain();
        if (c.why != null) return (status: 0, code: c.why, body: null);
        final refused = liquidGateRefusal();
        if (refused != null) return (status: 0, code: refused, body: null);
        final id = c.chainId!;
        final r = await liquidGateExchange(path, query: query, body: body, headers: {'x-liquid-chain-key': chainKey(id, _material, _mbk)});
        if (_stale(r) && attempt == 0) {
          _forget();
          continue;
        }
        return r;
      }
      return (status: 401, code: 'CHAIN_KEY', body: null);
    } catch (_) {
      return (status: 0, code: 'GATE', body: null);
    }
  }
}

/// The WebSocket URL of the gate's /chain/ws for [chainId]: [gateUrl] (http(s)://host/api/liquid) with the scheme
/// swapped http→ws, https→wss. Null for any other scheme (or a URL that does not parse): no channel, never a guess. The
/// key is NOT in it (it rides in a header); whether this gate may carry it is [liquidGateRefusal]'s call.
Uri? liquidWsUri(String gateUrl, String chainId) {
  final String swapped;
  if (gateUrl.startsWith('https://')) {
    swapped = 'wss://${gateUrl.substring('https://'.length)}';
  } else if (gateUrl.startsWith('http://')) {
    swapped = 'ws://${gateUrl.substring('http://'.length)}';
  } else {
    return null;
  }
  try {
    final base = swapped.endsWith('/') ? swapped.substring(0, swapped.length - 1) : swapped;
    return Uri.parse('$base/chain/ws').replace(queryParameters: {'chain_id': chainId});
  } catch (_) {
    return null;
  }
}

/// The `/chain/history` body as the card's rows, strictly: `{state: ok, chain_id, txs: [{txid, height,
/// confirmations, unopened, received: [{asset, value_sat}], sent: [...]}]}`. One row per asset a tx moved, signed by
/// its net for this wallet (received − sent: a send shows what left, fee included; a receive what came in); a tx
/// whose net is zero for every asset draws nothing. Pending = under 2 confirmations (Liquid finality). The gate gives
/// each row's block time best-effort (`time`, unix seconds; absent when the header did not come back): shown when
/// there, nothing when there is not — never a fake time.
/// A tx with `unopened` > 0 (an output of ours nobody here could open — a dust blinded to a third party's key, seen on
/// the public DePix address 11-25) draws NO row — its amount would be wrong — and is counted in [ChainHistory.hidden]
/// for the card to say so. It never voids the rest (app delta #5); the top-level `unopened_outputs` is not read.
/// Null — "unavailable" — for anything else we cannot fully read: a partial history is a lie (M3).
ChainHistory? parseChainHistory(Map<String, Object?> body) {
  if (body['state'] != 'ok') return null;
  final rows = body['txs'];
  if (rows is! List) return null;
  final hex64 = RegExp(r'^[0-9a-f]{64}$');
  final out = <LiquidTx>[];
  var hidden = 0;
  for (final t in rows) {
    if (t is! Map) return null;
    final txid = t['txid'], height = t['height'], conf = t['confirmations'], received = t['received'], sent = t['sent'];
    final unopened = t['unopened'];
    if (txid is! String || !hex64.hasMatch(txid) || conf is! int || (height != null && height is! int)) return null;
    if (unopened is! int || unopened < 0 || received is! List || sent is! List) return null;
    final time = t['time']; // best-effort from the gate: unix seconds, or absent when the block header did not come back
    if (time != null && time is! int) return null;
    final net = <String, BigInt>{}; // insertion order: the order the gate listed the assets in
    for (final (side, sign) in [(received, BigInt.one), (sent, -BigInt.one)]) {
      for (final e in side) {
        if (e is! Map) return null;
        final asset = e['asset'], value = e['value_sat'];
        if (asset is! String || !hex64.hasMatch(asset) || value is! int || value < 0) return null;
        net[asset] = (net[asset] ?? BigInt.zero) + sign * BigInt.from(value);
      }
    }
    if (unopened > 0) {
      hidden++; // read strictly like the rest, never drawn
      continue;
    }
    for (final e in net.entries) {
      if (e.value == BigInt.zero) continue;
      out.add(LiquidTx(asset: e.key, amountSat: e.value, pending: conf < 2, time: time as int?));
    }
  }
  return (txs: out, hidden: hidden);
}
