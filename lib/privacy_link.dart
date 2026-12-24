// The privacy policy: Google Play requires it to be reachable from inside the app. Android and the desktops open the browser;
// when that fails the address is shown with a QR, to be opened on another device.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'i18n.dart';
import 'theme.dart';

const privacyUrl = 'https://ibirapay.com/pages/info/privacidade.html';

const _links = MethodChannel('ibirapay/links');

Future<bool> _openBrowser() async {
  try {
    if (Platform.isAndroid) return await _links.invokeMethod<bool>('openUrl', privacyUrl) ?? false;
    final cmd = Platform.isWindows
        ? const ['cmd', '/c', 'start', '']
        : Platform.isMacOS
        ? const ['open']
        : const ['xdg-open'];
    final p = await Process.start(cmd.first, [...cmd.skip(1), privacyUrl]);
    p.stdout.drain<void>().ignore();
    p.stderr.drain<void>().ignore();
    p.stdin.close().ignore(); // a text-mode browser must not sit waiting for input
    // with no known desktop, xdg-open stays until the browser is closed: still running after a while means it opened
    return await p.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => 0) == 0;
  } catch (_) {
    return false; // no browser to hand it to: the address is shown instead
  }
}

bool _opening = false; // a second tap while the first is being handed over does nothing

Future<void> openPrivacy(BuildContext context) async {
  if (_opening) return;
  _opening = true;
  final opened = await _openBrowser().whenComplete(() => _opening = false);
  if (opened || !context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      content: SizedBox(
        width: 260,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              QrImageView(data: privacyUrl, size: 200, backgroundColor: Colors.white),
              const SizedBox(height: 12),
              const SelectableText(privacyUrl, textAlign: TextAlign.center),
            ],
          ),
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('common.close')))],
    ),
  );
}

class PrivacyLink extends StatelessWidget {
  const PrivacyLink({super.key});

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: () => openPrivacy(context),
    child: Text(tr('privacy.link'), style: const TextStyle(color: C.primaryLight, fontSize: 12)),
  );
}
