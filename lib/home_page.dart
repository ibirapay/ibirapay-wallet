// Home: centered balance under a teal glow, payment list, fixed bottom bar [Enviar] [QR] [Receber] (layout after Glow).
import 'dart:async';

import 'package:breez_sdk_spark_flutter/breez_sdk_spark.dart' as breez;
import 'package:flutter/material.dart';

import 'app_lock.dart';
import 'btc_card.dart';
import 'chain_balances.dart';
import 'home_feed.dart';
import 'i18n.dart';
import 'liquid_balances.dart';
import 'liquid_card.dart';
import 'liquid_chain.dart';
import 'liquid_changes.dart';
import 'liquid_send_flow.dart';
import 'liquid_send_gate.dart' show LiquidSendGate;
import 'liquid_send_intents.dart';
import 'liquid_send_sheet.dart';
import 'onchain.dart';
import 'pending_sends.dart';
import 'pending_sheet.dart';
import 'secret_store.dart';
import 'receive_sheet.dart';
import 'send_sheet.dart';
import 'stable_deposits.dart';
import 'stable_history.dart';
import 'stable_send.dart';
import 'stable_card.dart';
import 'stable_send_sheet.dart';
import 'stable_sheet.dart';
import 'theme.dart';
import 'wallet.dart';
import 'wallet_info_page.dart';
import 'wallet_seed.dart';
import 'wipe.dart';

