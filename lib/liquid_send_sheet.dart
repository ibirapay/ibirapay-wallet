// P7 slice 5 — the "Enviar" sheet for the Liquid rails. It adds NO money decision of its own: the
// decoder (§5), the selection (§4) and the intent machine (PR#23) are all reviewed code reached through
// LiquidSendFlow. The sheet's contract is only: quote BEFORE the confirmation sheet so it shows exactly
// what submit will sign (the quote's plan is what the FFI receives), run the PIN, then render the
// machine's state tokens as text — every string through tr(), per the i18n gate.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'i18n.dart';
import 'liquid_balances.dart';
import 'liquid_send_flow.dart';
import 'liquid_send_policy.dart' show liquidFeeCapSat;
import 'send_sheet.dart' show ScanPage, scanAvailable;
import 'stable_send.dart' show SendError;
import 'theme.dart';

enum _Step { form, confirm, busy, done }

/// The asset a Liquid send can pay with — exactly the two rails the home screen shows, by exact hex (§P7).
const _rails = [(lbtcAsset, 'L-BTC', 'liquid.fullLbtc'), (depixAsset, 'DePix', 'liquid.fullDepix')];

class LiquidSendSheet extends StatefulWidget {
  const LiquidSendSheet({super.key, required this.flow, required this.balances, this.initialAddress, this.initialAsset, required this.confirmPin});

  /// The app's one flow (its store is what remembers an in-flight intention).
  final LiquidSendFlow flow;
  final LiquidSnapshot? balances;
  final String? initialAddress;

  /// The rail the user tapped "Enviar" on, if any — a chip choice, nothing more.
  final String? initialAsset;
  final Future<bool> Function() confirmPin;

  @override
  State<LiquidSendSheet> createState() => _LiquidSendSheetState();
}

