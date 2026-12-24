// The words screen on a system that cannot block screen capture (Linux): the words still need the password/PIN, and once shown they come
// with a warning. Where capture IS blocked (Android, Windows) there is no warning. Same harness idea as wallet_info_page_test.dart.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/app_lock.dart';
import 'package:wallet/i18n.dart';
import 'package:wallet/pending_sends.dart';
import 'package:wallet/theme.dart';
import 'package:wallet/wallet.dart';
import 'package:wallet/wallet_info_page.dart';
import 'package:wallet/wipe.dart';

import 'memory_secret_store.dart';

const _words = ['alpha', 'bravo', 'charlie', 'delta', 'echo', 'foxtrot', 'golf', 'hotel', 'india', 'juliet', 'kilo', 'lima'];

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 12; i++) {
    await t.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _type(WidgetTester t, String pin) async {
  for (final c in pin.split('')) {
    await t.tap(find.byKey(Key('pin-$c')));
    await t.pump();
  }
  await t.tap(find.byKey(const Key('pin-ok')));
  await _settle(t);
}

void main() {
  test('an AppLock built without options behaves like Android: PIN keypad, capture blocked (main() passes the platform values)', () {
    final lock = AppLock(pins: testPins(MemorySecretStore()));
    expect(lock.password, isFalse);
    expect(lock.captureBlocked, isTrue);
  });

  Future<void> pump(WidgetTester t, {required bool captureBlocked}) async {
    t.view.physicalSize = const Size(800, 2600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    addTearDown(() => lang.value = Lang.pt);
    final store = MemorySecretStore()..map[walletWordsKey] = _words.join(' ');
    final pins = testPins(store);
    await pins.set('4821');
    final lock = AppLock(pins: pins, secure: (_) async {}, captureBlocked: captureBlocked);
    await lock.refresh();
    final ops = WalletOps(store: store, pins: pins, pending: MemoryPendingStore(), closeSpark: () async {}, deleteSparkData: () async {});
    await t.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        home: WalletInfoPage(
          wallet: const DerivedWallet(sparkCredential: 'c', polygon: '0xPOLY', solana: 'SOLADDR', liquid: 'lq1qqvxk052kf3qtkxmrakx50a9gc3smqad2ync54hzntjt980kfej9kkfe0247rp5h4yzmdftsahhw64uy8pzfe7cpg4fgykm7cv'),
          words: _words,
          version: 'v-test',
          lock: lock,
          ops: ops,
          balanceLines: ValueNotifier(const ['1 000 sats']),
        ),
      ),
    );
    await t.pump();
  }

  testWidgets('no capture block: the words show only after the PIN, and then come with the warning', (t) async {
    await pump(t, captureBlocked: false);
    expect(find.byKey(const Key('no-capture-warning')), findsNothing, reason: 'nothing shown yet, nothing to warn about');
    await t.tap(find.text('Mostrar as 12 palavras'));
    await _settle(t);
    await _type(t, '0000');
    expect(find.textContaining('1. alpha'), findsNothing, reason: 'a wrong PIN shows nothing');
    expect(find.byKey(const Key('no-capture-warning')), findsNothing);
    await _type(t, '4821');
    expect(find.textContaining('1. alpha'), findsOneWidget);
    expect(find.byKey(const Key('no-capture-warning')), findsOneWidget);
    expect(find.textContaining('não bloqueia captura de tela'), findsOneWidget);
  });

  testWidgets('capture blocked (Android, Windows): the words show without the Linux warning', (t) async {
    await pump(t, captureBlocked: true);
    await t.tap(find.text('Mostrar as 12 palavras'));
    await _settle(t);
    await _type(t, '4821');
    expect(find.textContaining('1. alpha'), findsOneWidget);
    expect(find.byKey(const Key('no-capture-warning')), findsNothing);
  });

  testWidgets('the warning exists in en and es too', (t) async {
    await pump(t, captureBlocked: false);
    setLang(Lang.en);
    await t.pump();
    await t.tap(find.text('Show the 12 words'));
    await _settle(t);
    await _type(t, '4821');
    expect(find.textContaining('cannot block screen capture'), findsOneWidget);
    setLang(Lang.es);
    await t.pump();
    expect(find.textContaining('no bloquea la captura de pantalla'), findsOneWidget);
  });
}
