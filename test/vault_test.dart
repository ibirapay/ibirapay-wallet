// The words at rest on Windows (lib/vault.dart): sealed with the password, never returned from a value that is not sealed.
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/backup_crypto.dart';
import 'package:wallet/vault.dart';

import 'stable_vectors.dart';

void main() {
  final words = vMnemonic.split(' ');
  const pw = 'abcd1234'; // sealWords does not judge the password: walletPasswordProblem does, when it is typed
  late String sealed;

  setUpAll(() async => sealed = await sealWords(words, pw));

  test('round trip, and the stored value shows none of the words', () async {
    expect(sealed.startsWith('enc1:'), isTrue);
    expect(isSealed(sealed), isTrue);
    for (final w in words.toSet()) {
      expect(sealed.contains(w), isFalse, reason: w);
    }
    expect(await openWords(sealed, pw), words);
  });

  test('a wrong password does not open it', () async {
    await expectLater(openWords(sealed, 'abcd1235'), throwsA(isA<BackupError>()));
  });

  test('one flipped byte does not open it', () async {
    final body = sealed.substring(5);
    final i = body.indexOf('"ct":"') + 8;
    final flipped = body.substring(0, i) + (body[i] == 'A' ? 'B' : 'A') + body.substring(i + 1);
    await expectLater(openWords('enc1:$flipped', pw), throwsA(isA<BackupError>()));
  });

  test('a backup file of the same words and password is not a sealed value (other AAD)', () async {
    final backup = await encryptBackup(words, pw.padRight(12, 'x'), shopId: 'wallet', params: const Argon2Params(memory: 8, iterations: 1));
    await expectLater(openWords('enc1:$backup', pw.padRight(12, 'x')), throwsA(isA<BackupError>()));
  });

  test('plaintext words are an error, never returned as the words', () async {
    await expectLater(openWords(vMnemonic, pw), throwsA(isA<BackupError>()));
    expect(isSealed(vMnemonic), isFalse);
  });
}
