// The sheet adds no money decision — so these tests pin exactly what only the sheet can get wrong:
// which message a refusal token becomes, that the confirmation sheet shows the SAME plan the quote
// produced (fee and total from the reviewed selection, not from a second calculation), that the PIN
// gates the send, and that the ask goes back through the flow. The state machine itself is tested in
// liquid_send_flow_test.dart on this same world.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:wallet/i18n.dart';
import 'package:wallet/liquid_balances.dart' show LiquidSnapshot, LiquidAsset, liquidAmount, depixAsset, lbtcAsset;
import 'package:wallet/liquid_send_policy.dart' show selectLiquidSend, LiquidSendRequest;
import 'package:wallet/liquid_send_gate.dart' show SendAnswer;
import 'package:wallet/liquid_send_intents.dart' show liquidIntentVerificando;
import 'package:wallet/liquid_send_sheet.dart';
import 'package:wallet/theme.dart';

import 'liquid_send_world.dart';

Widget _app(World w, {Future<bool> Function()? pin, String? initialAddress}) => MaterialApp(
  theme: appTheme(),
  home: Scaffold(
    body: SingleChildScrollView(
      child: LiquidSendSheet(
        flow: w.flow,
        balances: LiquidSnapshot('ok', assets: {lbtc: LiquidAsset(BigInt.from(200000), BigInt.zero)}),
        initialAddress: initialAddress,
        confirmPin: pin ?? () async => true,
      ),
    ),
  ),
);

Future<void> _fill(WidgetTester t, {required String to, required String amount}) async {
  await t.enterText(find.byType(TextField).at(0), to);
  await t.enterText(find.byType(TextField).at(1), amount);
}

