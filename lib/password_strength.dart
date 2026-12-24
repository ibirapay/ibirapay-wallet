// The Windows wallet password rule: 12 characters AND about 60 bits of guessing work, estimated with a small greedy walk (no dependency).
// A copied vault file can be guessed offline at the speed of the attacker's hardware, so length alone is not enough ("password1234").
// The estimate is a rough floor, not a proof: dictionary words and keyboard runs are cheap, anything else costs log2 of the pool.
import 'dart:math';

import 'bip39_words.dart';
import 'i18n.dart';

const passwordMinLength = 12;
const passwordMinBits = 60;
const _strongBits = 80;

/// Very common passwords (6 bits each). Letters, digits and leet are folded the same way as the typed password.
const _topPasswords = [
  'password', 'passw0rd', 'qwerty', 'qwertyuiop', 'admin', 'letmein', 'iloveyou', 'welcome', 'abc123', '123456', '12345678', 'trustno1',
  'dragon', 'monkey', 'master', 'login', 'football', 'sunshine',
  'senha', 'senha123', 'mudar123', 'brasil', 'amor', 'minhasenha',
];

const _rows = ['qwertyuiop', 'asdfghjkl', 'zxcvbnm', '1234567890'];
const _leet = {'0': 'o', '1': 'l', '3': 'e', '4': 'a', '5': 's', '7': 't', '@': 'a', r'$': 's', '!': 'i'};

int _fold(int rune) {
  final c = String.fromCharCode(rune).toLowerCase();
  final one = c.runes.length == 1 ? c : String.fromCharCode(rune);
  return (_leet[one] ?? one).runes.first;
}

String _foldString(String s) => String.fromCharCodes(s.runes.map(_fold));

final _top = {for (final w in _topPasswords) _foldString(w)};
final _words = {...bip39English};
final _maxWord = [..._top, ..._words].map((w) => w.length).reduce(max);

/// A character that repeats the one before, steps up or down from it (abc, 321), or sits next to it on a keyboard row.
bool _cheap(int prev, int c) {
  if (c == prev || (c - prev).abs() == 1) return true;
  final p = String.fromCharCode(prev);
  final q = String.fromCharCode(c);
  for (final r in _rows) {
    final i = r.indexOf(p);
    final j = r.indexOf(q);
    if (i >= 0 && j >= 0 && (i - j).abs() == 1) return true;
  }
  return false;
}

/// Estimated bits of guessing work in [pw]: a dictionary word of 4+ letters costs 11 (6 on the common-password list), a repeated or
/// stepped character 1, any other character log2(pool of the classes used).
double passwordBits(String pw) {
  final orig = pw.runes.toList();
  if (orig.isEmpty) return 0;
  var pool = 0;
  if (orig.any((r) => r >= 0x61 && r <= 0x7a)) pool += 26;
  if (orig.any((r) => r >= 0x41 && r <= 0x5a)) pool += 26;
  if (orig.any((r) => r >= 0x30 && r <= 0x39)) pool += 10;
  if (orig.any((r) => r >= 0x20 && r <= 0x7e && !RegExp(r'[A-Za-z0-9]').hasMatch(String.fromCharCode(r)))) pool += 33;
  if (orig.any((r) => r > 0x7e)) pool += 100;
  final perChar = log(pool) / ln2;
  final low = [for (final r in orig) String.fromCharCode(r).toLowerCase().runes.length == 1 ? String.fromCharCode(r).toLowerCase().runes.first : r];
  final folded = [for (final r in orig) _fold(r)];
  var bits = 0.0;
  var i = 0;
  while (i < orig.length) {
    var matched = 0;
    var cost = 0.0;
    for (var l = min(_maxWord, orig.length - i); l >= 4; l--) {
      final w = String.fromCharCodes(folded.sublist(i, i + l));
      if (_top.contains(w)) {
        matched = l;
        cost = 6;
        break;
      }
      if (_words.contains(w)) {
        matched = l;
        cost = 11;
        break;
      }
    }
    if (matched > 0) {
      bits += cost;
      i += matched;
    } else {
      bits += i > 0 && _cheap(low[i - 1], low[i]) ? 1 : perChar;
      i++;
    }
  }
  return bits;
}

enum PasswordStrength { weak, ok, strong }

/// What the live hint shows: weak is anything the rule refuses.
PasswordStrength passwordStrength(String pw) {
  if (pw.runes.length < passwordMinLength) return PasswordStrength.weak;
  final b = passwordBits(pw);
  return b < passwordMinBits ? PasswordStrength.weak : (b < _strongBits ? PasswordStrength.ok : PasswordStrength.strong);
}

/// Why [pw] cannot be the wallet password, or null when it can. Counts characters, not UTF-16 units.
String? walletPasswordProblem(String pw) {
  if (pw.runes.length < passwordMinLength) return tr('pwd.length', {'min': passwordMinLength});
  if (passwordBits(pw) < passwordMinBits) return tr('pwd.guessable');
  return null;
}
