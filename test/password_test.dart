// The Windows password: its rule, the verify and create screens (same wait and lockout as the PIN), and the confirm page.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/app_lock.dart';
import 'package:wallet/backup_crypto.dart' show Argon2Params;
import 'package:wallet/password_view.dart';
import 'package:wallet/password_strength.dart';
import 'package:wallet/pin.dart';
import 'package:wallet/theme.dart';

import 'memory_secret_store.dart';

var _clock = DateTime(2026, 11, 9, 12);
DateTime _now() => _clock;

Widget _app(Widget body) => MaterialApp(theme: appTheme(), home: Scaffold(body: body));

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _enter(WidgetTester t, String pw) async {
  await t.enterText(find.byKey(const Key('pwd-field')), pw);
  await t.tap(find.byKey(const Key('pwd-ok')));
  await _settle(t);
}

void main() {
  setUp(() => _clock = DateTime(2026, 11, 9, 12));

  group('the rule', () {
    const tooShort = 'pelo menos 12 caracteres';
    const guessable = 'fácil de adivinhar';

    test('too short is refused first, with its own message', () {
      for (final p in ['password2', '11111112', 'abc', '']) {
        expect(walletPasswordProblem(p), contains(tooShort), reason: p);
      }
    });

    test('long but guessable is refused: dictionary words, repeats, runs, keyboard rows, leet, one random-looking word', () {
      for (final p in [
        'password1234', 'qwertyuiop12', 'abcdefghijkl', 'passwordpassword', 'Senha@123456', 'aaaaaaaaaaaa', 'abcdefghijklmnopqrst',
        'mudar123mudar123', 'iloveyou1234', 'letmein12345', 'P@ssw0rdP@ssw0rd', 'Brasil2024!!!!',
        'xqzjvkwphtdy', // 12 random lowercase letters: about 56 bits, under the 60 of the rule
      ]) {
        expect(walletPasswordProblem(p), contains(guessable), reason: p);
      }
    });

    test('strong ones pass: random mix, passphrases', () {
      for (final p in ['tr0ub4dor&3xK9!q', 'correct horse battery staple', 'Zk7#pLm2@vQw9xR', 'maple river 4 violet lamp']) {
        expect(walletPasswordProblem(p), isNull, reason: p);
      }
    });

    test('the estimate: a word costs 11 (6 when very common), a run or repeat 1, other characters log2 of the pool', () {
      expect(passwordBits('maple'), 11); // one dictionary word
      expect(passwordBits('password'), 6); // the common list
      expect(passwordBits('p@55w0rd'), 6); // leet folded: still password
      expect(passwordBits('abcdef'), closeTo(4.7 + 5, 0.1)); // first letter log2(26), then 1 bit each step
      expect(passwordBits('qaqaqa'), closeTo(4.7 * 6, 0.1)); // not a run, not a repeat
      expect(passwordBits('qwerty'), 6); // the common list; the row itself is cheap too
      expect(passwordBits('mnbvcx'), closeTo(4.7 + 5, 0.1)); // keyboard row, backwards
      expect(passwordBits('zzzzzz'), closeTo(4.7 + 5, 0.1)); // repeats
    });

    test('characters are counted, not UTF-16 units: 11 emoji are too short, 12 pass', () {
      // scattered astral characters (neighbouring code points would be cheap steps)
      final eleven = String.fromCharCodes([for (var i = 0; i < 11; i++) 0x1F300 + i * 37]);
      expect(eleven.length, 22);
      expect(walletPasswordProblem(eleven), contains(tooShort));
      expect(walletPasswordProblem(eleven + String.fromCharCode(0x1F300 + 11 * 37)), isNull);
    });

    test('the hint follows the same estimate: weak under the rule, fair above it, strong from 80 bits', () {
      expect(passwordStrength('short'), PasswordStrength.weak);
      final eleven = String.fromCharCodes([for (var i = 0; i < 11; i++) 0x1F300 + i * 37]); // 22 UTF-16 units, 11 characters
      expect(passwordStrength(eleven), PasswordStrength.weak);
      expect(passwordStrength(eleven + String.fromCharCode(0x1F300 + 11 * 37)), PasswordStrength.ok);
      expect(passwordStrength('password1234'), PasswordStrength.weak);
      expect(passwordStrength('xqzjvkwphtdy'), PasswordStrength.weak);
      expect(passwordStrength('xqzjvkwphtdym'), PasswordStrength.ok); // 13 random lowercase letters: about 61 bits
      expect(passwordStrength('tr0ub4dor&3xK9!q'), PasswordStrength.strong);
    });

    test('a PinStore with the password rule refuses a short one and keeps the right one', () async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      await expectLater(pins.set('short'), throwsArgumentError);
      expect(await pins.has(), isFalse);
      await pins.set('maple river 4 violet lamp');
      expect(await pins.verify('maple river 4 violet lamp'), isA<PinOk>());
      expect(await pins.verify('maple river 4 violet lam'), isA<PinWrong>());
    });
  });

  group('verify screen', () {
    testWidgets('a wrong password says so, the right one hands itself on once', (t) async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      await pins.set('maple river 4 violet lamp');
      final got = <String>[];
      await t.pumpWidget(_app(PasswordVerifyView(store: pins, now: _now, onVerified: got.add)));
      await _settle(t);
      await _enter(t, 'wrong horse1');
      expect(find.textContaining('Senha errada. Mais 4 tentativas'), findsOneWidget);
      expect(got, isEmpty);
      await _enter(t, 'maple river 4 violet lamp');
      expect(got, ['maple river 4 violet lamp']);
    });

    testWidgets('after a wrong try the field is cleared AND focused again, so the keyboard keeps working without a click', (t) async {
      final s = MemorySecretStore();
      Completer<void>? gate; // lets the test hold the hash, like a real Argon2 that takes seconds: the field is switched off meanwhile
      final pins = PinStore(s, params: const Argon2Params(memory: 8, iterations: 1), now: _now, policy: walletPasswordProblem, hash: (pin, salt, p) async {
        await gate?.future;
        return fastHash(pin, salt, p);
      });
      await pins.set('maple river 4 violet lamp');
      await t.pumpWidget(_app(PasswordVerifyView(store: pins, now: _now, onVerified: (_) {})));
      await _settle(t);
      final field = find.byKey(const Key('pwd-field'));
      EditableText editable() => t.widget<EditableText>(find.descendant(of: field, matching: find.byType(EditableText)));
      expect(editable().focusNode.hasFocus, isTrue);
      gate = Completer<void>();
      await t.enterText(field, 'wrong horse1');
      await t.tap(find.byKey(const Key('pwd-ok')));
      await t.pump();
      expect(t.widget<TextField>(field).enabled, isFalse, reason: 'checking: the field is off');
      expect(find.byKey(const Key('pwd-busy')), findsOneWidget, reason: 'and a progress bar says it is working');
      expect(editable().focusNode.hasFocus, isFalse, reason: 'and an off field has no focus (this is what a real, slow check does)');
      gate.complete();
      await _settle(t);
      expect(find.byKey(const Key('pwd-busy')), findsNothing);
      expect(find.textContaining('Senha errada'), findsOneWidget);
      expect(editable().controller.text, isEmpty);
      expect(editable().focusNode.hasFocus, isTrue, reason: 'it must take the focus back, or the keyboard is dead until a click');
    });

    testWidgets('5 wrong tries start a wait: the field is off and the right password is not even checked', (t) async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      await pins.set('maple river 4 violet lamp');
      final got = <String>[];
      await t.pumpWidget(_app(PasswordVerifyView(store: pins, now: _now, onVerified: got.add)));
      await _settle(t);
      for (var i = 0; i < 5; i++) {
        await _enter(t, 'wrong horse$i');
      }
      expect(find.textContaining('Muitas tentativas'), findsOneWidget);
      expect(t.widget<TextField>(find.byKey(const Key('pwd-field'))).enabled, isFalse);
      expect(got, isEmpty);
      expect(await pins.verify('maple river 4 violet lamp'), isA<PinWait>());
    });

    testWidgets('a dead password stays dead and says where to go', (t) async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      await pins.set('maple river 4 violet lamp');
      s.map['pin.fails'] = '{"count":20,"until":0}';
      var dead = 0;
      await t.pumpWidget(_app(PasswordVerifyView(store: pins, now: _now, onVerified: (_) {}, onExhausted: () => dead++)));
      await _settle(t);
      expect(dead, 1);
      expect(find.textContaining('Esqueci a senha'), findsOneWidget);
      expect(t.widget<TextField>(find.byKey(const Key('pwd-field'))).enabled, isFalse);
    });
  });

  group('create screen', () {
    testWidgets('too short is refused, a mismatch starts over, two equal ones are stored and handed on', (t) async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      final got = <String>[];
      await t.pumpWidget(_app(PasswordCreateView(store: pins, title: 'Crie', onDone: got.add)));
      await _settle(t);
      expect(find.textContaining('Não há como recuperar a senha'), findsOneWidget);
      await _enter(t, 'short');
      expect(find.textContaining('pelo menos 12 caracteres'), findsOneWidget);
      expect(await pins.has(), isFalse);
      await _enter(t, 'maple river 4 violet lamp');
      expect(find.text('Repita a senha'), findsOneWidget);
      await _enter(t, 'maple river 4 violet lamq');
      expect(find.textContaining('As duas senhas são diferentes'), findsOneWidget);
      expect(got, isEmpty);
      expect(await pins.has(), isFalse);
      await _enter(t, 'maple river 4 violet lamp');
      await _enter(t, 'maple river 4 violet lamp');
      expect(got, ['maple river 4 violet lamp']);
      expect(await pins.has(), isTrue);
    });
  });

  test('a credential is kept only for a cold start that is waiting for it, and only once', () async {
    final lock = AppLock(pins: testPasswordPins(MemorySecretStore()), password: true, secure: (_) async {});
    lock.lockNow();
    lock.unlock('nobody waits'); // an unlock with nobody asking keeps nothing
    expect(await lock.unlockedWithCredential(), isNull);
    lock.lockNow();
    final waiting = lock.unlockedWithCredential();
    lock.unlock('first');
    expect(await waiting, 'first');
    lock.lockNow();
    lock.unlock('later'); // the cold start is over: a later unlock keeps nothing
    expect(await lock.unlockedWithCredential(), isNull);
  });

  group('strength hint', () {
    testWidgets('shows weak, fair, strong while typing on the first step, nothing when empty, and submit still enforces the rule', (t) async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      final got = <String>[];
      await t.pumpWidget(_app(PasswordCreateView(store: pins, title: 'Crie', onDone: got.add)));
      await _settle(t);
      expect(find.byKey(const Key('pwd-strength')), findsNothing);
      Future<void> typeOnly(String p) async {
        await t.enterText(find.byKey(const Key('pwd-field')), p);
        await t.pump();
      }

      await typeOnly('password1234');
      expect(find.text('Senha fraca'), findsOneWidget);
      await typeOnly('xqzjvkwphtdym');
      expect(find.text('Senha razoável'), findsOneWidget);
      await typeOnly('tr0ub4dor&3xK9!q');
      expect(find.text('Senha forte'), findsOneWidget);
      await typeOnly('');
      expect(find.byKey(const Key('pwd-strength')), findsNothing);
      await _enter(t, 'password1234'); // a weak one is shown the reason and not accepted
      expect(find.textContaining('fácil de adivinhar'), findsOneWidget);
      expect(find.text('Repita a senha'), findsNothing);
      expect(await pins.has(), isFalse);
      await _enter(t, 'tr0ub4dor&3xK9!q');
      expect(find.text('Repita a senha'), findsOneWidget);
      expect(find.byKey(const Key('pwd-strength')), findsNothing); // no hint on the repeat step
    });
  });

  group('confirm page', () {
    testWidgets('in password mode a send is confirmed with the password, not a keypad', (t) async {
      final s = MemorySecretStore();
      final pins = testPasswordPins(s, now: _now);
      await pins.set('maple river 4 violet lamp');
      final lock = AppLock(pins: pins, now: _now, password: true, secure: (_) async {});
      bool? answer;
      await t.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          home: Builder(
            builder: (c) => TextButton(onPressed: () async => answer = await lock.confirm(c, reason: lock.why('home.confirmSend')), child: const Text('go')),
          ),
        ),
      );
      await t.tap(find.text('go'));
      await _settle(t);
      expect(find.text('Digite a senha'), findsOneWidget);
      expect(find.text('Confirme a senha para enviar'), findsOneWidget);
      expect(find.byKey(const Key('pin-1')), findsNothing);
      await _enter(t, 'wrong horse1');
      expect(answer, isNull);
      await _enter(t, 'maple river 4 violet lamp');
      expect(answer, isTrue);
    });
  });
}