/// How many of the app's stablecoin history rows the home list shows (the file keeps everything; the list shows recent).
const feedStableCap = 100;

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.sdk, required this.wallet, required this.words, required this.version, required this.lock, required this.ops});
  final breez.BreezSdk sdk;
  final DerivedWallet wallet;
  final List<String> words;
  final String version;
  final AppLock lock;
  final WalletOps ops;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  int? _sats;
  bool _settling = false; // a 0 read right after a positive one: the old number stays, marked as updating
  int _zeroReads = 0;
  /// The unified list (SDK payments + Liquid + stablecoin), newest first: rebuilt on every refresh.
  List<FeedItem> _feed = const [];
  List<StableBalance>? _stable;
  List<GasBalance>? _gas;
  LiquidSnapshot? _liquid;
  /// Unix seconds of the last Liquid read that came back 'ok' — the age of what a 'stale' card shows (see [staleFallback]).
  int? _liquidAt;
  /// Liquid reads of this run: every 3rd one (from the first) also reads the history.
  int _liquidReads = 0;
  /// This wallet's Liquid chain on our gate (liquid_chain.dart): the home balance, history and the send path. Built
  /// once per run from the words already in memory; null when the keys cannot be derived (the rail then reads unknown).
  LiquidChainClient? _liquidChain;
  List<breez.DepositInfo>? _deposits;
  List<PendingSend> _pending = const [];
  bool _reconciling = false;
  bool _scanningDeposits = false;
  final _pendingStore = SecretPendingStore(SecretStore());
  final _history = StableHistory();
  late final _sender = StableSender(store: _pendingStore, history: _history);
  final _onchainPending = OnchainPendingStore(SecretStore());
  // Liquid sends (P7): the intent store (the machine's memory) and the one flow. Built in initState only
  // when the seed derives the Liquid keys — an un-derivable key leaves the rail unreadable AND sends off,
  // never half-on. The WIF and the change blinder go into the flow for the signing call only: in memory for
  // the run, never stored, never shown, never sent to the gate.
  final _liquidIntents = SecretLiquidIntentStore(SecretStore());
  LiquidSendFlow? _liquidFlow;
  List<String> _liquidAsks = const [];
  String? _error;
  bool _syncing = true;
  Timer? _timer;

  // The gate's /chain/changes long-poll (null without a chain): a TRIGGER only — a change refreshes now, it never
  // paints or holds a balance. While it is healthy the 20 s timer is a 60 s safety net.
  LiquidChangesLoop? _changes;
  int _refreshing = 0; // refreshes in flight (the timer, the user and the long-poll can overlap)
  bool _dirty = false; // a change arrived while one was in flight: refresh once more when it ends
  bool _forceHistory = false; // a change on the chain means new rows: the next read asks the history too

  /// What the delete screen lists as cut off. A notifier, not a snapshot: opened while the first sync is still running it says
  /// "carregando..." and fills in by itself when the balances arrive.
  final _lines = ValueNotifier<List<String>>(const []);

  // the lines are texts made at refresh time: a language change rewrites them now, not at the next refresh
  void _relines() {
    if (mounted) _lines.value = _balanceLines();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this); // a second observer next to AppLock's own: they coexist
    _lines.value = _balanceLines();
    lang.addListener(_relines);
    try {
      final seed = mnemonicToSeed(widget.words); // a throw here leaves the rail unreadable, it never kills the page
      try {
        try {
          final (xpub, mbk) = liquidChainMaterial(seed); // the account xpub + SLIP-77 master the gate registers
          _liquidChain = LiquidChainClient(xpub: xpub, mbkHex: mbk, registerSig: chainRegisterSig(seed, xpub, mbk));
        } catch (_) {
          _liquidChain = null; // the rail reads unknown, and sending is off with it (below)
        }
        // ONE path (app delta #4): the send reads its coins from /chain/balance (index 0 only — the key it signs
        // with) and talks /fees, /tx and /send with the chain key, so without a chain there is no sender at all.
        // The blinder stays in memory for the change output of a plan; it never travels to the gate.
        final chain = _liquidChain;
        if (chain != null) {
          final script = liquidScriptPubKeyHex(seed);
          _liquidFlow = LiquidSendFlow(
            // the real gate clients come from the driver's gate; the plan is built for THIS network,
            // explicitly (§6) — the app only ever speaks mainnet Liquid.
            driver: LiquidSendDriver(
              store: _liquidIntents,
              address: widget.wallet.liquid,
              blinder: liquidAccount(seed).blinder,
              gate: LiquidSendGate(chain: chain, ownScriptPubKey: script),
            ),
            store: _liquidIntents,
            network: 'liquid',
            wif: liquidPrivateKeyWif(seed),
            scriptPubKey: script,
          );
        }
      } finally {
        wipe(seed);
      }
    } catch (_) {
      _liquidChain = null; // un-derivable keys leave the rail unreadable, they never fake a balance
      _liquidFlow = null; // and no half-built sender: the flow above needs every key at once
    }
    _reconcilePending();
    _refresh();
    if (_liquidFlow != null) _liquidResume();
    final liquid = _liquidChain;
    if (liquid != null) {
      _changes = LiquidChangesLoop(chain: liquid, onChanged: _onLiquidChanged, onHealth: _onChangesHealth)..start();
    }
    _startTimer();
  }

  /// The timer's period: 60 s while the long-poll is healthy (it brings the changes; the timer only catches what it
  /// cannot see — Lightning, Spark, the stables), 20 s otherwise (no chain, an error, a backoff, a stopped loop).
  Duration get _period => Duration(seconds: (_changes?.healthy ?? false) ? 60 : 20);

  // One-shot re-armed each tick, so the period is read every time (a Timer.periodic would freeze it).
  void _startTimer() {
    _timer?.cancel(); // never two timers
    _timer = Timer(_period, () {
      _refresh(quiet: true);
      if (mounted && _timer != null) _startTimer();
    });
  }

  /// The long-poll's health flipped: the pending tick was armed for the other period, so arm it again — only while
  /// the timer is meant to run (paused/hidden/detached cancelled it).
  void _onChangesHealth() {
    if (mounted && _timer != null) _startTimer();
  }

  /// The chain moved: refresh NOW, history included. Never stacked: one already in flight just marks the home dirty
  /// and it refreshes once more when it ends.
  void _onLiquidChanged() {
    if (!mounted) return;
    _forceHistory = true;
    if (_refreshing > 0) {
      _dirty = true;
    } else {
      _refresh(quiet: true);
    }
  }

  // No polling while the app is in the background: the gate's read bucket is not spent for a screen nobody sees.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _timer?.cancel();
        _timer = null;
        _changes?.stop(); // and the long-poll: no connection held open for a screen nobody sees
      case AppLifecycleState.resumed:
        if (!mounted) return;
        _changes?.start();
        _startTimer();
        _refresh(quiet: true); // what changed while away shows now, not in 20 s
      case AppLifecycleState.inactive:
        break; // transient (a system dialog, the app switcher): keep polling
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _changes?.stop();
    lang.removeListener(_relines);
    _lines.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool quiet = false}) async {
    if (!quiet) setState(() => _syncing = true);
    _refreshing++;
    try {
      await widget.sdk.syncWallet(request: const breez.SyncWalletRequest());
      final info = await widget.sdk.getInfo(request: const breez.GetInfoRequest(ensureSynced: false));
      final list = await widget.sdk.listPayments(request: const breez.ListPaymentsRequest(limit: 30));
      // on-chain deposits still waiting for their confirmations: a failed read leaves null ('?'), it never hides the balance
      List<breez.DepositInfo>? deposits;
      try {
        deposits = await OnchainApi.fromSdk(widget.sdk).deposits();
      } catch (_) {
        deposits = null;
      }
      _reconcilePending();
      // the three chains at once; the Liquid rail reads our own gate (never zero on failure: the snapshot's state is the answer)
      final stableF = readStableBalances(polygon: widget.wallet.polygon, solana: widget.wallet.solana);
      final gasF = readGasBalances(polygon: widget.wallet.polygon, solana: widget.wallet.solana);
      final chain = _liquidChain;
      // the history every 3rd refresh (the first one included), the balance on every one: two devices behind one IP
      // must stay inside the gate's read bucket (app delta #5). In between, the rows already read are kept.
      final withHistory = _liquidReads++ % 3 == 0 || _forceHistory;
      _forceHistory = false;
      final liquidF = chain == null
          ? Future.value(const LiquidSnapshot('unknown', why: 'NO_KEYS'))
          // the rail NEVER holds the Lightning balance painting hostage: if our gate stalls past this, its own
          // read reports TIMEOUT as a state and the rest of the home screen still paints (review M4).
          // the chain balance + the chain's history (/chain/history); a failed history never hides the balance
          : chain.read(withHistory: withHistory).timeout(const Duration(seconds: 30), onTimeout: () => const LiquidSnapshot('unknown', why: 'TIMEOUT'));
      final (stable, gas, fresh) = await (stableF, gasF, liquidF).wait;
      // the stablecoin history is the app's own file: unreadable it simply leaves the feed without those rows
      final stableTxs = await _history.txs().catchError((_) => <StableTx>[]);
      final prev = _liquid;
      var liquid = withHistory || fresh.state != 'ok' || prev == null || prev.state != 'ok'
          ? fresh
          : LiquidSnapshot('ok', assets: fresh.assets, txs: prev.txs, hiddenTxs: prev.hiddenTxs);
      // a TRANSIENT failure (rate limit, timeout, node stale, 5xx) keeps the last good values on screen, labelled with their age
      // — for 24 h at most; any other failure stays the declared state. Display only: the send re-reads its own coins fresh.
      liquid = staleFallback(fresh: liquid, prev: prev, prevAt: _liquidAt, transient: isTransientLiquidWhy) ?? liquid;
      if (!mounted) return;
      setState(() {
        final read = info.balanceSats.toInt();
        _settling = shouldHoldZero(shown: _sats, read: read, zeroReads: _zeroReads);
        _zeroReads = _settling ? _zeroReads + 1 : 0;
        if (!_settling) _sats = read;
        _feed = mergeFeed(
          payments: list.payments,
          liquid: liquid.txs,
          // the feed shows recent activity: the file keeps everything (its own cap), the list the last [feedStableCap]
          stable: stableTxs.length > feedStableCap ? stableTxs.sublist(stableTxs.length - feedStableCap) : stableTxs,
        );
        _stable = stable;
        _gas = gas;
        _liquid = liquid;
        if (liquid.state == 'ok') _liquidAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        _deposits = deposits;
        _error = null;
        _syncing = false;
        _lines.value = _balanceLines();
      });
      if (_settling) Timer(const Duration(seconds: 4), () { if (mounted) _refresh(quiet: true); }); // look again soon, not in 20 s
      // deposits: the balance just read is the detector; a scan records the real txs behind an increase. Off the
      // critical path: it never holds the home, a failure retries on the next read, and rows it records repaint now.
      if (!_scanningDeposits) {
        _scanningDeposits = true;
        unawaited(
            detectDeposits(polygon: widget.wallet.polygon, solana: widget.wallet.solana, fresh: stable, history: _history)
                .then((n) {
                  if (n > 0 && mounted) _refresh(quiet: true);
                })
                .catchError((_) {})
                .whenComplete(() => _scanningDeposits = false),
        );
      }
      // the Liquid machine advances in the background: /tx per variant of anything verificando (the poll is
      // what confirms at >=2 conf and runs F3 after its window). Never blocks the home, never fails it.
      final lf = _liquidFlow;
      if (lf != null) unawaited(lf.poll().catchError((_) {}));
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _syncing = false;
          // a held zero cannot wait on reads that keep failing: the number is unknown now, never the old one
          if (_settling) {
            _settling = false;
            _zeroReads = 0;
            _sats = null;
            _lines.value = _balanceLines();
          }
        });
      }
    } finally {
      _refreshing--;
      // a change arrived while this one ran (its read may predate it): once more, history included, when the last ends
      if (_refreshing == 0 && _dirty && mounted) {
        _dirty = false;
        _forceHistory = true;
        unawaited(_refresh(quiet: true));
      }
    }
  }

  /// Settles the stablecoin sends left open (by this run or an earlier one): certain outcomes are told and forgotten, the rest stay.
  Future<void> _reconcilePending() async {
    if (_reconciling) return;
    _reconciling = true;
    try {
      for (final r in await _pendingStore.all()) {
        final o = await _sender.reconcile(r);
        if (o == null) continue;
        await _pendingStore.remove(r.id);
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(settledText(r, o))));
      }
      final left = await _pendingStore.all();
      if (mounted) setState(() => _pending = left);
    } catch (_) {
      // an unreadable record is not an empty one: the sender refuses new sends until it can be read
    } finally {
      _reconciling = false;
    }
  }

  Future<void> _openPending(PendingSend r) async {
    final told = await showAppSheet<String>(context, (_) => PendingSheet(record: r, sender: _sender, words: widget.words, confirmPin: () => _confirmPin(widget.lock.why('home.confirmCancel'))));
    if (told != null && mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(told)));
    await _reconcilePending();
  }

  /// The PIN again, on top of everything, for what moves money or shows the words.
  Future<bool> _confirmPin(String why) => widget.lock.confirm(context, reason: why);

  /// What is on this wallet now, for the delete confirmation: sats, USDT/USDC, and the POL/SOL kept for gas.
  List<String> _balanceLines() {
    final out = <String>[];
    out.add(_sats == null ? tr('bal.loading', {'sym': 'sats'}) : (_sats! > 0 ? '${fmtSats(_sats!)} sats' : ''));
    for (final sym in const ['USDT', 'USDC']) {
      final rows = _stable?.where((b) => b.symbol == sym || (sym == 'USDC' && b.symbol == 'USDC.e'));
      if (rows == null) {
        out.add(tr('bal.loading', {'sym': sym}));
        continue;
      }
      var sum = BigInt.zero;
      var unknown = false;
      for (final r in rows) {
        final v = r.raw;
        if (v == null) {
          unknown = true;
        } else {
          sum += v;
        }
      }
      out.add(unknown ? tr('bal.unreadable', {'sym': sym}) : (sum > BigInt.zero ? '$sym ${fmtUnits(sum, stableDecimals6)}' : ''));
    }
    for (final g in _gas ?? const <GasBalance>[]) {
      final v = g.raw;
      out.add(v == null ? tr('bal.unreadable', {'sym': g.symbol}) : (v > BigInt.zero ? '${g.symbol} ${g.text}' : ''));
    }
    // the Liquid rail: what it holds, or the state that stops us from knowing — never a silent zero on the delete screen either.
    // confirmed and pending are listed APART (the plan's never-summed rule holds here too), pending by name.
    for (final (hex, nameKey) in const [(lbtcAsset, 'liquid.lbtc'), (depixAsset, 'liquid.depix')]) {
      final sym = tr(nameKey);
      final a = _liquid?.state == 'ok' ? _liquid!.asset(hex) : null;
      out.add(switch (_liquid?.state) {
        null => tr('bal.loading', {'sym': sym}),
        'scanning' => tr('bal.loading', {'sym': sym}),
        'unknown' || 'stale' => tr('bal.unreadable', {'sym': sym}), // a stale number is not listed where funds are cut off: unreadable now
        _ when a == null || a.confirmed == BigInt.zero && a.pending == BigInt.zero => '',
        _ => [
            '$sym ${liquidAmountShort(a.confirmed)}', // always named: a pending-only line on the wipe screen still says WHICH rail (N1)
            if (a.pending > BigInt.zero) tr('liquid.pending', {'amount': liquidAmountShort(a.pending)}),
          ].join(' · '),
      });
    }
    return out.where((l) => l.isNotEmpty).toList();
  }

  Future<void> _send() async {
    final what = await showAppSheet<String>(context, (_) => const SendChooser());
    if (what == null || !mounted) return;
    if (what == 'ln') {
      await _openSendSheet();
    } else {
      await _sendStable(what == 'Polygon' ? Net.polygon : Net.solana);
    }
    _refresh(quiet: true);
  }

  Future<void> _openSendSheet({String? initial}) =>
      showSendSheet(context, sdk: widget.sdk, pending: _onchainPending, initial: initial, confirmPin: () => _confirmPin(widget.lock.why('home.confirmSend')));

  /// The sheet cannot be swiped away: a send walked away from mid-way would hide its outcome and invite a second payment.
  Future<void> _sendStable(Net net, {String? address}) async {
    // a send still open on this network comes first: sending again before it is settled can pay twice
    final open = _pending.where((r) => r.net == net.name).firstOrNull;
    if (open != null) return _openPending(open);
    await showAppSheet<bool>(
      context,
      (_) => StableSendSheet(
        net: net,
        from: net == Net.polygon ? widget.wallet.polygon : widget.wallet.solana,
        words: widget.words,
        balances: _stable,
        initialAddress: address,
        sender: _sender,
        confirmPin: () => _confirmPin(widget.lock.why('home.confirmSend')),
      ),
      dismissible: false,
    );
  }

  // ---------------------------------------------------------------- Liquid sends (P7)

  /// Start/launch: let the machine decide about every intent still verificando. What it cannot decide
  /// without the user (R6-nit: never re-POST an unacknowledged hex alone) comes back as ids — the card
  /// asks about each. Failures leave the records untouched: the next refresh polls, the next start resumes.
  Future<void> _liquidResume() async {
    final f = _liquidFlow;
    if (f == null) return;
    try {
      final asks = await f.resume();
      if (mounted && asks.isNotEmpty) setState(() => _liquidAsks = asks);
    } catch (_) {}
  }

  Future<void> _askLiquid(String id) async {
    final f = _liquidFlow;
    if (f == null) return;
    final again = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('ls.askTitle')),
        content: Text(tr('ls.askBody')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('main.retry'))),
        ],
      ),
    );
    setState(() => _liquidAsks = _liquidAsks.where((x) => x != id).toList());
    try {
      await f.answerAsk(id, resend: again ?? false); // yes re-POSTs the EXACT written hex; no leaves the record verificando
    } catch (_) {}
    if (mounted) _refresh(quiet: true);
  }

  Future<void> _sendLiquid(String asset) async {
    final f = _liquidFlow;
    if (f == null) return;
    await showAppSheet<bool>(
      context,
      (_) => LiquidSendSheet(flow: f, balances: _liquid, initialAsset: asset, confirmPin: () => _confirmPin(widget.lock.why('home.confirmSend'))),
      dismissible: false,
    );
    if (mounted) _refresh(quiet: true);
  }

  Future<void> _receive() async {
    final what = await showAppSheet<String>(context, (_) => const ReceiveChooser());    if (what == null || !mounted) return;
    if (what == 'ln') {
      final got = await showAppSheet<int>(context, (_) => ReceiveSheet(sdk: widget.sdk));
      _refresh(quiet: true);
      if (got != null && mounted) _celebrate(got);
    } else {
      final a = switch (what) {
        'Polygon' => widget.wallet.polygon,
        'Solana' => widget.wallet.solana,
        // index 0 (m/84'/1776'/0'/0/0), DERIVED here from the words — the one key the send path holds, for a wallet
        // chain and a shop chain alike. No request: the QR and the copy never wait on the gate (app delta #5).
        'Liquid' => widget.wallet.liquid,
        _ => null, // an unknown rail shows nothing rather than the wrong address
      };
      if (a == null) return;
      await showAppSheet<void>(context, (_) => StableReceive(network: what, address: a));
      _refresh(quiet: true);
    }
  }

  static final _evm = RegExp(r'^(ethereum:|polygon:)?0x[0-9a-fA-F]{40}', caseSensitive: false);
  static final _sol = RegExp(r'^(solana:)?[1-9A-HJ-NP-Za-km-z]{32,44}$');

  /// The main QR button: a Lightning invoice, voucher or address opens the send sheet already read;
  /// a stablecoin address opens the USDT/USDC send for its network (a 0x address is Polygon here: the sheet says so before sending).
  Future<void> _scan() async {
    final code = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const ScanPage()));
    if (code == null || !mounted) return;
    final t = code.trim();
    if (_evm.hasMatch(t) || (_sol.hasMatch(t) && !t.toLowerCase().startsWith('ln'))) {
      await _sendStable(_evm.hasMatch(t) ? Net.polygon : Net.solana, address: t);
      _refresh(quiet: true);
      return;
    }
    await _openSendSheet(initial: t);
    _refresh(quiet: true);
  }

  void _celebrate(int sats) {
    showDialog<void>(
      context: context,
      barrierColor: C.voidBg.withValues(alpha: .92),
      builder: (ctx) {
        Timer(const Duration(seconds: 4), () {
          if (ctx.mounted) Navigator.of(ctx).maybePop();
        });
        return GestureDetector(
          onTap: () => Navigator.of(ctx).pop(),
          child: Material(
            color: Colors.transparent,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 96,
                    height: 96,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: C.success.withValues(alpha: .15),
                      border: Border.all(color: C.success, width: 2),
                      boxShadow: [BoxShadow(color: C.success.withValues(alpha: .4), blurRadius: 40)],
                    ),
                    child: const Icon(Icons.arrow_downward, size: 44, color: C.success),
                  ),
                  const SizedBox(height: 24),
                  Text(tr('home.received'), style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 12),
                  Text(
                    '+${fmtSats(sats)} sats',
                    style: const TextStyle(fontFamily: monoFamily, fontSize: 48, fontWeight: FontWeight.w700, color: C.primaryLight),
                  ),
                  const SizedBox(height: 28),
                  Text(tr('home.tapClose'), style: const TextStyle(color: C.muted, fontSize: 13)),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Backdrop(
        child: SafeArea(
          child: Column(
            children: [
              SizedBox(
                height: 56,
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.menu, color: C.textSec),
                      onPressed: () {
                        _refresh(quiet: true); // fresh balances for the delete screen
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => WalletInfoPage(
                              wallet: widget.wallet,
                              words: widget.words,
                              version: widget.version,
                              lock: widget.lock,
                              ops: widget.ops,
                              balanceLines: _lines,
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
              BtcBalance(sats: _sats, syncing: _syncing || _settling, deposits: _deposits),
              StableCard(balances: _stable),
              _GasCard(balances: _gas),
              LiquidCard(snapshot: _liquid, onSend: _liquidFlow == null ? null : _sendLiquid),
              for (final id in _liquidAsks)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _askLiquid(id),
                    child: Panel(
                      child: Row(
                        children: [
                          const Icon(Icons.help, color: C.warn, size: 18),
                          const SizedBox(width: 10),
                          Expanded(child: Text(tr('ls.askTitle'), style: const TextStyle(fontSize: 13, color: C.warn))),
                        ],
                      ),
                    ),
                  ),
                ),
              for (final r in _pending) _PendingNotice(r, onTap: () => _openPending(r)),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: C.warn, fontSize: 12)),
                ),
              const SizedBox(height: 12),
              Expanded(
                child: RefreshIndicator(
                  color: C.primaryLight,
                  backgroundColor: C.surface,
                  onRefresh: _refresh,
                  child: _feed.isEmpty
                      ? ListView(
                          children: [
                            const SizedBox(height: 80),
                            Center(
                              child: Column(
                                children: [
                                  Text(_syncing ? tr('home.syncing') : tr('home.empty'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                                  const SizedBox(height: 8),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 40),
                                    child: Text(
                                      tr('home.emptyHint'),
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(color: C.muted, fontSize: 14),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          itemCount: _feed.length,
                          itemBuilder: (_, i) => switch (_feed[i]) {
                            SdkFeed(:final payment) => _PaymentRow(payment),
                            LiquidFeed(:final tx) => _ChainTxRow(
                                inbound: tx.amountSat >= BigInt.zero,
                                iconPath: tx.asset == lbtcAsset
                                    ? 'assets/icons/liquid_lbtc.png'
                                    : tx.asset == depixAsset
                                    ? 'assets/icons/depix.png'
                                    : 'assets/icons/bitcoin.png', // an asset the gate could not name: never drawn as one of ours
                                amountText: '${tx.amountSat >= BigInt.zero ? '+' : '−'}${liquidAmountShort(tx.amountSat.abs())}',
                                ts: tx.time,
                                note: tx.pending ? tr('liquid.pendingShort') : null,
                              ),
                            StableFeed(:final tx) => _ChainTxRow(
                                inbound: tx.dir == 'in',
                                iconPath: 'assets/icons/${tx.symbol.startsWith('USDC') ? 'usdc' : 'usdt'}.png',
                                amountText: '${tx.dir == 'in' ? '+' : '−'}${fmtUnits(BigInt.parse(tx.amount), stableDecimals6)}',
                                ts: tx.tsMs ~/ 1000,
                                note: switch (tx.status) {
                                  'pending' => tr('tx.processing'),
                                  'returned' => tr('tx.returned'),
                                  _ => null,
                                },
                                voided: tx.status == 'returned',
                              ),
                          },
                        ),
                ),
              ),
              _BottomBar(onSend: _send, onScan: _scan, onReceive: _receive),
            ],
          ),
        ),
      ),
    );
  }
}

String _ago(int ts) {
  final s = DateTime.now().millisecondsSinceEpoch ~/ 1000 - ts;
  if (s < 60) return tr('time.now');
  if (s < 3600) return tr('time.min', {'n': s ~/ 60});
  if (s < 86400) return tr('time.h', {'n': s ~/ 3600});
  if (s < 86400 * 30) return tr('time.d', {'n': s ~/ 86400});
  return tr('time.mo', {'n': s ~/ (86400 * 30)});
}

class _PaymentRow extends StatelessWidget {
  const _PaymentRow(this.p);
  final breez.Payment p;
  @override
  Widget build(BuildContext context) {
    final recv = p.paymentType == breez.PaymentType.receive;
    final color = recv ? C.success : C.electric;
    final failed = p.status == breez.PaymentStatus.failed;
    final pending = p.status == breez.PaymentStatus.pending;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(color: color.withValues(alpha: .15), borderRadius: BorderRadius.circular(12)),
            child: Icon(recv ? Icons.arrow_downward : Icons.arrow_upward, color: color, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(recv ? tr('tx.in') : tr('tx.out'), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
                    const SizedBox(width: 4),
                    p.method == breez.PaymentMethod.deposit || p.method == breez.PaymentMethod.withdraw
                        ? Image.asset('assets/icons/bitcoin.png', width: 14, height: 14)
                        : const Icon(Icons.bolt, size: 14, color: C.muted),
                    if (pending) ...[
                      const SizedBox(width: 6),
                      Container(width: 6, height: 6, decoration: const BoxDecoration(color: C.warn, shape: BoxShape.circle)),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    _ago(p.timestamp.toInt()),
                    if (!recv && p.fees > BigInt.zero) tr('tx.fee', {'fee': p.fees}),
                    if (pending) tr('tx.processing'),
                    if (failed) tr('tx.failed'),
                  ].join(' · '),
                  style: const TextStyle(fontSize: 12, color: C.muted),
                ),
              ],
            ),
          ),
          Text(
            '${recv ? '+' : '−'}${fmtSats(p.amount.toInt())}',
            style: TextStyle(
              fontFamily: monoFamily,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: failed ? C.muted : color,
              decoration: failed ? TextDecoration.lineThrough : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// A row of the unified list for the rails the SDK does not know: Liquid (L-BTC, DePix) and the stablecoin history.
/// The same visual language as [_PaymentRow]: direction, the asset's icon, time and state, the signed amount.
class _ChainTxRow extends StatelessWidget {
  const _ChainTxRow({required this.inbound, required this.iconPath, required this.amountText, required this.ts, this.note, this.voided = false});
  final bool inbound;
  final String iconPath;
  final String amountText;

  /// Unix seconds, or null when the source gave none: shown without a time, never a fake one.
  final int? ts;
  final String? note;

  /// Failed or returned: muted and struck through, like a failed SDK payment.
  final bool voided;

  @override
  Widget build(BuildContext context) {
    final color = inbound ? C.success : C.electric;
    final sub = [if (ts != null) _ago(ts!), ?note].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(color: color.withValues(alpha: .15), borderRadius: BorderRadius.circular(12)),
            child: Icon(inbound ? Icons.arrow_downward : Icons.arrow_upward, color: color, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(inbound ? tr('tx.in') : tr('tx.out'), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
                    const SizedBox(width: 4),
                    Image.asset(iconPath, width: 14, height: 14),
                  ],
                ),
                if (sub.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(sub, style: const TextStyle(fontSize: 12, color: C.muted)),
                ],
              ],
            ),
          ),
          Text(
            amountText,
            style: TextStyle(
              fontFamily: monoFamily,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: voided ? C.muted : color,
              decoration: voided ? TextDecoration.lineThrough : null,
            ),
          ),
        ],
      ),
    );
  }
}

