// File-backed secrets (Linux): a write is atomic (temp file + rename) and the file is 0600.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/secret_store.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('secret-atomic'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a write replaces the value, leaves no temp file and the file is 0600', () async {
    final s = SecretStore.dir(dir);
    await s.write('k', 'one');
    await s.write('k', 'two');
    expect(await s.read('k'), 'two');
    expect(File('${dir.path}/k.tmp').existsSync(), isFalse);
    if (Platform.isLinux) expect(File('${dir.path}/k').statSync().mode & 0x1ff, 0x180); // 0600
  });

  test('a write that fails leaves the old value whole', () async {
    final s = SecretStore.dir(dir);
    await s.write('k', 'precious');
    // the temp path is occupied by a non-empty directory: creating the temp file fails, so the old file must survive
    Directory('${dir.path}/k.tmp/inside').createSync(recursive: true);
    await expectLater(s.write('k', 'new'), throwsA(isA<Object>()));
    expect(await s.read('k'), 'precious');
  });
}
