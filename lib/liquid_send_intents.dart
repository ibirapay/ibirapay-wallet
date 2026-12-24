// One record per INTENTION, not per attempt (docs/LIQUID-SEND.md §4 "Estado de um envio"): every variant
// (hex+txid+inputs+valor+destinatário) is written BEFORE its own POST, already in `verificando`, so an app
// killed at any point resumes where it was and can never pay the same intent twice. There is no persisted
// `rascunho` — a draft lives only in memory, and an impossible plan dies there without ever becoming a
// record (F1=qtp#1: a stored "draft" would restart as a NEW plan and double-pay).
//
// The states here are exactly the spec's: `verificando` (non-terminal, >=1 variant written, POST sent or
// pending) and the four terminals `confirmada` / `recusada` / `gasta_fora` (terminals are UI-final only,
// N1: a later /tx hit reopens the intent to `verificando`, never straight to `confirmada`).
//
// The decision functions are PURE — they take what the gate answered (already classified by
// liquid_send_gate.dart: hit / negative / blocked) plus what /utxos proved, and return the new record plus
// actions. The driver at the bottom is the only part that talks to the gate, and it is thin on purpose:
// the tests pin the decisions directly, with a fake gate, no network.
// "/utxos" below is the spec's name for the coins read; since app delta #4 that read is the index-0 coins of
// /chain/balance (LiquidSendGate.coins) — same role, same rule: one successful read per decision step.
import 'dart:convert';

import 'liquid_send_gate.dart';
import 'liquid_send_policy.dart' show LiquidUtxo;
import 'secret_store.dart';

/// Persisted statuses. `rascunho` is deliberately absent: it must never reach the store (§4, F1=qtp#1).
const liquidIntentVerificando = 'verificando';
const liquidIntentConfirmada = 'confirmada';
const liquidIntentRecusada = 'recusada';
const liquidIntentGastaFora = 'gasta_fora';
bool _terminal(String s) => s != liquidIntentVerificando;

/// A variant = one built hex for this intention. Written before its POST, WITH its txid: the txid is a
/// property of the hex (double SHA-256 of the non-witness serialization), the gate never tells us whether
/// we can ask about it, and a variant we cannot ask /tx about would make the C2 guard unprovable forever
/// (review round 1). `posted` records the gate having ACKNOWLEDGED the POST (delivered/lookup) — that is
/// one way to be "reconhecida" on a restart (§4, R7-minor); a /tx hit is the other.
class LiquidSendVariant {
  LiquidSendVariant({
    required this.hex,
    required this.txid,
    required this.outpoints,
    this.posted = false,
    this.feeSat,
  }) {
    if (hex.isEmpty) throw ArgumentError('a variant needs the hex it will POST');
    if (!_txid.hasMatch(txid)) throw ArgumentError('txid must be 64 lowercase hex, got the FFI/gate value');
  }

  static final RegExp _txid = RegExp(r'^[0-9a-f]{64}$');

  final String hex;
  final String txid;

  /// `txid:vout` of every coin this variant spends — the reservation, and what a lookup is run over.
  final List<String> outpoints;
  final bool posted;

  /// The fee THIS plan pays (round 4): §4's reconstruction must be strictly more expensive than the
  /// variant it replaces — after a restart, an ASK or an F3 the replaced fee is only knowable if it was
  /// written. Null means a record from before this field existed: a reconstruction is then declined,
  /// never guessed at.
  final BigInt? feeSat;

  LiquidSendVariant acknowledged() => LiquidSendVariant(hex: hex, txid: txid, outpoints: outpoints, posted: true, feeSat: feeSat);

  Map<String, Object?> toJson() => {'hex': hex, 'txid': txid, 'outpoints': outpoints, 'posted': posted, if (feeSat != null) 'fee_sat': feeSat!.toInt()};

  static LiquidSendVariant fromJson(Map<String, dynamic> j) {
    final hex = j['hex'], outpoints = j['outpoints'], posted = j['posted'], txid = j['txid'], fee = j['fee_sat'];
    if (hex is! String || txid is! String || posted is! bool || outpoints is! List) throw const FormatException('variant');
    if (fee != null && fee is! int) throw const FormatException('fee_sat');
    final ops = outpoints.whereType<String>().toList();
    if (ops.length != outpoints.length) throw const FormatException('outpoints');
    return LiquidSendVariant(hex: hex, txid: txid, outpoints: ops, posted: posted, feeSat: fee == null ? null : BigInt.from(fee as int));
  }
}

