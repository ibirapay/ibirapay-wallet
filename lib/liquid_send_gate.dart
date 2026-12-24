// The sending half of the gate contract (docs/LIQUID-SEND.md §3): the coins, /fees, /tx and /send, read and
// written through OUR OWN gate on the wallet's CHAIN (app delta #4 — one path): the coins are the index-0 rows of
// /chain/balance, and /fees, /tx and /send carry the chain key in `x-liquid-chain-key` (LiquidChainClient.keyed)
// where the node's /watch token used to be. No blinder ever leaves the app for a send any more: the gate opens the
// outputs with the SLIP-77 master the chain registered. A 401 CHAIN_KEY means the chains file moved under us —
// re-find, retry once, never give up on a send (spec §3.3).
//
// The rules here come straight from §3.3 and are not re-invented anywhere else in the app:
//  * a /tx answer is one of THREE things per variant (R7-MAJOR): HIT (confirmations >= 0), NEGATIVE (the
//    gate's own not-found code in the body, or confirmations < 0), or BLOCKED (anything else — a 404 from
//    the route/Cloudflare/deploy is infra, NOT a negative: F4=qtp#4; 5xx/timeout are unknown).
//  * NEGATIVE only COUNTS for a terminal decision together with a successful coins read in the same step
//    (§3.3, last bullet) — the caller pairs them; this file only classifies.
//  * /send classifies nothing in the app: the gate already did (§3.2). We read its {status,...} strictly;
//    a status outside the four known ones is unknown, never a guess.
import 'liquid_chain.dart' show LiquidChainClient;
import 'liquid_send_policy.dart' show LiquidUtxo, parseChainCoins;

/// The send path's gate: the chain client (it holds the chain key) + the script this app signs for (index 0's).
class LiquidSendGate {
  LiquidSendGate({required this.chain, required this.ownScriptPubKey});

  final LiquidChainClient chain;
  final String ownScriptPubKey;

  /// The coins the selector may see: the index-0 rows of ONE /chain/balance read ([parseChainCoins]). null means
  /// the read is NOT ok (warming, an error, a bad body): the caller must not select, must not terminalise on it,
  /// and must not treat it as "no coins".
  Future<List<LiquidUtxo>?> coins() async {
    final body = await chain.coinsBody();
    return body == null ? null : parseChainCoins(body, ownScriptPubKey: ownScriptPubKey);
  }

  /// A /fees answer. [rate] null with ok=true is the LEGAL empty-mempool answer (§3.4:
  /// feerate null + errors ["Insufficient data..."]) — policy falls to the floor, it is not an outage.
  /// ok=false (5xx/timeout/bad body) is the outage, and §4's clamp/floor still applies to the caller —
  /// the spec is explicit that a 502 here must never block sending.
  Future<({bool ok, BigInt? rate})> fees({required String address, int confTarget = 2}) async {
    final r = await chain.keyed('/fees', query: {'address': address, 'conf': '$confTarget'});
    final body = r.body;
    if (r.code != null || body == null) return (ok: false, rate: null);
    final rate = body['feerate_sat_per_kvB'];
    if (rate == null) return (ok: true, rate: null); // the explicit null: no feerate, said so
    if (rate is! int || rate < 0) return (ok: false, rate: null); // a half-parsed number is an outage, never a guess
    return (ok: true, rate: BigInt.from(rate));
  }

  /// GET /tx?address=&txid= — one variant's fate. The gate answers only {confirmations, blockheight}: no
  /// values, never (the shared watch wallet must not become a value oracle, §3.3).
  Future<TxProbe> probe({required String address, required String txid}) async {
    final r = await chain.keyed('/tx', query: {'address': address, 'txid': txid});
    // a code is the gate's OWN body code when it answered one — the only "not found" the machine may count;
    // everything else (HTTP_404 from a bare 404, a chain that is not usable, timeouts) is infra: blocked.
    if (r.code != null) return TxProbe.ofBody(null, status: 0, code: r.code);
    return TxProbe.ofBody(r.body, status: 200);
  }

  /// POST /send {address, hex} with the chain key; a stale key re-finds and re-POSTs once — the hex is the same one
  /// already written, and a known hex answers delivered, so the retry cannot double-pay. The gate still demands the
  /// address inside the chain's window. The STATUS IS READ FROM THE BODY WHATEVER THE HTTP CODE IS (§3.2: "O gate
  /// decide ... pelo code no body que ele próprio emite, não pelo HTTP status" — the gate's own refusals travel with
  /// a 4xx). Treating a 4xx `{status:"definitiva"}` as unknown would re-POST the same hex forever, which is the loop
  /// §3.1 built the gate classification to stop.
  Future<SendAnswer> send({required String address, required String hex}) async {
    final r = await chain.keyed('/send', body: {'address': address, 'hex': hex});
    return SendAnswer.ofBody(r.body);
  }
}

