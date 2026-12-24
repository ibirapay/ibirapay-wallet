// The C ABI of the wallet's liquid-send crate (docs/LIQUID-SEND.md §6). This file is a thin,
// honest wrapper: two symbols, one call each, and the crate's contract documented where a caller
// would otherwise guess it. The real ABI is proven in the lab (probe_ffi.py calls these exact
// three calls over ctypes); `buildAndSign` never throws so the caller can branch only on the
// ERROR: prefix the crate guarantees.
import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart';

typedef _BuildAndSignC = ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>);
typedef _BuildAndSignDart = ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>);
typedef _FreeStrC = ffi.Void Function(ffi.Pointer<Utf8>);

class LiquidSendLib {
  LiquidSendLib._(ffi.DynamicLibrary lib)
      : _build = lib.lookupFunction<_BuildAndSignC, _BuildAndSignDart>('liquid_build_and_sign'),
        _free = lib.lookupFunction<_FreeStrC, void Function(ffi.Pointer<Utf8>)>('liquid_free_str');

  /// The library cargokit builds from rust/liquid-send into the APK (Android), and the same file
  /// tool/build-linux.sh copies into the desktop bundle. Tests pass an absolute path to a
  /// host-built cdylib instead.
  factory LiquidSendLib.open({String path = 'libliquid_send.so'}) => LiquidSendLib._(ffi.DynamicLibrary.open(path));

  final _BuildAndSignDart _build;
  final void Function(ffi.Pointer<Utf8>) _free;

  /// Plan JSON in (the shape rust/liquid-send/src/plan.rs accepts), and out either
  /// `ERROR:<CODE> <detail>` for every refusal — including a null/panic at the C boundary, which
  /// the crate answers rather than crashing the process — or the success JSON `{"hex":..,"txid":..}`
  /// whose txid is the txid of that exact hex. The result string is copied out before the crate's
  /// allocation is freed: exactly once, only a pointer build_and_sign returned (the crate's stated
  /// caller contract).
  String buildAndSign(String planJson) {
    final plan = planJson.toNativeUtf8();
    try {
      final answer = _build(plan);
      if (answer == ffi.nullptr) return 'ERROR:FFI_NULL'; // the crate answers null today; never trust that it must
      try {
        return answer.toDartString();
      } finally {
        _free(answer);
      }
    } finally {
      calloc.free(plan);
    }
  }
}