/// One intention. amountSat/recipient/asset identify the payment for the UI and the txid-ownership lookup;
// `gastoPor` names the intention whose variant spent our coins (R8-nit: without persisting it, a restart
// loses the "as moedas saíram no envio A" explanation).
class LiquidIntent {
  LiquidIntent({
    required this.id,
    required this.asset,
    required this.recipient,
    required this.amountSat,
    required this.status,
    required this.variants,
    this.gastoPor,
  });

  final String id;
  final String asset;
  final String recipient;
  final String amountSat; // text, so it round-trips through JSON exactly (like PendingSend.amount)
  final String status;
  final List<LiquidSendVariant> variants;
  final String? gastoPor;

  bool get isTerminal => _terminal(status);

  /// Everything any variant of this intention reserved. Reservations live until the outpoints are seen
  // SPENT ON-CHAIN — `recusada` does NOT free them (C2).
  Set<String> get reservations => {for (final v in variants) ...v.outpoints};

  /// A status change NEVER inherits an explanation: `gastoPor` belongs to the transition that set it, and
  /// an intention that is terminalised again by another rule must not keep naming the old one (R8-nit).
  LiquidIntent copy({String? status, List<LiquidSendVariant>? variants, String? gastoPor}) => LiquidIntent(
      id: id, asset: asset, recipient: recipient, amountSat: amountSat,
      status: status ?? this.status, variants: variants ?? this.variants,
      gastoPor: status != null && status != this.status ? gastoPor : (gastoPor ?? this.gastoPor));

  Map<String, Object?> toJson() => {
        'id': id, 'asset': asset, 'recipient': recipient, 'amountSat': amountSat,
        'status': status, 'gastoPor': gastoPor, 'variants': [for (final v in variants) v.toJson()],
      };

  static LiquidIntent fromJson(Map<String, dynamic> j) {
    final status = j['status'];
    if (!{liquidIntentVerificando, liquidIntentConfirmada, liquidIntentRecusada, liquidIntentGastaFora}.contains(status)) {
      throw const FormatException('status'); // an unreadable status must never default to verificando OR vanish
    }
    final variants = j['variants'];
    if (variants is! List || variants.isEmpty) throw const FormatException('variants'); // verificando without a variant is impossible (§4)
    final gastoPor = j['gastoPor'];
    if (gastoPor != null && gastoPor is! String) throw const FormatException('gastoPor');
    for (final field in ['id', 'asset', 'recipient', 'amountSat']) {
      if (j[field] is! String) throw FormatException(field);
    }
    return LiquidIntent(
      id: j['id'] as String, asset: j['asset'] as String, recipient: j['recipient'] as String,
      amountSat: j['amountSat'] as String, status: status as String, gastoPor: gastoPor as String?,
      variants: [for (final v in variants) LiquidSendVariant.fromJson(v as Map<String, dynamic>)],
    );
  }
}

/// Where intentions live across restarts. Like PendingStore: a store that cannot be read or written must
/// stop a send, never be skipped.
abstract interface class LiquidIntentStore {
  Future<List<LiquidIntent>> all();
  Future<void> put(LiquidIntent i);

  /// The ONE place "while one intention is `verificando`, no other opens" (§4) is ENFORCED rather than
  /// checked: [i] is written only if no intention of the store is in `verificando`, as a single step under
  /// the store's lock. [mayOpenNew]'s check is the cheap pre-filter (it avoids the /tx probes), but a check
  /// that is not written atomically with the write is a check-then-act race: two confirmation flows
  /// double-tapped on an empty store would both pass it and both open (review round 2).
  Future<bool> putIfNoneVerificando(LiquidIntent i);
}

/// The app's store: one JSON list in the secret store, one static lock for every operation — the same
/// pattern (and the same reason) as SecretPendingStore: a read must not catch a half-written list, and an
/// unparseable list THROWS, it is never read as "no intentions".
class SecretLiquidIntentStore implements LiquidIntentStore {
  SecretLiquidIntentStore(this._store);
  final SecretStore _store;
  static const _key = 'liquid.send.intents';