/// What one /tx probe says about one variant (§3.3's three answers). Values of [cls]:
final class TxProbe {
  const TxProbe._(this.cls, {this.confirmations});

  /// 'hit' (confirmations >= 0), 'negative' (the gate's own not-found, or confirmations < 0), or
  /// 'blocked' (infra/unknown — must NOT terminalise anything).
  final String cls;
  final int? confirmations;

  bool get isHit => cls == 'hit';
  bool get isNegative => cls == 'negative';

  /// Anything that is NOT an answer about this tx — 5xx, timeout, route/deploy 404. Never terminalises,
  /// never frees, never proves "not found" (F4=qtp#4).
  bool get isBlocked => cls == 'blocked';

  /// The §3.3 third class: the tx itself conflicted (confirmations < 0). Proves ONLY that this variant
  /// never confirms — its other inputs may be alive (R10-minor), so it never frees a reservation.
  bool get isConflicted => cls == 'negative' && confirmations != null && confirmations! < 0;

  static const hit = TxProbe._('hit');
  static const negative = TxProbe._('negative');
  static const blocked = TxProbe._('blocked');

  factory TxProbe.hitAt(int confirmations) => TxProbe._('hit', confirmations: confirmations);

  /// Reads one gate body. [notFoundCodes] are the gate's OWN body codes for "not found" — never an HTTP
  /// 404 by itself, which is exactly the deploy/route 404 trap (F4=qtp#4). main.rs calls them
  /// BTC_NOT_FOUND; the upstream's own 404 is BTC_UPSTREAM_404 and is BLOCKED, not negative.
  factory TxProbe.ofBody(Map<String, Object?>? body, {required int status, String? code}) {
    if (code != null && code != 'BTC_NOT_FOUND') return blocked; // BTC_UPSTREAM_404 and every other code: infra
    if (code == 'BTC_NOT_FOUND') return negative;
    if (status != 200 || body == null) return blocked;
    final conf = body['confirmations'];
    if (conf is! int) return blocked; // a body we cannot read is unknown about this tx, never a negative
    if (conf >= 0) return TxProbe.hitAt(conf);
    // conf < 0 = conflicted: the third class, a negative — but the NUMBER must survive, because
    // "conflicted" and "not found" have different rules (R10-minor, R8-nit).
    return TxProbe._('negative', confirmations: conf);
  }
}

/// One /send answer (§3.2). [status] is exactly what the gate classified — delivered / lookup / definitiva
/// / unknown — and a body that lies outside those four is read as unknown, because failing open is cheaper
/// than closing wrong (R3-6). [reason] and [rpcCode] ride along for the min-fee rule (§4's 2× rebuild);
/// the app does NOT re-classify errors into outcomes (§3.2), only into rebuild-vs-not.
final class SendAnswer {
  const SendAnswer(this.status, {this.txid, this.reason, this.rpcCode});
  static const known = {'delivered', 'lookup', 'definitiva', 'unknown'};
  final String status;
  final String? txid;
  final String? reason;
  final int? rpcCode;

  /// The reasons that DO have a rebuild — the min-fee ones (§4). MEASURED in the elementregtest lab
  /// (probe_minfee.py, 2026-11-23): an under-priced fee comes back as code -26 with the node's own wording
  /// "min relay fee not met, 1 < 20" — the message CARRIES THE NUMBERS, so the match is a prefix. The same
  /// -26 also means "bad-txns-in-ne-out" etc., so the CODE ALONE NEVER IDENTIFIES a min-fee refusal: only
  /// the wording does. ("mempool min fee not met" is Core's sibling for a full-mempool ejection — not
  /// reachable on an empty-pool lab node, so it is kept from §3.2 as a documented possibility, and §7.4's
  /// rule stands: any new token enters only after the lab has shown it.)
  static const minFeeReasonPrefixes = <String>['min relay fee not met', 'mempool min fee not met'];
  bool get isMinFee => status == 'definitiva' && reason != null && minFeeReasonPrefixes.any(reason!.startsWith);

  /// Reads one /send body strictly: a status outside the four known ones (or no body at all) is unknown.
  factory SendAnswer.ofBody(Map<String, Object?>? body) {
    final src = body ?? const <String, Object?>{};
    final status = src['status'];
    if (status is! String || !known.contains(status)) return const SendAnswer('unknown');
    final txid = src['txid'];
    final reason = src['reason'];
    final rpcCode = src['rpc_code'];
    return SendAnswer(
      status,
      txid: txid is String ? txid : null,
      reason: reason is String ? reason : null,
      rpcCode: rpcCode is int ? rpcCode : null,
    );
  }
}
