// The Liquid card: the states are shown as states (scanning, "?", "..."), pending is seen but never summed.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/liquid_balances.dart';
import 'package:wallet/liquid_card.dart';


void main() {
Future<void> pump(WidgetTester t, LiquidSnapshot? s) => t.pumpWidget(MaterialApp(home: Scaffold(body: LiquidCard(snapshot: s))));
String text(WidgetTester t, String key) => t.widget<Text>(find.byKey(Key(key))).data!;

  testWidgets('the Liquid card shows sats when ok, marks pending with an hourglass and never sums it', (t) async {
    await pump(t, LiquidSnapshot('ok', assets: {lbtcAsset: LiquidAsset(BigInt.from(100000), BigInt.zero), depixAsset: LiquidAsset(BigInt.from(250000000000), BigInt.from(1050000000))}));
    expect(text(t, 'liquid-$depixAsset'), '2500');
    expect(text(t, 'liquid-$lbtcAsset'), '0,001');
    expect(text(t, 'liquid-pending-$depixAsset'), '10,5');
    await t.tap(find.byKey(Key('liquid-$depixAsset')));
    await t.pumpAndSettle();
    expect(find.text('10,5 aguardando confirmação'), findsOneWidget); // < 2 conf is a shown state, never summed
  });

  testWidgets('scanning is shown as a state, an unread rail is ?, and never a number either way', (t) async {
    await pump(t, const LiquidSnapshot('scanning'));
    expect(find.text('buscando pagamentos…'), findsWidgets);
    await pump(t, const LiquidSnapshot('unknown', why: 'NODE_STALE'));
    expect(text(t, 'liquid-$lbtcAsset'), '?');
    await pump(t, null);
    expect(text(t, 'liquid-$lbtcAsset'), '...');
  });

  testWidgets('ok with no assets is the empty wallet: zeros, and an unread history says so instead of "nenhum pagamento" (H1, M2)', (t) async {
    await pump(t, const LiquidSnapshot('ok')); // assets empty AND txs null: exactly what a first read of a fresh shop looks like
    expect(text(t, 'liquid-$lbtcAsset'), '0');
    expect(text(t, 'liquid-$depixAsset'), '0');
    await t.tap(find.byKey(Key('liquid-$depixAsset')));
    await t.pumpAndSettle();
    expect(find.text('Histórico indisponível agora.'), findsOneWidget);
  });

  testWidgets('CHAIN_DISABLED is visible with its code on the card; other unknown states stay a bare ?', (t) async {
    await pump(t, const LiquidSnapshot('unknown', why: 'CHAIN_DISABLED'));
    expect(text(t, 'liquid-$lbtcAsset'), '?');
    expect(find.byKey(const Key('liquid-chain-disabled')), findsOneWidget);
    expect(find.textContaining('CHAIN_DISABLED'), findsOneWidget);
    await pump(t, const LiquidSnapshot('unknown', why: 'NODE_STALE'));
    expect(find.byKey(const Key('liquid-chain-disabled')), findsNothing);
  });

  testWidgets('the history the chain read attaches is listed under the balance', (t) async {
    await pump(t, LiquidSnapshot('ok', assets: {depixAsset: LiquidAsset(BigInt.from(830000000), BigInt.zero)}, txs: [LiquidTx(asset: depixAsset, amountSat: BigInt.from(830000000), pending: false)]));
    await t.tap(find.byKey(Key('liquid-$depixAsset')));
    await t.pumpAndSettle();
    expect(find.text('+8,3'), findsOneWidget);
    expect(find.text('Histórico indisponível agora.'), findsNothing);
  });

  testWidgets('stale shows the last good values like ok (pending apart, never summed) with the age label; unknown stays ? and scanning is unchanged', (t) async {
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 2 * 3600;
    await pump(t, LiquidSnapshot('stale', why: 'RATE_LIMITED', at: at, assets: {lbtcAsset: LiquidAsset(BigInt.from(100000), BigInt.zero), depixAsset: LiquidAsset(BigInt.from(250000000000), BigInt.from(1050000000))}));
    expect(text(t, 'liquid-$depixAsset'), '2500');
    expect(text(t, 'liquid-$lbtcAsset'), '0,001');
    expect(text(t, 'liquid-pending-$depixAsset'), '10,5');
    expect(text(t, 'liquid-stale'), 'Atualizado há 2 h');
    // minutes under an hour; under a minute never says "now"
    await pump(t, LiquidSnapshot('stale', at: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 5 * 60, assets: {lbtcAsset: LiquidAsset(BigInt.one, BigInt.zero)}));
    expect(text(t, 'liquid-stale'), 'Atualizado há 5 min');
    await pump(t, LiquidSnapshot('stale', at: DateTime.now().millisecondsSinceEpoch ~/ 1000, assets: {lbtcAsset: LiquidAsset(BigInt.one, BigInt.zero)}));
    expect(text(t, 'liquid-stale'), 'Atualizado há 1 min');
    // the other states are untouched, and carry no age label
    await pump(t, const LiquidSnapshot('unknown', why: 'RATE_LIMITED'));
    expect(text(t, 'liquid-$lbtcAsset'), '?');
    expect(find.byKey(const Key('liquid-stale')), findsNothing);
    await pump(t, const LiquidSnapshot('scanning'));
    expect(find.text('buscando pagamentos…'), findsWidgets);
    expect(find.byKey(const Key('liquid-stale')), findsNothing);
    await pump(t, LiquidSnapshot('ok', assets: {lbtcAsset: LiquidAsset(BigInt.one, BigInt.zero)}));
    expect(find.byKey(const Key('liquid-stale')), findsNothing);
  });

  testWidgets('a tx left out because an output could not be opened is COUNTED under the rows; all of them: never "nenhum pagamento"', (t) async {
    final assets = {depixAsset: LiquidAsset(BigInt.from(830000000), BigInt.zero)};
    await pump(t, LiquidSnapshot('ok', assets: assets, txs: [LiquidTx(asset: depixAsset, amountSat: BigInt.from(830000000), pending: false)], hiddenTxs: 1));
    await t.tap(find.byKey(Key('liquid-$depixAsset')));
    await t.pumpAndSettle();
    expect(find.text('+8,3'), findsOneWidget, reason: 'the readable rows still render');
    expect(text(t, 'liquid-tx-hidden'), '1 tx não exibíveis (blinded a chave de terceiro)');
    // every tx unopened: no rows, the count — and not the empty-history line, which would be a silent lie
    await pump(t, LiquidSnapshot('ok', assets: assets, txs: const [], hiddenTxs: 2));
    await t.pumpAndSettle();
    expect(text(t, 'liquid-tx-hidden'), '2 tx não exibíveis (blinded a chave de terceiro)');
    expect(find.text('Nenhum pagamento na Liquid ainda.'), findsNothing);
    // nothing hidden: no count line; an unreadable history: "unavailable", no count either
    await pump(t, LiquidSnapshot('ok', assets: assets, txs: const []));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('liquid-tx-hidden')), findsNothing);
    expect(find.text('Nenhum pagamento na Liquid ainda.'), findsOneWidget);
    await pump(t, LiquidSnapshot('ok', assets: assets, hiddenTxs: 3));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('liquid-tx-hidden')), findsNothing);
    expect(find.text('Histórico indisponível agora.'), findsOneWidget);
  });
}