  static Future<void> _tail = Future<void>.value();
  static Future<T> _locked<T>(Future<T> Function() f) {
    final run = _tail.then((_) => f());
    _tail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<List<LiquidIntent>> _read() async {
    final raw = await _store.read(_key);
    if (raw == null || raw.isEmpty) return const [];
    return [for (final j in jsonDecode(raw) as List) LiquidIntent.fromJson(j as Map<String, dynamic>)];
  }

  @override
  Future<List<LiquidIntent>> all() => _locked(_read);

  @override
  Future<void> put(LiquidIntent i) => _locked(() async {
        final all = await _read();
        await _store.write(_key, jsonEncode([for (final o in [...all.where((o) => o.id != i.id), i]) o.toJson()]));
      });

  @override
  Future<bool> putIfNoneVerificando(LiquidIntent i) => _locked(() async {
        final current = await _read();
        if (current.any((o) => o.status == liquidIntentVerificando)) return false;
        await _store.write(_key, jsonEncode([for (final o in [...current.where((o) => o.id != i.id), i]) o.toJson()]));
        return true;
      });
}

/// Tests, and nothing else: it forgets on restart.
class MemoryLiquidIntentStore implements LiquidIntentStore {
  final items = <LiquidIntent>[];
  bool failReads = false;
  bool failWrites = false;

  @override
  Future<List<LiquidIntent>> all() async {
    if (failReads) throw StateError('read failed');
    return List.of(items);
  }

  @override
  Future<void> put(LiquidIntent i) async {
    if (failWrites) throw StateError('write failed');
    items
      ..removeWhere((o) => o.id == i.id)
      ..add(i);
  }

