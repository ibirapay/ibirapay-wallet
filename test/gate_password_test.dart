// The Gate in password mode (Windows): the words are sealed with the password, and nothing plaintext is ever written to the store.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/app_lock.dart';
import 'package:wallet/main.dart';
import 'package:wallet/pending_sends.dart';
import 'package:wallet/theme.dart';
import 'package:wallet/vault.dart';
import 'package:wallet/wallet.dart';
import 'package:wallet/wipe.dart';

import 'memory_secret_store.dart';
import 'stable_vectors.dart';

const _pw = 'maple river 4 violet lamp';

class _App {
  _App({Vault? vault}) : vault = vault ?? fastVault {
    lock = AppLock(pins: pins, password: true, secure: (_) async {});
    ops = WalletOps(store: store, pins: pins, pending: MemoryPendingStore(), closeSpark: () async {}, deleteSparkData: () async {});
  }
  final Vault vault;
  final store = MemorySecretStore();
  late final pins = testPasswordPins(store);
  late final AppLock lock;
  late final WalletOps ops;
  final opened = <List<String>>[];

  Future<OpenedWallet> open(List<String> words) async {
    opened.add(words);
    return OpenedWallet(wallet: const DerivedWallet(sparkCredential: 'c', polygon: '0xp', solana: 'sol', liquid: 'lq1test'), words: words, sdk: Object());
  }

  Widget home(BuildContext c, OpenedWallet w, WalletOps o, AppLock l) => const Text('HOME');

  Future<void> start(WidgetTester t) async {
    t.view.physicalSize = const Size(800, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await lock.refresh(lockIfSet: true); // what main() does
    await t.pumpWidget(WalletApp(store: store, lock: lock, ops: ops, open: open, home: home, vault: vault));
    await settle(t);
  }

  /// Every value ever written under the words key.
  List<String> get wordsWrites => [for (final (n, v) in store.writes) if (n == walletWordsKey) v];
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 12; i++) {
    await t.pump(const Duration(milliseconds: 60));
  }
}

Future<void> typePw(WidgetTester t, String pw) async {
  await t.enterText(find.byKey(const Key('pwd-field')), pw);
  await t.tap(find.byKey(const Key('pwd-ok')));
  await settle(t);
}

void main() {
  testWidgets('create: no words are written until the password exists, then only the sealed value', (t) async {
    final a = _App();
    await a.start(t);
    await t.tap(find.text('Criar carteira'));
    await settle(t);
    expect(find.text('Crie uma senha para proteger a carteira'), findsOneWidget);
    expect(a.wordsWrites, isEmpty);
    expect(a.opened, isEmpty);
    await typePw(t, _pw);
    expect(a.wordsWrites, isEmpty); // typed once: still nothing
    await typePw(t, _pw);
    expect(find.text('HOME'), findsOneWidget);
    expect(a.wordsWrites, hasLength(1));
    expect(a.wordsWrites.single.startsWith('enc1:'), isTrue);
    expect(await a.vault.open(a.store.map[walletWordsKey]!, _pw), a.opened.single);
  });

  testWidgets('restore from words: same rule, nothing plaintext written', (t) async {
    final a = _App();
    await a.start(t);
    await t.tap(find.text('Restaurar com 12 palavras'));
    await settle(t);
    await t.enterText(find.byType(TextField), vMnemonic);
    await t.tap(find.text('Restaurar'));
    await settle(t);
    expect(find.text('Crie uma senha para proteger a carteira'), findsOneWidget);
    expect(a.wordsWrites, isEmpty);
    await typePw(t, _pw);
    await typePw(t, _pw);
    expect(find.text('HOME'), findsOneWidget);
    expect(a.wordsWrites.every((v) => v.startsWith('enc1:')), isTrue);
    expect(a.opened.single.join(' '), vMnemonic);
  });

  testWidgets('cold start: the password is asked before the words are read, a wrong one opens nothing, the right one opens the wallet', (t) async {
    final a = _App();
    a.store.map[walletWordsKey] = await fastVault.seal(vMnemonic.split(' '), _pw);
    await a.pins.set(_pw);
    a.store.reads.clear();
    await a.start(t);
    expect(find.text('Digite a senha'), findsOneWidget);
    expect(a.store.reads.contains(walletWordsKey), isFalse);
    await typePw(t, 'wrong horse1');
    expect(find.text('HOME'), findsNothing);
    expect(a.store.reads.contains(walletWordsKey), isFalse);
    await typePw(t, _pw);
    expect(find.text('HOME'), findsOneWidget);
    expect(a.opened.single.join(' '), vMnemonic);
  });

  testWidgets('a sealed value that does not open is an error: nothing deleted, nothing overwritten, no way to "Criar carteira" over it', (t) async {
    final a = _App();
    const broken = 'enc1:AAAA';
    a.store.map[walletWordsKey] = broken;
    await a.pins.set(_pw);
    await a.start(t);
    await typePw(t, _pw);
    expect(find.textContaining('Não consegui abrir as palavras'), findsOneWidget);
    expect(find.text('HOME'), findsNothing);
    expect(find.text('Criar carteira'), findsNothing);
    expect(a.store.map[walletWordsKey], broken);
    expect(a.wordsWrites, isEmpty);
    expect(a.opened, isEmpty);
  });

  testWidgets('plaintext words on Windows (no enc1) are not opened as they are: the password is set first, then they are sealed', (t) async {
    final a = _App();
    a.store.map[walletWordsKey] = vMnemonic;
    await a.pins.set('old oak 9 lantern fog'); // a record from an earlier test build
    await a.start(t);
    await typePw(t, 'old oak 9 lantern fog');
    expect(find.text('Crie uma senha para proteger a carteira'), findsOneWidget);
    expect(a.opened, isEmpty);
    await typePw(t, _pw);
    await typePw(t, _pw);
    expect(find.text('HOME'), findsOneWidget);
    expect(a.store.map[walletWordsKey]!.startsWith('enc1:'), isTrue);
    expect(a.opened.single.join(' '), vMnemonic);
  });

  testWidgets('a seal that fails keeps the plaintext as it was and does not open the wallet', (t) async {
    final a = _App(vault: Vault(seal: (_, _) async => throw StateError('disk'), open: fastVault.open));
    a.store.map[walletWordsKey] = vMnemonic;
    await a.pins.set('old oak 9 lantern fog');
    await a.start(t);
    await typePw(t, 'old oak 9 lantern fog');
    await typePw(t, _pw);
    await typePw(t, _pw);
    expect(find.text('HOME'), findsNothing);
    expect(a.opened, isEmpty);
    expect(a.store.map[walletWordsKey], vMnemonic);
    expect(find.text('Tentar de novo'), findsOneWidget);
  });

  testWidgets('forgot password: the lock leads to the wipe, then the welcome screen with nothing left', (t) async {
    final a = _App();
    a.store.map[walletWordsKey] = await fastVault.seal(vMnemonic.split(' '), _pw);
    await a.pins.set(_pw);
    await a.start(t);
    await t.tap(find.text('Esqueci a senha'));
    await settle(t);
    await t.tap(find.byType(CheckboxListTile));
    await t.pump();
    await t.enterText(find.byType(TextField), 'APAGAR');
    await t.pump();
    await t.tap(find.widgetWithText(GradientButton, 'Apagar carteira'));
    await settle(t);
    expect(find.text('Criar carteira'), findsOneWidget);
    expect(a.lock.locked, isFalse);
    expect(a.store.map.containsKey(walletWordsKey), isFalse);
    expect(await a.pins.has(), isFalse);
  });
}
