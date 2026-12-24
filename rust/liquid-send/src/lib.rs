// liquid-send: build + sign the wallet's confidential Liquid transactions (P6).
// The whole money path lives here; Dart selects coins and owns policy (docs/LIQUID-SEND.md).
// The ONLY unsafe in the crate is the FFI module below, enforced by the compiler:
#![deny(unsafe_code)]

pub mod build;
pub mod checks;
pub mod plan;

pub use build::{build_and_sign, build_and_sign_json};

/// C ABI for the Flutter side (cargokit path, same as the Spark SDK): JSON in, on success a
/// JSON object `{"hex":..,"txid":..}` (both hex, the txid derived from that exact hex), on
/// failure "ERROR:<CODE> <detail>". Free the result with liquid_free_str.
// Exception to the no-unsafe style rule — OWNER OK 2026-11-23, recorded before the cargokit
// slice: unavoidable at a C boundary. lib side safety: input null -> PLAN_JSON error, never
// dereferenced. The FREE side's safety is a CALLER contract for P7's binding: liquid_free_str
// may only be given a pointer returned by liquid_build_and_sign, and must be called on it
// exactly once.
#[allow(unsafe_code)]
mod ffi {
    use std::ffi::{c_char, CStr, CString};

    #[no_mangle]
    pub extern "C" fn liquid_build_and_sign(plan_json: *const c_char) -> *mut c_char {
        let result = std::panic::catch_unwind(|| {
            let s = unsafe {
                match plan_json.as_ref() {
                    Some(c) => CStr::from_ptr(c).to_str().ok(),
                    None => None,
                }
            };
            match s {
                Some(s) => crate::build::build_and_sign_json(&mut rand::rngs::OsRng, s),
                None => Err("PLAN_JSON: null or not utf8".to_string()),
            }
        });
        // The ERROR: prefix is part of the contract (Dart discriminates on it); and a panic
        // across extern "C" would abort the process, so it is caught and reported, never hex.
        let out = match result {
            Ok(Ok(hex)) => hex,
            Ok(Err(e)) => format!("ERROR:{e}"),
            Err(_) => "ERROR:PANIC".to_string(),
        };
        // CString refuses interior NULs; error text echoes plan parts, so sanitize.
        CString::new(out.replace('\0', "")).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
    }

    #[no_mangle]
    pub extern "C" fn liquid_free_str(s: *mut c_char) {
        if !s.is_null() {
            unsafe { drop(CString::from_raw(s)) }
        }
    }
}