  @override
  Future<bool> putIfNoneVerificando(LiquidIntent i) async {
    if (failReads) throw StateError('read failed');
    if (failWrites) throw StateError('write failed');
    if (items.any((o) => o.status == liquidIntentVerificando)) return false;
    items
      ..removeWhere((o) => o.id == i.id)
      ..add(i);
    return true;
  }
}

// ---------------------------------------------------------------- decisions (pure)

/// What the machine asks the driver to do. Actions are ASCII tokens (i18n gate): the UI maps them through
/// tr() when they are shown to a person; 'rebuild'/'repost'/'lookup' are machine steps, never shown.
final class LiquidIntentDecision {
  const LiquidIntentDecision(this.intent, {this.actions = const []});
  final LiquidIntent? intent; // null: the answer changed nothing worth writing
  final List<String> actions;
}

/// A new intention is born from the confirmation sheet: first variant ALREADY WRITTEN, in `verificando`,
/// POST still pending (R6-MAJOR: every later variant is written the same way before ITS own POST).
/// [txid] is the built hex's own txid — the caller has it from the same build that produced the hex.
/// [feeSat] is what that plan pays — persisted so a later reconstruction can be demanded strictly
/// more expensive than it, even after a restart.
LiquidIntent newLiquidIntent({
  required String id,
  required String asset,
  required String recipient,
  required String amountSat,
  required String hex,
  required String txid,
  required List<String> outpoints,
  BigInt? feeSat,
}) =>
    LiquidIntent(
        id: id, asset: asset, recipient: recipient, amountSat: amountSat,
        status: liquidIntentVerificando,
        variants: [LiquidSendVariant(hex: hex, txid: txid, outpoints: outpoints, feeSat: feeSat)]);

/// The gate ACKNOWLEDGED our POST (delivered/lookup): the variant is recognised from now on, whatever a
/// later restart finds. The txid is OURS (computed from the hex), never the gate's — see [onSendAnswer]
/// for what happens when the answer names a different one.
LiquidIntent markSendAcknowledged(LiquidIntent i, int variantIndex) {
  if (variantIndex < 0 || variantIndex >= i.variants.length) return i;
  final vs = [...i.variants];
  vs[variantIndex] = vs[variantIndex].acknowledged();
  return i.copy(variants: vs);
}

/// A `definitiva` the gate classified as NOT rebuildable (§3.2: only the min-fee reasons have a rebuild).
/// §4 says loudly: RECUSADA is NOT "all variants said definitiva" — it is "no reconstruction is possible",
/// AND the anti-double-pay guard (C2) must pass: every input STILL in a successful /utxos read AND every
/// variant answered the §3.3 NEGATIVE (not-found or conf<0 — never an infra 404, F4=qtp#4). Anything the
/// guard cannot prove goes to `lookup`, never to a terminal.
LiquidIntentDecision refuseDefinitiva(
    LiquidIntent i, {required bool utxosOk, required Set<String> visibleOutpoints, required List<TxProbe> ownProbes}) {
  final guard = utxosOk &&
      i.variants.every((v) => v.outpoints.every(visibleOutpoints.contains)) &&
      ownProbes.length == i.variants.length &&
      ownProbes.every((p) => p.isNegative);
  if (guard) return LiquidIntentDecision(i.copy(status: liquidIntentRecusada));
  // guard failed: maybe the coins are gone (the `definitiva` was really about a spend that happened) —
  // the only safe move is the lookup over our inputs, which GASTA-FORA or a reopen will resolve.
  return LiquidIntentDecision(i, actions: const ['lookup']);
}

/// A `definitiva` whose reason is a min-fee one (§4's automatic 2× rebuild). The new variant is a
/// SUPERSET of the inputs of EVERY variant before it — conflict by construction, an old hex that escaped
/// cannot confirm next to the new one. Not a superset is a programming error on the money path, so it
/// throws: the policy's `forced` input list is what makes it hold in practice.
LiquidIntentDecision addRebuildVariant(LiquidIntent i, {required String hex, required String txid, required List<String> outpoints, BigInt? feeSat}) {
  final before = {for (final v in i.variants) ...v.outpoints};
  if (!outpoints.toSet().containsAll(before)) {
    throw ArgumentError('a rebuild must be a superset of the inputs of every earlier variant (§4)');
  }
  final vs = [...i.variants, LiquidSendVariant(hex: hex, txid: txid, outpoints: outpoints, feeSat: feeSat)]; // written BEFORE its own POST
  return LiquidIntentDecision(i.copy(variants: vs), actions: const ['post']);
}

/// The one entry point for a POST answer — so no screen can wire §3.2's four statuses wrong.
/// [rebuildPossible]/[rebuildHex]/[rebuildTxid]/[rebuildOutpoints] are the policy's answer to "can a 2×
/// plan be built from a SUPERSET of these coins?" — no (rate already at the absolute ceiling, L-BTC
/// cannot cover the fee) means there is no reconstruction, which is what §4 requires for RECUSADA. An
/// `unknown` (timeout, 5xx) writes nothing: the record and the /tx path resolve it, never a guess (R3-6).
/// A `delivered` that names a txid OTHER than the one our hex has is not an answer about our transaction
/// (a rewrite, a mix-up) — it is read as unknown, never applied to our variant.
LiquidIntentDecision onSendAnswer(
  LiquidIntent i,
  int variantIndex,
  SendAnswer answer, {
  required bool rebuildPossible,
  String? rebuildHex,
  String? rebuildTxid,
  List<String>? rebuildOutpoints,
  BigInt? rebuildFeeSat,
  required bool utxosOk,
  required Set<String> visibleOutpoints,
  required List<TxProbe> ownProbes,
}) {
  final mismatch = answer.txid != null &&
      (variantIndex < 0 || variantIndex >= i.variants.length || answer.txid != i.variants[variantIndex].txid);
  switch (answer.status) {
    case 'delivered':
    case 'lookup':
      if (mismatch) return LiquidIntentDecision(i, actions: const ['resolve']);
      final ack = markSendAcknowledged(i, variantIndex);
      // `lookup` from the gate means one of our inputs is already spent elsewhere: that is the lookup
      // path over our inputs, immediately — not a wait.
      return LiquidIntentDecision(ack, actions: answer.status == 'lookup' ? const ['lookup'] : const <String>[]);
    case 'definitiva':
      if (answer.isMinFee && rebuildPossible && rebuildHex != null && rebuildTxid != null && rebuildOutpoints != null) {
        return addRebuildVariant(i, hex: rebuildHex, txid: rebuildTxid, outpoints: rebuildOutpoints, feeSat: rebuildFeeSat);
      }
      return refuseDefinitiva(i, utxosOk: utxosOk, visibleOutpoints: visibleOutpoints, ownProbes: ownProbes);
    default:
      return LiquidIntentDecision(i, actions: const ['resolve']); // unknown: the /tx path decides, nothing is written
  }
}

/// A poll result for a `verificando` intention (the /tx answers for every variant, same order; null = a
/// variant with no txid to ask about, which proves nothing and is ignored — it can never be a hit).
/// ≥2 conf on any variant ⇒ CONFIRMADA. A variant the poll finds `conf < 0` ⇒ lookup over our inputs
/// (R8-nit: a poller that only knows ≥2 and 0-conf would ignore the −1). 0-conf hits stay put; the
/// caller's F3 timer (below) re-POSTs them.
LiquidIntentDecision applyPoll(LiquidIntent i, List<TxProbe> probes) {
  if (i.status != liquidIntentVerificando) return LiquidIntentDecision(i);
  for (final p in probes) {
    if (p.isHit && (p.confirmations ?? 0) >= 2) return LiquidIntentDecision(i.copy(status: liquidIntentConfirmada));
  }
  // a hit at >=2 decided CONFIRMADA; a hit at 0 keeps verificando. Conflicted anywhere => lookup.
  if (probes.any((p) => p.isConflicted)) {
    return LiquidIntentDecision(i, actions: const ['lookup']);
  }
  return LiquidIntentDecision(i);
}

/// F3 (qtp#5): which variant must be re-POSTed — the one THE POLL SAW at exactly 0 confirmations, not
/// "the most recent one" (R7-minor: in the N1 scenario the live variant is the OLD A1 at 0-conf and the
/// newest is not-found, and with "most recent" F3 never fired). A 0-conf hit older than ~5 minutes of
/// clock (the /tx gives no chain height at 0-conf, so it is timed, not counted in blocks) is re-POSTed:
/// the hex is unchanged and a known hex answers `delivered`, so the retry cannot double-pay. Returns null
/// when nothing is due. The caller tracks "seen for": the first-zero-seen instant is deliberately NOT
/// persisted — losing it across a restart only delays a re-POST that is safe to repeat.
int? f3RepostIndex(List<TxProbe> probes, {required bool windowElapsed}) {
  if (!windowElapsed) return null;
  for (var k = 0; k < probes.length; k++) {
    if (probes[k].isHit && (probes[k].confirmations ?? -1) == 0) return k;
  }
  return null;
}

/// The terminals that are UI-final only (N1): recusada and gasta_fora. `confirmada` is NOT one of them —
/// >=2 conf is final, and its inputs being spent ON-CHAIN is exactly what §4 makes a reservation end at
/// ("reservas duram até os outpoints aparecerem gastos on-chain"). Leaving a confirmada in the
/// re-verification set would reopen it on its own hit, forever.
const liquidIntentTerminalsReopenable = {liquidIntentRecusada, liquidIntentGastaFora};

/// A recusada/gasta_fora intention whose variant the /tx now HITS goes back to `verificando` — NEVER
/// straight to `confirmada` (R6-MAJOR: that would contradict the >=2-conf rule; the normal machine
/// re-decides it). A confirmada is left exactly where it is.
LiquidIntentDecision reopenOnHit(LiquidIntent i) => liquidIntentTerminalsReopenable.contains(i.status)
    ? LiquidIntentDecision(i.copy(status: liquidIntentVerificando))
    : LiquidIntentDecision(i);

/// Restart, or a POST whose answer never arrived: `/tx` for every recorded variant FIRST (R7-minor).
/// "Reconhecida" is defined once, both ways: the gate acknowledged one of our hexes (delivered/lookup), or
/// /tx finds a variant on chain. A hit => normal machine, NO question. A conflicted variant (conf<0) or an
/// input already gone from /utxos => lookup, NO question (R8-nit: asking "reenvio?" about provably-spent
/// coins is the wrong ask; a /tx ERROR here means re-query, not ask). With the gate's NEGATIVE on every
/// variant and every input still in /utxos: if we were ever ACKNOWLEDGED the tx was accepted and has left
/// the mempool, so re-POST the LAST written hex (always safe, and what F3 says for an accepted, unmined
/// tx); if nothing was ever acknowledged the POST may never have reached the node — and between the write
/// and the POST an afternoon may have passed and the payment made another way, so the machine ASKS (R6-nit).
LiquidIntentDecision resumeIntent(
    LiquidIntent i, {required List<TxProbe> ownProbes, required bool utxosOk, required Set<String> visibleOutpoints}) {
  LiquidIntentDecision d(List<String> a) => LiquidIntentDecision(i, actions: a);
  if (ownProbes.length != i.variants.length) return d(['retry-query']);
  if (ownProbes.any((p) => p.isHit)) return LiquidIntentDecision(i); // recognised: the normal machine handles the hit
  if (ownProbes.any((p) => p.isConflicted)) return d(['lookup']);
  if (utxosOk && i.reservations.any((op) => !visibleOutpoints.contains(op))) return d(['lookup']); // provably spent: never a question
  if (!utxosOk) return d(['retry-query']); // every remaining answer needs a PROVEN /utxos read (§3.3)
  if (ownProbes.any((p) => p.isBlocked)) return d(['retry-query']); // infra noise: re-query, decide nothing
  return i.variants.any((v) => v.posted) ? d(['repost']) : d(['ask']);
}

/// The result of `lookup`: what the /tx said about every variant of every OTHER live intention whose
/// inputs overlap ours (superset by construction, §4: every rebuild is a superset), plus our own probes
/// and what /utxos proved. One decision per lookup.
LiquidIntentDecision lookupOutcome(
  LiquidIntent i, {
  required List<TxProbe> ownProbes,
  required Set<String> visibleOutpoints,
  required bool utxosOk,
  String? spentByOtherIntentId,
}) {
  // A terminal is never reached on an unproven lookup: the §3.2 pairing needs the gate's NEGATIVE on every
  // own variant AND a successful /utxos read. An own HIT means this intention's own tx is on chain — it is
  // not GASTA-FORA at all, and the poll (>=2 conf / F3) owns it from here.
  if (ownProbes.length != i.variants.length || !utxosOk || ownProbes.any((p) => p.isBlocked || p.isHit)) {
    return LiquidIntentDecision(i, actions: const ['retry-query']);
  }
  if (!ownProbes.every((p) => p.isNegative)) return LiquidIntentDecision(i);
  if (spentByOtherIntentId != null) {
    // our coins left inside ANOTHER intention of ours (N1): say who (persisted, R8-nit), and never the
    // scary "gasto noutra carteira" when it was us (R7-minor).
    return LiquidIntentDecision(i.copy(status: liquidIntentGastaFora, gastoPor: spentByOtherIntentId));
  }
  if (i.reservations.any((op) => !visibleOutpoints.contains(op))) {
    // GASTA-FORA (§4): lookup with no hit on any own variant, and our inputs demonstrably not ours to
    // spend any more. If every input is STILL in /utxos the money is not gone — that is RECUSADA, and
    // only its caller (which knows the definitive/rebuild facts) may say so.
    return LiquidIntentDecision(i.copy(status: liquidIntentGastaFora));
  }
  return LiquidIntentDecision(i);
}

// ---------------------------------------------------- opening a NEW intention (gate)

/// The fixed order (R8-minor): this runs AFTER the last /utxos read the new plan uses — check-then-act
/// the other way round let a Liquid block slip between the two and double-pay. The inputs of terminal
/// intentions that are NOT in this read are exactly the external-spend suspicion; open the gate by
/// ALLOWLIST: every variant of every terminal intent still holding reservations answered the §3.3
/// NEGATIVE. Any other answer — 5xx, timeout, route 404, anything — BLOCKS (R8-minor).
/// A hit reopens its owner to `verificando` (which itself blocks new intents, §4).
/// With the NEGATIVE on every variant of every intention that reserved an absent outpoint, ALL of those
/// intents go to `gasta_fora` (R10-nit: leaving one showing "recusada" with spent coins is the wrong
/// message) and that input stops blocking.
Future<({bool open, List<LiquidIntent> updated})> gateOpenForNew({
  required List<LiquidIntent> all,
  required bool utxosOk,
  required Set<String> visibleOutpoints,
  required Future<TxProbe> Function(LiquidIntent intent, LiquidSendVariant variant) probe,
}) async {
  if (!utxosOk) return (open: false, updated: const <LiquidIntent>[]); // no proven read: the gate stays closed, nothing is decided
  // Re-verification covers ONLY the terminals that still hold reservations — recusada and gasta_fora. A
  // confirmada's inputs were spent ON-CHAIN, which is where §4 says a reservation ends; probing it would
  // answer HIT, reopen it, and close the gate forever (review round 1).
  final holding = all.where((i) => liquidIntentTerminalsReopenable.contains(i.status)).toList();
  final updated = <String, LiquidIntent>{};
  for (final t in holding) {
    for (final v in t.variants) {
      final p = await probe(t, v);
      if (p.isHit) {
        updated[t.id] = t.copy(status: liquidIntentVerificando);
        return (open: false, updated: updated.values.toList()); // R6-MAJOR: back to verificando, never confirmada; still closed
      }
      if (!p.isNegative) return (open: false, updated: updated.values.toList()); // allowlist, §4: anything else blocks
    }
  }
  // all of them clean (§3.3 NEGATIVE everywhere). Free the absent reservations they proved: every intent
  // that ever reserved a now-absent outpoint goes gasta_fora (R10-nit: leaving one showing "recusada" with
  // spent coins is the wrong message) and that input stops blocking.
  final absent = {for (final t in holding) for (final op in t.reservations) if (!visibleOutpoints.contains(op)) op};
  if (absent.isNotEmpty) {
    for (final i in all) {
      if (i.status == liquidIntentRecusada && i.reservations.any(absent.contains)) {
        updated[i.id] = i.copy(status: liquidIntentGastaFora);
      }
    }
  }
  return (open: true, updated: updated.values.toList());
}

// ---------------------------------------------------------------- driver (the only I/O here)

/// Function-typed so the tests pass a fake gate; the defaults are the real clients of [LiquidSendGate].
typedef UtxosReader = Future<List<LiquidUtxo>?> Function(String address);
typedef TxProber = Future<TxProbe> Function(String address, String txid);
typedef Sender = Future<SendAnswer> Function(String address, String hex);

class LiquidSendDriver {
  /// [address] is index 0's (the coins, the change, the /send window check); [blinder] is index 0's SLIP-77 private
  /// key, used ONLY for the change output of a plan — it never travels to the gate. [gate] gives the real clients;
  /// without it (and without the injected readers) every read fails closed: no coins, a blocked probe, an unknown send.
  LiquidSendDriver({
    required this.store,
    required this.address,
    required this.blinder,
    this.gate,
    UtxosReader? readUtxos,
    TxProber? probeTx,
    Sender? send,
  })  : _utxos = readUtxos ?? ((_) async => gate == null ? null : await gate.coins()),
        _tx = probeTx ?? ((a, t) async => gate == null ? TxProbe.blocked : await gate.probe(address: a, txid: t)),
        _send = send ?? ((a, h) async => gate == null ? const SendAnswer('unknown') : await gate.send(address: a, hex: h));

