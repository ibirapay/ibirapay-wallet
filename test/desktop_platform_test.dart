// Desktop (the test host is Linux: no Android or Windows channel). Linux has no screen-capture block, so the call is a harmless no-op and
// the app knows it is NOT protected (the words screen warns); the QR buttons are off because the camera plugin streams frames only on
// Android and iOS; the desktop password mode is on for Windows and Linux.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/app_lock.dart';
import 'package:wallet/scan_page.dart';
import 'package:wallet/seed_backup.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Linux: secureScreen is a no-op and capture is reported as NOT blocked', () async {
    expect(Platform.isLinux, isTrue, reason: 'these tests run on the Linux host');
    await secureScreen(true);
    await secureScreen(false);
    expect(captureBlockedHere, isFalse);
  });
  test('no QR scanner buttons on desktop', () => expect(scanAvailable, isFalse));
  test('the password replaces the PIN on desktop (Linux here), the PIN stays for Android', () => expect(passwordPlatform, isTrue));
}
