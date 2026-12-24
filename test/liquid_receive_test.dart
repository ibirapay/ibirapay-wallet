// The Liquid receive flow end to end: the chooser's Liquid tile pops the network name the sheet expects, and the
// sheet then shows the lq1 as QR and text with the Liquid-only warning. Built through the chooser, NOT by naming
// 'Liquid' by hand, so the case the chooser pops is the case the sheet matches (a mismatch showed a stable warning
// on a Liquid address — the reviewer caught it, this test keeps it fixed).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'package:wallet/i18n.dart';
import 'package:wallet/liquid_chain.dart';
import 'package:wallet/stable_sheet.dart';
import 'package:wallet/theme.dart';
import 'package:wallet/wallet_seed.dart';

void main() {
  testWidgets('the Liquid receive tile pops the name the sheet matches, and that sheet shows the lq1 and warns', (t) async {
    const addr = 'lq1qqvxk052kf3qtkxmrakx50a9gc3smqad2ync54hzntjt980kfej9kkfe0247rp5h4yzmdftsahhw64uy8pzfe7cpg4fgykm7cv';
    String? picked;
    t.view.physicalSize = const Size(360, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    // stage 1: the real flow, exactly as home_page opens it: showAppSheet around the chooser, the pop is the return.
    await t.pumpWidget(MaterialApp(
      theme: appTheme(),
      home: Builder(builder: (context) => Scaffold(body: Center(child: TextButton(
        onPressed: () async => picked = await showAppSheet<String>(context, (_) => const ReceiveChooser()),
        child: const Text('go'),
      )))),
    ));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull, reason: 'the four tiles fit a narrow phone');
    await t.tap(find.text(tr('ss.liquidOn')));
    await t.pumpAndSettle();
    expect(picked, 'Liquid', reason: 'the popped network name must be the exact case StableReceive matches');

    // stage 2: feed that popped value into the sheet, exactly as home_page does, and check what shows.
    await t.pumpWidget(MaterialApp(
      theme: appTheme(),
      home: Scaffold(body: Center(child: SizedBox(width: 340, child: StableReceive(network: picked!, address: addr)))),
    ));
    await t.pump();
    expect(t.takeException(), isNull, reason: 'the 106-character address wraps, no overflow');
    expect(find.text(tr('ss.liquidReceiveTitle')), findsOneWidget, reason: 'the sheet must NOT show the stablecoin title');
    expect(find.byType(QrImageView), findsOneWidget); // the QR is built from `address`, the string checked below
    expect(find.text(addr), findsOneWidget);
    expect(find.text(tr('ss.liquidOnly')), findsOneWidget);
  });

  // Receive on Liquid is index 0 DERIVED from the words (app delta #5): no gate, no request, no error state.
  testWidgets('the Liquid sheet shows the words\' own index 0 on its first frame: no load, one copy button, no "new address"', (t) async {
    final seed = mnemonicToSeed([...List.filled(11, 'abandon'), 'about']);
    final (xpub, mbk) = liquidChainMaterial(seed);
    final addr = liquidAddress(seed); // what wallet.dart hands the home as wallet.liquid
    expect(addr, liquidAddressAt(xpub, mbk, 0), reason: 'the chain\'s index 0, re-derived from the registered xpub + mbk');
    t.view.physicalSize = const Size(360, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(theme: appTheme(), home: Scaffold(body: SingleChildScrollView(child: StableReceive(network: 'Liquid', address: addr)))));
    expect(find.text(addr), findsOneWidget, reason: 'on the first frame: nothing is awaited');
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(find.widgetWithText(GradientButton, tr('ss.copyAddress')), findsOneWidget);
    expect(find.byType(OutlineButton), findsNothing, reason: 'no "new address": no second address can be asked for');
    expect(t.takeException(), isNull);
  });
}
