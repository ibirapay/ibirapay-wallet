// The password screens (Windows): a text field instead of the keypad, with the same wait and lockout rules (PinStore) and the same
// flow as PinVerifyView / PinCreateView. [credentialVerify] and [credentialCreate] pick the keypad or the password by platform.
import 'dart:async';

import 'package:flutter/material.dart';

import 'i18n.dart';
import 'password_strength.dart';
import 'pin.dart';
import 'pin_pad.dart';
import 'theme.dart';

/// What Android asks (PIN keypad, no credential handed on) or Windows asks (password, handed to [onVerified]).
Widget credentialVerify({
  required bool password,
  required PinStore store,
  required void Function(String? credential) onVerified,
  String? subtitle,
  DateTime Function()? now,
  VoidCallback? onExhausted,
}) => password
    ? PasswordVerifyView(store: store, subtitle: subtitle, now: now, onExhausted: onExhausted, onVerified: onVerified)
    : PinVerifyView(store: store, subtitle: subtitle, now: now, onExhausted: onExhausted, onVerified: () => onVerified(null));

Widget credentialCreate({required bool password, required PinStore store, required String title, required void Function(String? credential) onDone}) => password
    ? PasswordCreateView(store: store, title: title, onDone: onDone)
    : PinCreateView(store: store, title: title, onDone: () => onDone(null));

class _PasswordPad extends StatefulWidget {
  const _PasswordPad({super.key, required this.title, required this.onSubmit, this.subtitle, this.message, this.waitUntil, this.now, this.blocked, this.footer, this.strengthHint = false});
  final String title;
  final String? subtitle;
  final String? message;
  final DateTime? waitUntil; // in the future: the field is off and the time left is shown
  final String? blocked; // not null: off for good, this is shown (see pinMaxFails)
  final DateTime Function()? now;
  final String? footer;

  /// Create screen: a weak / fair / strong line under the field while typing (the real rule is still applied on submit).
  final bool strengthHint;

  /// The text typed, when the button or Enter is pressed. The field clears itself first, so a wrong try starts blank.
  final Future<void> Function(String password) onSubmit;
  @override
  State<_PasswordPad> createState() => _PasswordPadState();
}

class _PasswordPadState extends State<_PasswordPad> {
  final _c = TextEditingController();
  final _focus = FocusNode();
  bool _show = false;
  bool _busy = false;
  Timer? _tick;

  DateTime _now() => (widget.now ?? DateTime.now)();
  Duration? get _left {
    final u = widget.waitUntil;
    return u != null && u.isAfter(_now()) ? u.difference(_now()) : null;
  }

  bool get _can => !_busy && _left == null && widget.blocked == null;