  final LiquidIntentStore store;
  final String address;
  final String blinder;
  final LiquidSendGate? gate;
  final UtxosReader _utxos;
  final TxProber _tx;
  final Sender _send;

  /// The reservations the NEXT plan must force: outpoints of our live intentions that are STILL visible
  /// in a fresh /utxos read (§4: "só entram forçados no próximo envio de qualquer intenção os inputs
  /// reservados ainda visíveis no /utxos"). A reserved input absent from the read is not forced — it is
  /// the lookup/GASTA-FORA path. Returns null when the read itself failed: no selection may run.
  /// A `confirmada` is not asked for reservations: its inputs were spent on-chain, which is where §4 ends
  /// a reservation. A recusada/gasta_fora one that reappears in the read IS re-forced (N3 — the reserve
  /// stands, and the decision to pay stays with the user).
  Future<Set<String>?> forcedOutpoints({List<LiquidUtxo>? utxos}) async {
    final rows = utxos ?? await _utxos(address);
    if (rows == null) return null;
    final visible = rows.map((r) => r.outpoint).toSet();
    final live = await store.all();
    return {
      for (final i in live)
        if (i.status != liquidIntentConfirmada)
          for (final op in i.reservations)
            if (visible.contains(op)) op
    };
  }

  /// The re-verification that must pass before any NEW intention opens — including the terminals that still
  /// hold reservations, whose inputs may have been spent by a second device with the same seed. Feed it the
  /// SAME utxos read the plan used (fixed order, R8-minor); returns whether the plan may become an
  /// intention at all. Every variant carries its own txid, so every probe is a real /tx call.
  Future<bool> mayOpenNew({required List<LiquidUtxo>? planUtxos}) async {
    if (planUtxos == null) return false;
    final all = await store.all();
    if (all.any((i) => i.status == liquidIntentVerificando)) return false; // §4: while one is verificando, no other opens
    final visible = {for (final r in planUtxos) r.outpoint};
    final r = await gateOpenForNew(
      all: all,
      utxosOk: true,
      visibleOutpoints: visible,
      probe: (intent, v) => _tx(address, v.txid),
    );
    for (final u in r.updated) {
      await store.put(u);
    }
    return r.open;
  }

