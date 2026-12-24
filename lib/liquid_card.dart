// The Liquid card on the home screen: L-BTC and DePix read through our own gate (liquid_balances.dart).
// Fail-closed, like the rest of the app: the node not having finished watching is a SHOWN STATE ("buscando
// pagamentos"), an unreadable rail is '?', and < 2 confirmations is "aguardando confirmação" — never summed in.
// After a TRANSIENT read failure the last good values show as 'stale', with their age under the rail (the snapshot says which).
// Names per the plan: "Bitcoin na Liquid (L-BTC)" and "DePix"; no Bitcoin-orange for L-BTC, the rail's own blue.
import 'package:flutter/material.dart';

import 'i18n.dart';
import 'liquid_balances.dart';
import 'theme.dart';

const _liquidBlue = Color(0xFF4E9FEE);

String _assetLabel(String? hex) {
  if (hex == lbtcAsset) return 'L-BTC';
  if (hex == depixAsset) return 'DePix';
  return '?'; // an asset the gate could not name is shown as unknown, never guessed to be one of ours
}

class LiquidCard extends StatefulWidget {
  const LiquidCard({super.key, required this.snapshot, this.onSend});
  final LiquidSnapshot? snapshot;

  /// Opens the send sheet for this rail (the P7 "Enviar" entry); null while the wallet cannot send (no blinder).
  final void Function(String assetHex)? onSend;
  @override
  State<LiquidCard> createState() => _LiquidCardState();
}

class _LiquidCardState extends State<LiquidCard> {
  bool _open = false;

  static const _rails = [(lbtcAsset, 'liquid.lbtc', 'liquid.fullLbtc'), (depixAsset, 'liquid.depix', 'liquid.fullDepix')];

  // in state ok an asset the gate did not list is ZERO (the gate only lists assets that have UTXOs — an empty
  // wallet is a real answer, not '?'); unreadable states never reach here, the switch in _cell shows the state.
  String _show(LiquidAsset? a) => liquidAmountShort(a?.confirmed ?? BigInt.zero);

  // Official brand icons per ASSET ID (never by name): L-BTC and DePix ship as assets; anything the
  // gate could name but we do not brand keeps the neutral drop, same fail-closed spirit as the label.
  Widget _railIcon(String hex) => switch (hex) {
        lbtcAsset => Image.asset('assets/icons/liquid_lbtc.png', width: 20, height: 20),
        depixAsset => Image.asset('assets/icons/depix.png', width: 20, height: 20),
        _ => const Icon(Icons.water_drop, color: _liquidBlue, size: 20),
      };