  @override
  void initState() {
    super.initState();
    _c.addListener(() => setState(() {}));
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.waitUntil != null) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _c.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _ok() async {
    if (!_can || _c.text.isEmpty) return;
    final p = _c.text;
    setState(() => _busy = true);
    _c.clear();
    try {
      await widget.onSubmit(p);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        // the field was switched off while checking (which drops the focus): without this a wrong try leaves a blank field that ignores the
        // keyboard until it is clicked again, which on a desktop looks like "I cannot type my password any more"
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _can) _focus.requestFocus();
        });
      }
    }
  }

  Widget _strength() {
    if (_c.text.isEmpty) return const SizedBox(height: 24);
    final (key, color) = switch (passwordStrength(_c.text)) {
      PasswordStrength.weak => ('pwd.weak', C.warn),
      PasswordStrength.ok => ('pwd.fair', C.textSec),
      PasswordStrength.strong => ('pwd.strong', C.success),
    };
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: SizedBox(height: 18, child: Text(tr(key), key: const Key('pwd-strength'), textAlign: TextAlign.center, style: TextStyle(color: color, fontSize: 12))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final left = _left;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(widget.title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
              if (widget.subtitle != null) ...[
                const SizedBox(height: 8),
                Text(widget.subtitle!, textAlign: TextAlign.center, style: const TextStyle(color: C.textSec, fontSize: 13)),
              ],
              const SizedBox(height: 20),
              TextField(
                key: const Key('pwd-field'),
                controller: _c,
                focusNode: _focus,
                enabled: _can,
                autofocus: true,
                obscureText: !_show,
                autocorrect: false,
                enableSuggestions: false,
                onSubmitted: (_) => _ok(),
                decoration: InputDecoration(
                  hintText: tr('pwd.field'),
                  suffixIcon: IconButton(
                    key: const Key('pwd-show'),
                    tooltip: _show ? tr('pwd.hide') : tr('pwd.show'),
                    icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                    onPressed: () => setState(() => _show = !_show),
                  ),
                ),
              ),
              if (widget.strengthHint) _strength(),
              SizedBox(
                height: widget.blocked != null ? 96 : 52,
                child: Center(
                  // checking the password stretches it with Argon2id (seconds on a slow computer): show that something is happening
                  child: _busy
                      ? const SizedBox(key: Key('pwd-busy'), width: 160, child: LinearProgressIndicator(color: C.primaryLight))
                      : Text(
                          widget.blocked ?? (left != null ? tr('pin.wait', {'time': fmtWait(left)}) : (widget.message ?? '')),
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: C.warn, fontSize: 13),
                        ),
                ),
              ),
              GradientButton(key: const Key('pwd-ok'), label: tr('common.continue'), onPressed: _can ? _ok : null),
              if (widget.footer != null) ...[
                const SizedBox(height: 16),
                Text(widget.footer!, textAlign: TextAlign.center, style: const TextStyle(color: C.muted, fontSize: 12)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Asks for the current password. [onVerified] gets it once it is right (the Gate decrypts the words with it, once).
class PasswordVerifyView extends StatefulWidget {
  const PasswordVerifyView({super.key, required this.store, required this.onVerified, this.subtitle, this.now, this.onExhausted});
  final PinStore store;
  final void Function(String password) onVerified;
  final String? subtitle;
  final DateTime Function()? now;

  /// Runs when the password is found dead (too many wrong tries): the caller leads the user to "Esqueci a senha".
  final VoidCallback? onExhausted;
  @override
  State<PasswordVerifyView> createState() => _PasswordVerifyViewState();
}

class _PasswordVerifyViewState extends State<PasswordVerifyView> {
  String? _message;
  DateTime? _until;
  bool _dead = false;

  void _die() {
    setState(() => _dead = true);
    widget.onExhausted?.call();
  }

  @override
  void initState() {
    super.initState();
    // a wait that started before the app was closed is still running, and a password that died stays dead
    widget.store.exhausted().then((dead) {
      if (mounted && dead) _die();
    }, onError: (_) {});
    widget.store.waitingUntil().then((u) {
      if (mounted && u != null) setState(() => _until = u);
    }, onError: (_) {});
  }

  Future<void> _submit(String pw) async {
    try {
      final r = await widget.store.verify(pw);
      if (!mounted) return;
      switch (r) {
        case PinOk():
          widget.onVerified(pw);
        case PinWrong(:final triesLeft):
          setState(() => _message = triesLeft == 1 ? tr('pwd.wrong1') : tr('pwd.wrongN', {'n': triesLeft}));
        case PinWait(:final until):
          setState(() {
            _until = until;
            _message = null;
          });
        case PinExhausted():
          _die();
      }
    } catch (_) {
      if (mounted) setState(() => _message = tr('pwd.unreadable'));
    }
  }

  @override
  Widget build(BuildContext context) => _PasswordPad(
    title: tr('pwd.enter'),
    subtitle: widget.subtitle,
    message: _message,
    waitUntil: _until,
    now: widget.now,
    blocked: _dead ? tr('pwd.dead', {'n': pinMaxFails}) : null,
    onSubmit: _submit,
  );
}

/// Sets a new password: typed twice. [onDone] gets it once it is stored (PinStore keeps only its Argon2id hash).
class PasswordCreateView extends StatefulWidget {
  const PasswordCreateView({super.key, required this.store, required this.onDone, this.title});
  final PinStore store;
  final void Function(String password) onDone;
  final String? title;
  @override
  State<PasswordCreateView> createState() => _PasswordCreateViewState();
}

class _PasswordCreateViewState extends State<PasswordCreateView> {
  String? _first;
  String? _message;

  Future<void> _submit(String pw) async {
    final first = _first;
    if (first == null) {
      final problem = walletPasswordProblem(pw);
      setState(() {
        _message = problem;
        if (problem == null) _first = pw;
      });
      return;
    }
    if (pw != first) {
      setState(() {
        _first = null;
        _message = tr('pwd.mismatch');
      });
      return;
    }
    try {
      await widget.store.set(pw);
      if (mounted) widget.onDone(pw);
    } catch (e) {
      if (mounted) {
        setState(() {
          _first = null;
          _message = tr('pwd.cannotSave', {'e': e});
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => _PasswordPad(
    key: ValueKey(_first == null),
    title: _first == null ? (widget.title ?? tr('pwd.create')) : tr('pwd.repeat'),
    subtitle: _first == null ? tr('pwd.createHint', {'min': passwordMinLength}) : tr('pwd.repeatHint'),
    message: _message,
    footer: tr('pwd.warn'),
    strengthHint: _first == null,
    onSubmit: _submit,
  );
}