  /// Writes the first variant, THEN POSTs (the order is the whole anti-double-pay design: whatever the
  /// POST's answer, the record already exists). A store failure stops the send — never skip the record.
  /// The "no other intention while one is verificando" rule is ENFORCED here, through the store's own
  /// atomic write — [mayOpenNew]'s answer is a snapshot and may be stale by the time the user confirmed
  /// (double-tapped confirm, or a resume that reopened an intention in between): returns null, and POSTs
  /// nothing, when another intention is being verified.
  /// Only the ACK is applied here, through [onSendAnswer] like every other answer; a `definitiva` or
  /// `unknown` is then run through [onSendAnswer] by the caller, which is the only place with the rebuild
  /// facts (and the only one that can read /tx and /utxos again for the C2 guard).
  Future<({LiquidIntent intent, SendAnswer answer})?> createAndPost(LiquidIntent fresh) async {
    if (!await store.putIfNoneVerificando(fresh)) return null;
    final answer = await _send(address, fresh.variants.last.hex);
    final d = onSendAnswer(fresh, fresh.variants.length - 1, answer,
        rebuildPossible: false, utxosOk: false, visibleOutpoints: const {}, ownProbes: const []);
    // onSendAnswer returns the SAME instance when the answer changed nothing (definitiva, unknown, or a
    // delivered about someone else's txid) — then there is nothing to write.
    if (!identical(d.intent, fresh)) {
      await store.put(d.intent!);
      return (intent: d.intent!, answer: answer);
    }
    return (intent: fresh, answer: answer);
  }

