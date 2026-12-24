// P7 slice 4 — the signed (hex, txid) answer out (docs/LIQUID-SEND.md §6). The plan JSON IN is
// written by liquidPlanJson (liquid_send_policy.dart, the one reviewed and tested since PR#22) —
// one writer per contract, because plan.rs uses deny_unknown_fields and two writers drift. The
// native call is injected: the unit tests pin the contract, probe_ffi.py proved the real C ABI in
// the lab.
import 'dart:convert';


/// The crate's C ABI as a plain function (the plugin's LiquidSendLib.buildAndSign, or a fake in
/// tests). Contract: `ERROR:<CODE> <detail>` or the success JSON.
typedef NativeBuild = String Function(String planJson);

/// The two things a send intent must store (§4), read back from ONE answer. Any answer that is
/// not exactly the contract — bad JSON, a missing field, a txid that is not hex64 — is an error:
/// an unusable hex must never reach the store, because a variant we cannot describe is a variant
/// we can never prove spent (PR#23 review round 1).
(({String hex, String txid})?, String?) liquidReadBuilt(NativeBuild native, String planJson) {
  final answer = native(planJson);
  if (answer.startsWith('ERROR:')) return (null, answer.substring('ERROR:'.length));
  final Object? decoded;
  try {
    decoded = jsonDecode(answer);
  } catch (_) {
    return (null, 'FFI_ANSWER: not json');
  }
  if (decoded is! Map) return (null, 'FFI_ANSWER: not an object');
  final hex = decoded['hex'], txid = decoded['txid'];
  if (hex is! String || !RegExp(r'^(?:[0-9a-f]{2})+$').hasMatch(hex)) return (null, 'FFI_ANSWER: hex');
  if (txid is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(txid)) return (null, 'FFI_ANSWER: txid');
  return ((hex: hex, txid: txid), null);
}