class _BottomBar extends StatelessWidget {
  const _BottomBar({required this.onSend, required this.onScan, required this.onReceive});
  final VoidCallback onSend;
  final VoidCallback onScan;
  final VoidCallback onReceive;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
    decoration: BoxDecoration(
      color: C.surface.withValues(alpha: .85),
      border: const Border(top: BorderSide(color: C.border)),
    ),
    child: Row(
      children: [
        Expanded(
          child: GradientButton(label: tr('btn.send'), icon: Icons.arrow_upward, colors: const [C.electric, Color(0xFF0099CC)], onPressed: onSend),
        ),
        if (scanAvailable) ...[
          const SizedBox(width: 10),
          Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: onScan,
              child: Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(border: Border.all(color: C.primaryLight, width: 1.5), borderRadius: BorderRadius.circular(12)),
                child: const Icon(Icons.qr_code_scanner, color: C.primaryLight, size: 26),
              ),
            ),
          ),
        ],
        const SizedBox(width: 10),
        Expanded(
          child: GradientButton(label: tr('btn.receive'), icon: Icons.arrow_downward, colors: const [C.success, Color(0xFF059669)], onPressed: onReceive),
        ),
      ],
    ),
  );
}

/// POL and SOL under the stablecoins: the gas the user pays for a USDT/USDC send on each network.
class _GasCard extends StatelessWidget {
  const _GasCard({required this.balances});
  final List<GasBalance>? balances;