  /// POST an already-WRITTEN variant: F3's re-POST of the hex the poll saw at 0 conf, the resume's re-POST
  /// of an acknowledged tx that left the mempool, or the 2x rebuild the machine just appended. Re-POSTing a
  /// hex the node already knows answers `delivered`, so it cannot double-pay. The answer goes to
  /// [onSendAnswer] — the caller applies it, because only the caller has the gate read facts.
  Future<SendAnswer> postVariant(LiquidIntent i, int index) => _send(address, i.variants[index].hex);

  /// Restart recovery for every `verificando` intention: /tx each variant, then [resumeIntent]'s answer.
  /// Returns per intent what the UI must do: 'ask' (ask before any re-POST), 'repost' (post the LAST
  /// written variant — the machine already knows the earlier ones), 'lookup', 'retry-query' or 'none'.
  /// The decisions are the pure ones above; this only wires the gate.
  Future<Map<String, String>> resumeAfterRestart({required List<LiquidUtxo>? utxos}) async {
    final all = await store.all();
    final out = <String, String>{};
    final visible = utxos == null ? const <String>{} : {for (final r in utxos) r.outpoint};
    for (final i in all) {
      if (i.status != liquidIntentVerificando) continue;
      final probes = [for (final v in i.variants) await _tx(address, v.txid)];
      final d = resumeIntent(i, ownProbes: probes, utxosOk: utxos != null, visibleOutpoints: visible);
      out[i.id] = d.actions.isEmpty ? 'none' : d.actions.first;
      if (d.intent != null && d.intent!.status != i.status) await store.put(d.intent!);
    }
    return out;
  }
}
