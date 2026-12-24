// The 12 words at rest on Windows: DPAPI alone ties them to the Windows user, so any program of that user could read them without the
// wallet password. Sealed with the password (Argon2id + AES-GCM, backup_crypto.dart), the file is useless without it.
// A different AAD (shopId) from the backup file's, so a backup and a sealed value never open as each other.
import 'backup_crypto.dart';

const _prefix = 'enc1:';
const _id = 'wallet-at-rest';

/// A stored words value written by [sealWords]. Anything else on Windows is a plaintext wallet from before the password existed.
bool isSealed(String stored) => stored.startsWith(_prefix);

Future<String> sealWords(List<String> words, String password) async =>
    _prefix + await encryptBackup(words, password, shopId: _id, policy: (_) => null); // the rule is walletPasswordProblem, applied when it is typed

/// The words of [stored], or a [BackupError]. A value that is not sealed is an error here, never returned as if it were the words.
Future<List<String>> openWords(String stored, String password) async {
  if (!isSealed(stored)) throw BackupError('as palavras guardadas não estão cifradas');
  return decryptBackup(stored.substring(_prefix.length), password, shopId: _id);
}

/// What the Gate seals and opens with: widget tests pass a fast stand-in (pure-Dart Argon2 never completes under the widget-test clock).
class Vault {
  const Vault({this.seal = sealWords, this.open = openWords});
  final Future<String> Function(List<String> words, String password) seal;
  final Future<List<String>> Function(String stored, String password) open;
}