  @override
  Widget build(BuildContext context) {
    Widget cell(String symbol, String icon) {
      final b = balances?.where((g) => g.symbol == symbol).firstOrNull;
      return Expanded(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Image.asset('assets/icons/$icon.png', width: 18, height: 18),
            const SizedBox(width: 6),
            Text(tr('gas.label', {'symbol': symbol}), style: const TextStyle(fontSize: 12, color: C.muted)),
            const SizedBox(width: 6),
            Text(b == null ? '...' : b.text, style: const TextStyle(fontFamily: monoFamily, fontSize: 13, fontWeight: FontWeight.w600, color: C.textSec)),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Panel(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        child: Row(children: [cell('POL', 'polygon'), Container(width: 1, height: 18, color: C.border), cell('SOL', 'solana')]),
      ),
    );
  }
}

/// An open stablecoin send, on the home screen until its outcome is certain.
class _PendingNotice extends StatelessWidget {
  const _PendingNotice(this.record, {required this.onTap});
  final PendingSend record;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
    child: InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Panel(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        child: Row(
          children: [
            const Icon(Icons.hourglass_top, size: 18, color: C.warn),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                tr('home.openSend', {'amount': pendingAmount(record), 'net': pendingNetName(record)}),
                style: const TextStyle(color: C.warn, fontSize: 13),
              ),
            ),
            const Icon(Icons.chevron_right, size: 18, color: C.muted),
          ],
        ),
      ),
    ),
  );
}