class _LiquidSendSheetState extends State<LiquidSendSheet> {
  final _to = TextEditingController();
  final _amount = TextEditingController();
  _Step _step = _Step.form;
  String _asset = lbtcAsset;
  LiquidQuote? _quote;
  LiquidFlowResult? _result;
  String? _error;
  bool _working = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialAsset != null && _rails.any((r) => r.$1 == widget.initialAsset)) _asset = widget.initialAsset!;
    if (widget.initialAddress != null) _apply(_to, widget.initialAddress!);
  }

  @override
  void dispose() {
    _to.dispose();
    _amount.dispose();
    super.dispose();
  }

  BigInt? _bal(String hex) => widget.balances?.state == 'ok' ? widget.balances!.asset(hex)?.confirmed : null;
  String _symOf(String asset) => asset == lbtcAsset ? 'L-BTC' : 'DePix';
  String get _sym => _symOf(_asset);

  /// assetid/amount from the LAST URI applied (§5). One fresh input clears them — a bad QR must not
  /// haunt the next valid address — and a malformed escape is a refused input, never a throw.
  String? _uriAsset;
  String? _unknownUriAsset;

  /// §5: a `liquidnetwork:` URI may carry assetid and amount. The address is what goes in the field;
  /// assetid picks the rail (and is remembered to demand the match), amount only pre-fills.
  void _apply(TextEditingController field, String raw) {
    var s = raw.trim();
    _uriAsset = null;
    _unknownUriAsset = null;
    String? assetId;
    String? amount;
    if (s.toLowerCase().startsWith('liquidnetwork:')) {
      final rest = s.substring('liquidnetwork:'.length);
      final q = rest.indexOf('?');
      s = q < 0 ? rest : rest.substring(0, q);
      for (final p in (q < 0 ? const <String>[] : rest.substring(q + 1).split('&'))) {
        final kv = p.split('=');
        if (kv.length != 2) continue;
        if (kv[0] == 'assetid') assetId = kv[1].toLowerCase();
        if (kv[0] == 'amount') {
          try {
            amount = Uri.decodeComponent(kv[1]);
          } on FormatException {
            _unknownUriAsset = '?'; // a malformed URI is refused on Continue; the sheet never crashes on one
          }
        }
      }
    }
    if (assetId != null) {
      if (assetId == lbtcAsset || assetId == depixAsset) {
        _asset = assetId;
        _uriAsset = assetId;
      } else {
        _unknownUriAsset = assetId; // an asset we have no rail for: refused on Continue, never guessed into one
      }
    }
    if (amount != null) _amount.text = amount;
    field.text = s;
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if (d?.text != null) setState(() => _apply(_to, d!.text!));
  }

  Future<void> _scan() async {
    final v = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const ScanPage()));
    if (v != null && mounted) setState(() => _apply(_to, v));
  }

  Future<void> _continue() async {
    final BigInt amount;
    try {
      amount = parseLiquidAmount(_amount.text);
    } on SendError catch (e) {
      setState(() => _error = e.message);
      return;
    }
    if (_unknownUriAsset != null) {
      setState(() => _error = tr('ls.addrBad')); // the QR asked for an asset this wallet has no rail for
      return;
    }
    if (_uriAsset != null && _uriAsset != _asset) {
      setState(() => _error = tr('ls.uriOtherAsset'));
      return;
    }
    setState(() {
      _working = true;
      _error = null;
    });
    final r = await widget.flow.quote(payAsset: _asset, targetSat: amount, recipient: _to.text.trim());
    if (!mounted) return;
    setState(() {
      _working = false;
      if (r.q == null) {
        _error = _why(r.why!);
      } else {
        _quote = r.q;
        _step = _Step.confirm;
      }
    });
  }

  /// The flow names reasons as tokens; the sheet turns each one into its message (§5: the specific
  /// messages are the point — "é Bitcoin, não Liquid" is the one that saves money).
  String _why(String why) {
    if (why.startsWith('ADDRESS:')) return _addrMsg(why.substring(8));
    return switch (why) {
      'UTXOS' => tr('ls.gateDown'),
      'SELECT:SALDO_INSUFICIENTE' => tr('ls.lowBalance'),
      'SELECT:LBTC_NAO_COBRE_FEE' => tr('ls.noFeeLbtc'), // the plan asks for exactly this one spelled out
      'SELECT:FEE_ACIMA_TETO' => tr('ls.feeCap'),
      'SELECT:MUITAS_MOEDAS' => tr('ls.tooManyCoins'),
      _ => tr('ls.selectFail'),
    };
  }

  String _addrMsg(String why) => switch (why) {
      'LEGADO:BITCOIN' || 'REDE:BITCOIN' || 'REDE:BITCOIN_TESTNET' || 'REDE:BITCOIN_REGTEST' => tr('ls.addrBitcoin'),
      'REDE:LIQUID_UNCONFIDENTIAL' || 'REDE:LIQUID_TESTNET_UNCONFIDENTIAL' || 'REDE:ELEMENTS_REGTEST_UNCONFIDENTIAL' => tr('ls.addrLegacy'),
      'LEGADO:LIQUID' => tr('ls.addrLegacy'),
      'REDE:LIQUID_TESTNET' || 'REDE:ELEMENTS_REGTEST' => tr('ls.addrOtherNet'),
      'RAIO' => tr('ls.addrLightning'),
      _ => tr('ls.addrBad'),
    };

  bool _asking = false;

  Future<void> _send() async {
    final q = _quote;
    if (q == null || _step != _Step.confirm || _asking) return;
    _asking = true;
    final ok = await widget.confirmPin();
    _asking = false;
    if (!ok || !mounted) return;
    setState(() => _step = _Step.busy);
    final r = await widget.flow.send(q);
    if (mounted) {
      setState(() {
        _result = r;
        _step = _Step.done;
      });
    }
  }

  /// The user answered the ASK (R6-nit): yes re-POSTs the EXACT written hex through the flow — the sheet
  /// never builds or re-sends anything itself.
  Future<void> _answerAsk(bool resend) async {
    final id = _result?.detail;
    if (id == null) return Navigator.pop(context, true);
    if (!resend) return Navigator.pop(context, true); // 'no' closes: the record stays verificando, and the next resume asks again
    setState(() => _step = _Step.busy);
    final r = await widget.flow.answerAsk(id, resend: resend);
    if (mounted) {
      setState(() {
        _result = r;
        _step = _Step.done;
      });
    }
  }

  String _railName(String hex) => tr(_rails.firstWhere((r) => r.$1 == hex).$3);

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _step != _Step.busy,
    child: switch (_step) {
      _Step.form => _form(),
      _Step.confirm => _confirm(),
      _Step.busy => _busy(),
      _Step.done => _done(),
    },
  );

  Widget _form() {
    final bal = _bal(_asset);
    return Column(
      children: [
        SheetTitle(tr('ls.title'), Icons.arrow_upward),
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          children: [
            for (final (hex, label, _) in _rails)
              ChoiceChip(
                label: Text(label),
                // a quote in flight is FORZEN state: switching the rail mid-quote would make the
                // confirmation describe one asset while the quote was built for another.
                selected: hex == _asset,
                onSelected: _working ? null : (_) => setState(() => _asset = hex),
                selectedColor: C.primary.withValues(alpha: .25),
                backgroundColor: C.dark,
                side: BorderSide(color: hex == _asset ? C.primaryLight : C.border),
                labelStyle: const TextStyle(color: Colors.white),
              ),
          ],
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _to,
          readOnly: _working, // a quote in flight is FORZEN: an edit after Continue would be silently ignored by the old quote
          minLines: 2,
          maxLines: 3,
          // typing a new address by hand ends any URI's claim about assetid (finding 8: one bad QR must
          // not haunt the next valid input; _apply sets text programmatically and is not caught here).
          onChanged: (_) => setState(() {
            _uriAsset = null;
            _unknownUriAsset = null;
          }),
          style: const TextStyle(fontFamily: monoFamily, fontSize: 13),
          decoration: InputDecoration(hintText: tr('ls.address')),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(child: OutlineButton(label: tr('common.paste'), icon: Icons.content_paste, onPressed: _working ? null : _paste)),
            if (scanAvailable) ...[
              const SizedBox(width: 10),
              Expanded(child: OutlineButton(label: tr('common.scan'), icon: Icons.qr_code_scanner, onPressed: _working ? null : _scan)),
            ],
          ],
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _amount,
          readOnly: _working,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          style: const TextStyle(fontFamily: monoFamily, fontSize: 24, fontWeight: FontWeight.w600),
          decoration: InputDecoration(hintText: tr('common.amount'), suffixText: _sym),
        ),
        const SizedBox(height: 8),
        Text(
          bal == null ? tr('sts.balance', {'v': '...'}) : tr('sts.balance', {'v': '${liquidAmount(bal)} $_sym'}),
          style: const TextStyle(color: C.muted, fontSize: 12),
        ),
        if (_asset == depixAsset)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(tr('ls.feeDepix'), style: const TextStyle(color: C.muted, fontSize: 12)),
          ),
        if (_error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(_error!, style: const TextStyle(color: C.warn, fontSize: 13))),
        const SizedBox(height: 16),
        GradientButton(label: _working ? tr('sts.consulting') : tr('common.continue'), onPressed: _working ? null : _continue),
        const SizedBox(height: 8),
        TextButton(onPressed: _working ? null : () => Navigator.pop(context, false), child: Text(tr('common.cancel'), style: const TextStyle(color: C.muted))),
      ],
    );
  }

  Widget _confirm() {
    final q = _quote!;
    final sel = q.selected;
    // EVERYTHING here renders from the quote — never from the mutable form state (§4: the confirmation
    // shows exactly what submit will sign). The fee line is the quote's estimate; the fee may legally
    // grow up to the absolute cap (the one §4 shows as the authorized maximum), never beyond it.
    final sym = _symOf(q.payAsset);
    final cap = BigInt.from(liquidFeeCapSat);
    return Column(
      children: [
        Text(tr('send.youWillSend'), style: const TextStyle(color: C.textSec, fontSize: 14)),
        const SizedBox(height: 6),
        Text('${liquidAmount(q.targetSat)} $sym', style: const TextStyle(fontFamily: monoFamily, fontSize: 34, fontWeight: FontWeight.w700)),
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(color: C.primary.withValues(alpha: .12), border: Border.all(color: C.primaryLight), borderRadius: BorderRadius.circular(12)),
          child: Text(_railName(q.payAsset), textAlign: TextAlign.center, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _liquidBlue)),
        ),
        const SizedBox(height: 14),
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('common.to'), style: const TextStyle(color: C.textSec, fontSize: 14)),
              const SizedBox(height: 6),
              _AddressText(q.recipient),
              const Divider(height: 20),
              RowKV(tr('send.networkFee'), '${liquidAmount(sel.feeSat)} L-BTC'),
              RowKV(tr('ls.feeUpTo'), '${liquidAmount(cap)} L-BTC'), // the §4 absolute maximum, the form the user authorizes
              if (q.payAsset == lbtcAsset) RowKV(tr('ls.totalUpTo'), '${liquidAmount(q.targetSat + cap)} L-BTC', strong: true),
            ],
          ),
        ),
        if (q.payAsset == depixAsset)
          Padding(padding: const EdgeInsets.only(top: 10), child: Text(tr('ls.feeDepix'), style: const TextStyle(color: C.warn, fontSize: 13))),
        const SizedBox(height: 10),
        Text(tr('ls.warn'), textAlign: TextAlign.center, style: const TextStyle(color: C.warn, fontSize: 12)),
        const SizedBox(height: 16),
        GradientButton(label: tr('btn.send'), colors: const [C.electric, Color(0xFF0099CC)], onPressed: _send),
        const SizedBox(height: 8),
        TextButton(onPressed: () => setState(() => _step = _Step.form), child: Text(tr('scan.back'), style: const TextStyle(color: C.muted))),
      ],
    );
  }

  Widget _busy() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 48),
    child: Column(
      children: [
        const SizedBox(width: 72, height: 72, child: CircularProgressIndicator(strokeWidth: 3, color: C.primaryLight)),
        const SizedBox(height: 24),
        Text(tr('send.sending'), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
      ],
    ),
  );

  Widget _done() {
    final r = _result!;
    final (IconData icon, Color color, String title, String body) = switch (r.state) {
      'sent' => (Icons.hourglass_top, C.warn, tr('ls.acceptedTitle'), tr('ls.acceptedBody')),
      // never call an unacknowledged send "accepted" (R3-6): the record exists and the machine keeps
      // verifying — the honest message is that the network has not answered yet.
      'verificando' => (Icons.hourglass_top, C.warn, tr('ls.unresolvedTitle'), tr('ls.unresolvedBody')),
      'refused' => (Icons.close, C.warn, tr('ls.refusedTitle'), tr('ls.refusedBody')),
      'build_failed' => (Icons.close, C.warn, tr('ls.refusedTitle'), tr('ls.buildBody', {'e': r.detail ?? '?'})),
      'gasta_fora' => (
          Icons.close,
          C.warn,
          r.detail == null ? tr('ls.gastaTitleNoId') : tr('ls.gastaTitle', {'id': r.detail!}),
          // only an OWNED, proven spender lets us say "our send" — otherwise the honest possibility is
          // another wallet with the same seed, and hiding that is how a stolen seed gets missed (finding 4).
          r.detail == null ? tr('ls.gastaBodyNoOwner') : tr('ls.gastaBody'),
        ),
      'closed' => (Icons.close, C.warn, tr('ls.closedTitle'), tr('ls.closedBody')),
      'retry_later' => (Icons.close, C.warn, tr('ls.retryLaterTitle'), tr('ls.retryLaterBody')),
      'ask' => (Icons.help, C.warn, tr('ls.askTitle'), tr('ls.askBody')),
      _ => (Icons.close, C.warn, tr('ls.refusedTitle'), ''),
    };
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color.withValues(alpha: .15), border: Border.all(color: color, width: 2)),
            child: Icon(icon, size: 36, color: color),
          ),
          const SizedBox(height: 20),
          Text(title, textAlign: TextAlign.center, style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: color == C.success ? C.primaryLight : color)),
          const SizedBox(height: 10),
          Text(body, textAlign: TextAlign.center, style: const TextStyle(color: C.textSec, fontSize: 14)),
          const SizedBox(height: 20),
          if (r.state == 'ask')
            Column(
              children: [
                GradientButton(label: tr('main.retry'), onPressed: () => _answerAsk(true)),
                const SizedBox(height: 8),
                TextButton(onPressed: () => _answerAsk(false), child: Text(tr('common.cancel'), style: const TextStyle(color: C.muted))),
              ],
            )
          else
            GradientButton(label: tr('common.done'), onPressed: () => Navigator.pop(context, true)),
        ],
      ),
    );
  }
}

const _liquidBlue = Color(0xFF4E9FEE); // the rail's own blue, as on the home card — not Bitcoin-orange

/// The whole address, first and last 6 characters accented (the same trick the stable sheet uses): the
/// part a look-alike address cannot fake cheaply. The re-encode check of §5 ran in the decoder BEFORE
/// this sheet ever showed — this is the human half of the same comparison.
class _AddressText extends StatelessWidget {
  const _AddressText(this.address);
  final String address;
  @override
  Widget build(BuildContext context) {
    const mono = TextStyle(fontFamily: monoFamily, fontSize: 14, color: C.textSec);
    const bold = TextStyle(fontFamily: monoFamily, fontSize: 14, color: C.primaryLight, fontWeight: FontWeight.w700);
    return SelectableText.rich(
      TextSpan(
        children: [
          TextSpan(text: address.substring(0, 6), style: bold),
          TextSpan(text: address.substring(6, address.length - 6), style: mono),
          TextSpan(text: address.substring(address.length - 6), style: bold),
        ],
      ),
    );
  }
}