void main() {
  testWidgets('the form names the rails and the balance, and the fee note appears for DePix', (t) async {
    await t.pumpWidget(_app(World()));
    expect(t.takeException(), isNull);
    expect(find.text(tr('ls.title')), findsOneWidget);
    expect(find.text('Saldo: 0,00200000 L-BTC'), findsOneWidget);
    await t.tap(find.widgetWithText(ChoiceChip, 'DePix'));
    await t.pump();
    expect(find.text(tr('ls.feeDepix')), findsOneWidget); // the plan demands the user knows DePix pays its fee in L-BTC
  });

  testWidgets('the confirmation sheet shows the fee and total OF THE QUOTE — then the PIN gates the send', (t) async {
    final w = World(sends: [const SendAnswer('delivered')]);
    await t.pumpWidget(_app(w));
    await _fill(t, to: lqBob, amount: '0,001');
    await t.tap(find.text(tr('common.continue')));
    await t.pumpAndSettle();
    // the same selection the reviewed policy answers for these inputs — the sheet must show THAT fee.
    final (sel, why) = selectLiquidSend(LiquidSendRequest(
      network: 'liquid', payAsset: lbtcAsset, targetSat: BigInt.from(100000), recipientScriptLength: 22,
      utxos: w.rows, estimateSatPerKvb: BigInt.from(100), forced: const []));
    expect(why, isNull);
    expect(find.text('${liquidAmount(BigInt.from(100000))} L-BTC'), findsOneWidget); // the amount, 8 places (§5)
    expect(find.text('${liquidAmount(sel!.feeSat)} L-BTC'), findsOneWidget); // the quote's fee, exactly
    // and the §4 authorization: the absolute maximum the fee may reach (the rebuild is covered by it),
    // with the worst-case total — the user approves the ceiling, not one number that can move.
    expect(find.text(tr('ls.feeUpTo')), findsOneWidget);
    expect(find.text('${liquidAmount(BigInt.from(2000))} L-BTC'), findsOneWidget);
    expect(find.text('${liquidAmount(BigInt.from(102000))} L-BTC'), findsOneWidget);
    expect(find.textContaining(lqBob.substring(0, 6)), findsWidgets); // the address shown in full, ends accented

    await t.tap(find.text(tr('btn.send')));
    await t.pumpAndSettle(); // the PIN resolves and the send runs (its refusal is the next test)
    expect(find.text(tr('ls.acceptedTitle')), findsOneWidget);
    expect(w.posts, hasLength(1));
    expect(w.store.items.single.status, liquidIntentVerificando); // the sheet never claims a confirmation
  });

  testWidgets('a declined PIN sends nothing and changes nothing', (t) async {
    final w = World(sends: [const SendAnswer('delivered')]);
    await t.pumpWidget(_app(w, pin: () async => false));
    await _fill(t, to: lqBob, amount: '0,001');
    await t.tap(find.text(tr('common.continue')));
    await t.pumpAndSettle();
    await t.tap(find.text(tr('btn.send')));
    await t.pumpAndSettle();
    expect(w.posts, isEmpty);
    expect(w.store.items, isEmpty);
    expect(find.text(tr('btn.send')), findsOneWidget); // still on the confirmation sheet
  });

  testWidgets('"bc1..." is refused as Bitcoin before anything is quoted, with the message that saves money (§5)', (t) async {
    final w = World();
    await t.pumpWidget(_app(w));
    await _fill(t, to: 'bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq', amount: '0,001');
    await t.tap(find.text(tr('common.continue')));
    await t.pumpAndSettle();
    expect(find.text(tr('ls.addrBitcoin')), findsOneWidget);
    expect(w.builds, isEmpty); // nothing was quoted, let alone built or POSTed
    expect(w.posts, isEmpty);
  });

  testWidgets('nine decimal places are refused on the form — 8 is the display, satoshi is the unit', (t) async {
    await t.pumpWidget(_app(World()));
    await _fill(t, to: lqBob, amount: '0,000000001');
    await t.tap(find.text(tr('common.continue')));
    await t.pumpAndSettle();
    expect(find.text(tr('st.decimals', {'n': 8})), findsOneWidget);
  });

  testWidgets('a liquidnetwork: URI picks the rail from the assetid and pre-fills only the amount (§5)', (t) async {
    final w = World();
    await t.pumpWidget(_app(w, initialAddress: 'liquidnetwork:$lqBob?assetid=$depixAsset&amount=0,002'));
    expect((find.widgetWithText(ChoiceChip, 'DePix').evaluate().single.widget as ChoiceChip).selected, isTrue);
    expect(find.widgetWithText(TextField, '0,002'), findsOneWidget);
    expect(find.textContaining(lqBob.substring(0, 6)), findsOneWidget); // the URI address went through the same path
  });

  testWidgets('typing a new address by hand ends any URI claim — the asset choice becomes the user\'s again (finding 8)', (t) async {
    final w = World(); // only L-BTC coins in this world: paying DePix is refused for balance, never for a stale URI claim
    await t.pumpWidget(_app(w, initialAddress: 'liquidnetwork:$lqBob?assetid=$lbtcAsset'));
    await t.tap(find.widgetWithText(ChoiceChip, 'DePix'));
    await t.enterText(find.byType(TextField).at(0), ' '); // a real edit of the field — then the address back
    await t.enterText(find.byType(TextField).at(0), lqBob);
    await t.enterText(find.byType(TextField).at(1), '0,001');
    await t.tap(find.text(tr('common.continue')));
    await t.pumpAndSettle();
    expect(find.text(tr('ls.uriOtherAsset')), findsNothing);
    expect(find.text(tr('ls.lowBalance')), findsOneWidget);
  });

  testWidgets('the ask asks, and yes re-POSTs through the flow — the exact written hex, never a new build', (t) async {
    final w = World(sends: [const SendAnswer('unknown'), const SendAnswer('delivered')], txs: {'aa' * 32: neg});
    await t.pumpWidget(_app(w));
    await _fill(t, to: lqBob, amount: '0,001');
    await t.tap(find.text(tr('common.continue')));
    await t.pumpAndSettle();
    await t.tap(find.text(tr('btn.send')));
    await t.pumpAndSettle();
    expect(find.text(tr('ls.askTitle')), findsOneWidget);
    expect(w.posts, hasLength(1));
    await t.tap(find.text(tr('main.retry')));
    await t.pumpAndSettle();
    expect(find.text(tr('ls.acceptedTitle')), findsOneWidget);
    expect(w.posts, hasLength(2));
    expect(w.posts[0], w.posts[1]); // the same hex the record holds
    expect(w.builds, hasLength(1)); // never rebuilt by an ask
  });
}