  Widget _cell(String hex, String nameKey) {
    final snap = widget.snapshot;
    final a = snap?.state == 'ok' || snap?.state == 'stale' ? snap!.asset(hex) : null; // stale = the last good values, same rules as ok
    // a rail that cannot be read shows its state, never a number: '...' while never read, the scanning text while the
    // node watches, '?' when the gate refused or was unreachable.
    final text = switch (snap?.state) {
      null => '...',
      'scanning' => tr('liquid.scanning'),
      'unknown' => '?',
      _ => _show(a),
    };
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _open = !_open),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    _railIcon(hex),
                    const SizedBox(width: 8),
                    Text(tr(nameKey), style: const TextStyle(fontSize: 13, color: C.textSec)),
                    const SizedBox(width: 8),
                    Text(text, key: Key('liquid-$hex'), style: TextStyle(fontFamily: monoFamily, fontSize: 14, fontWeight: FontWeight.w600, color: snap?.state == 'scanning' ? C.muted : null)),
                  ],
                ),
                // pending (< 2 conf) is SEEN but never summed: an hourglass on the rail that has it.
                if (a != null && a.pending > BigInt.zero) ...[
                  const SizedBox(height: 2),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.hourglass_top, size: 11, color: C.warn),
                      const SizedBox(width: 4),
                      Text(liquidAmountShort(a.pending), key: Key('liquid-pending-$hex'), style: const TextStyle(fontFamily: monoFamily, fontSize: 11, color: C.warn)),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  // the age of a stale read, as the history's "ago" (minutes, hours, days); under a minute reads "1 min", never "now" (it IS old)
  String _age(int ts) {
    final s = DateTime.now().millisecondsSinceEpoch ~/ 1000 - ts;
    if (s < 3600) return tr('time.min', {'n': s < 60 ? 1 : s ~/ 60});
    if (s < 86400) return tr('time.h', {'n': s ~/ 3600});
    return tr('time.d', {'n': s ~/ 86400});
  }

  String _ago(int ts) {
    final s = DateTime.now().millisecondsSinceEpoch ~/ 1000 - ts;
    if (s < 3600) return tr('time.now');
    if (s < 86400) return tr('time.h', {'n': s ~/ 3600});
    if (s < 86400 * 30) return tr('time.d', {'n': s ~/ 86400});
    return tr('time.mo', {'n': s ~/ (86400 * 30)});
  }

  Widget _detail(String hex, String fullKey) {
    final a = widget.snapshot!.asset(hex);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Divider(height: 1, color: C.border),
          const SizedBox(height: 8),
          Row(
            children: [
              Text(tr(fullKey), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              const Spacer(),
              Text(_show(a), style: const TextStyle(fontFamily: monoFamily, fontSize: 14, fontWeight: FontWeight.w600)),
            ],
          ),
          if (a != null && a.pending > BigInt.zero)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(tr('liquid.pending', {'amount': liquidAmountShort(a.pending)}), style: const TextStyle(fontSize: 12, color: C.warn)),
            ),
          if (widget.onSend != null) ...[
            const SizedBox(height: 8),
            OutlineButton(label: tr('liquid.send'), icon: Icons.arrow_upward, onPressed: () => widget.onSend!(hex)),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final snap = widget.snapshot;
    final txs = snap?.state == 'ok' ? snap!.txs : null; // null: never opened, or the history could not be read (M2)
    final hidden = txs == null ? 0 : snap!.hiddenTxs; // txs left out because an output could not be opened (delta #5)
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
      child: Panel(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        child: Column(
          children: [
            Row(children: [_cell(lbtcAsset, 'liquid.lbtc'), Container(width: 1, height: 24, color: C.border), _cell(depixAsset, 'liquid.depix')]),
            // the last good values after a transient failure: how old they are, never presented as live
            if (snap?.state == 'stale' && snap?.at != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
                child: Text(tr('liquid.stale', {'t': _age(snap!.at!)}), key: const Key('liquid-stale'), textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: C.muted)),
              ),
            // the gate holds this wallet's chain but does not watch it: a declared state with its code, not a bare '?'
            if (snap?.state == 'unknown' && snap?.why == 'CHAIN_DISABLED')
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 2),
                child: Text(tr('liquid.chainDisabled', {'code': 'CHAIN_DISABLED'}), key: const Key('liquid-chain-disabled'), textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: C.warn)),
              ),
            if (_open && snap != null && snap.state == 'ok') ...[
              for (final (hex, _, fullKey) in _rails) _detail(hex, fullKey),
              const SizedBox(height: 6),
              if (txs == null)
                Padding(padding: const EdgeInsets.fromLTRB(8, 2, 8, 6), child: Text(tr('liquid.txUnknown'), style: const TextStyle(fontSize: 12, color: C.muted))) // an unreadable history is never shown as an empty one
              else if (txs.isEmpty && hidden == 0)
                Padding(padding: const EdgeInsets.fromLTRB(8, 2, 8, 6), child: Text(tr('liquid.noTx'), style: const TextStyle(fontSize: 12, color: C.muted)))
              else ...[
                for (final t in txs)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 8),
                    child: Row(
                      children: [
                        Icon(t.amountSat >= BigInt.zero ? Icons.arrow_downward : Icons.arrow_upward, size: 14, color: t.amountSat >= BigInt.zero ? C.success : C.electric),
                        const SizedBox(width: 8),
                        if (t.time != null) Text(_ago(t.time!), style: const TextStyle(fontSize: 12, color: C.muted)), // no timestamp from the gate: show nothing, never a fake "690 months"
                        const SizedBox(width: 6),
                        if (t.pending) Text(tr('liquid.pendingShort'), style: const TextStyle(fontSize: 12, color: C.warn)),
                        const Spacer(),
                        Text(t.asset == null ? '' : '${_assetLabel(t.asset)} ', style: const TextStyle(fontSize: 11, color: C.muted)),
                        Text('${t.amountSat >= BigInt.zero ? '+' : '−'}${liquidAmountShort(t.amountSat.abs())}', style: const TextStyle(fontFamily: monoFamily, fontSize: 13, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                // never a silent gap: the rows that could not be drawn are counted, even when they are all of them
                if (hidden > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                    child: Text(tr('liquid.txHidden', {'n': hidden}), key: const Key('liquid-tx-hidden'), style: const TextStyle(fontSize: 12, color: C.muted)),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
