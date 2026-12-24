import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' show SHA256Digest;
import 'package:wallet/backup_crypto.dart' show Argon2Params, BackupError;
import 'package:wallet/password_strength.dart';
import 'package:wallet/pin.dart';
import 'package:wallet/secret_store.dart';
import 'package:wallet/vault.dart';

/// A fast stand-in for the PIN hash, for widget tests (see [PinHash]). Different PINs and salts give different bytes.
Future<List<int>> fastHash(String pin, Uint8List salt, Argon2Params params) async =>
    SHA256Digest().process(Uint8List.fromList([...utf8.encode(pin), ...salt, params.memory & 0xff]));

/// A PinStore for widget tests: in-memory secrets, fast hash, an injectable clock.
PinStore testPins(MemorySecretStore s, {DateTime Function()? now}) => PinStore(s, params: const Argon2Params(memory: 8, iterations: 1), now: now, hash: fastHash);

/// The same for the Windows password mode (8+ characters, see walletPasswordProblem).
PinStore testPasswordPins(MemorySecretStore s, {DateTime Function()? now}) =>
    PinStore(s, params: const Argon2Params(memory: 8, iterations: 1), now: now, hash: fastHash, policy: walletPasswordProblem);

/// A Vault stand-in for widget tests: reversible, same `enc1:` shape, wrong password refused, no Argon2.
Future<String> _fastSeal(List<String> words, String pw) async => 'enc1:${base64Encode(utf8.encode('$pw|${words.join(' ')}'))}';
Future<List<String>> _fastOpen(String stored, String pw) async {
  if (!isSealed(stored)) throw BackupError('not sealed');
  final plain = utf8.decode(base64Decode(stored.substring(5)));
  if (!plain.startsWith('$pw|')) throw BackupError('wrong password');
  return plain.substring(pw.length + 1).split(' ');
}

const fastVault = Vault(seal: _fastSeal, open: _fastOpen);

/// A secret store in memory, for widget tests (real file I/O does not complete under the widget-test clock). [reads] logs every name read,
/// so a test can prove something was NOT read.
class MemorySecretStore extends SecretStore {
  MemorySecretStore() : super();
  final map = <String, String>{};
  final reads = <String>[];

  /// Every write as (name, value), so a test can prove a plaintext value was never written.
  final writes = <(String, String)>[];

  @override
  Future<String?> read(String name) async {
    reads.add(name);
    return map[name];
  }

  @override
  Future<void> write(String name, String value) async {
    writes.add((name, value));
    map[name] = value;
  }

  @override
  Future<void> delete(String name) async => map.remove(name);
}
