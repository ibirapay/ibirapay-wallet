// Offline refusal table (review R3): every named local refusal must FIRE, without a node.
// Each row mutates a base plan; we assert the named code appears. The lab oracle (tests/lab)
// covers everything that needs consensus; this file covers the trust-boundary parsing.
// No unwrap/expect/panic! here either (owner rule): fallible helpers return Result and rows
// use ?; the assertion helpers use assert! (a test failure, not a production panic).

use elements::address::{Address, AddressParams, Payload};
use elements::bitcoin::hashes::Hash as _;
use elements::bitcoin::key::PrivateKey as WifKey;
use elements::bitcoin::NetworkKind;
use elements::secp256k1_zkp::{PublicKey, SecretKey, Secp256k1};
use rand_core::OsRng;

const POLICY: &str = "e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139";
const GEN: &str = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"; // G

fn conf_addr(
    params: &'static AddressParams,
    version: bech32::Fe32,
    program: &[u8],
    blinder: bool,
) -> Result<String, String> {
    let pk = PublicKey::from_slice(&elements_hex(GEN)?).map_err(|e| e.to_string())?;
    Ok(Address {
        payload: Payload::WitnessProgram {
            version,
            program: program.to_vec(),
        },
        params,
        blinding_pubkey: blinder.then_some(pk),
    }
    .to_string())
}

fn elements_hex(s: &str) -> Result<Vec<u8>, String> {
    hex::decode(s).map_err(|e| e.to_string())
}

/// A coherent P2WPKH input: sk -> pk -> script, with the matching WIF.
fn keypair(sk: &[u8; 32]) -> Result<(String, String), String> {
    let secp = Secp256k1::signing_only();
    let zkp_sk = SecretKey::from_slice(sk).map_err(|e| e.to_string())?;
    let pk = PublicKey::from_secret_key(&secp, &zkp_sk);
    let h = elements::bitcoin::hashes::hash160::Hash::hash(&pk.serialize());
    let script = format!("0014{}", hex::encode(h.to_byte_array()));
    let btc_sk = elements::bitcoin::secp256k1::SecretKey::from_slice(sk).map_err(|e| e.to_string())?;
    Ok((script, WifKey::new(btc_sk, NetworkKind::Main).to_wif().to_string()))
}

fn input_json(value_sat: u64, vout: u32) -> Result<serde_json::Value, String> {
    let (script, wif) = keypair(&[3u8; 32])?;
    Ok(serde_json::json!({
        "txid": "00".repeat(32), "vout": vout, "asset": POLICY,
        "value_sat": value_sat, "script_pubkey": script, "private_key": wif,
    }))
}

fn base_plan() -> Result<serde_json::Value, String> {
    Ok(serde_json::json!({
        "network": "elements", "policy_asset": POLICY,
        "inputs": [input_json(100_000, 0)?],
        "outputs": [{"address": conf_addr(&AddressParams::ELEMENTS, bech32::Fe32::Q, &[0xabu8; 20], true)?,
                     "asset": POLICY, "value_sat": 99_000}],
        "fee_sat": 1000,
    }))
}

/// Same shape the FFI returns (ERROR: prefix), so the assertions match the real contract.
fn sign(plan: &serde_json::Value) -> String {
    match liquid_send::build_and_sign(&mut OsRng, &plan.to_string()) {
        Ok(hex) => hex,
        Err(e) => format!("ERROR:{e}"),
    }
}

fn expect(plan: &serde_json::Value, code: &str) {
    let got = sign(plan);
    assert!(
        got.starts_with("ERROR:") && got.contains(code),
        "expected {code}, got {got}"
    );
}

fn expect_ok(plan: &serde_json::Value) {
    let got = sign(plan);
    assert!(!got.starts_with("ERROR:"), "must sign, got {got}");
}

#[test]
fn refusals_fire_without_a_node() -> Result<(), String> {
    // Structure and bounds — including the BOUNDARY: 20 valid inputs must SIGN (locks > vs >=).
    let mut p = base_plan()?;
    p["inputs"] = serde_json::json!([]);
    expect(&p, "ERR_INPUTS_EMPTY");

    let mut p = base_plan()?;
    p["inputs"] = serde_json::Value::Array(vec![serde_json::json!({"txid": "00".repeat(32),
        "vout": 0, "asset": POLICY, "value_sat": 1, "script_pubkey": "00", "private_key": "x"}); 21]);
    expect(&p, "ERR_INPUTS_TOO_MANY");

    let mut p = base_plan()?;
    p["inputs"] = serde_json::Value::Array(
        (0..20u32).map(|v| input_json(100_000, v)).collect::<Result<Vec<_>, _>>()?,
    );
    p["outputs"][0]["value_sat"] = serde_json::json!(1_999_000);
    expect_ok(&p);

    let mut p = base_plan()?;
    p["outputs"] = serde_json::json!([]);
    expect(&p, "ERR_OUTPUTS_EMPTY");

    for fee in [0u64, 2001] {
        let mut p = base_plan()?;
        p["fee_sat"] = serde_json::json!(fee);
        expect(&p, "ERR_FEE_RANGE");
    }

    // Policy pinned per network (both real networks): the lab asset is neither.
    for net in ["liquid", "liquidtestnet"] {
        let mut p = base_plan()?;
        p["network"] = serde_json::json!(net);
        p["outputs"][0]["address"] = serde_json::json!(
            conf_addr(&AddressParams::LIQUID_TESTNET, bech32::Fe32::Q, &[0xabu8; 20], true)?);
        expect(&p, "ERR_POLICY_ASSET");
    }

    // Addresses: wrong network, not confidential, not v0-20/32.
    let mut p = base_plan()?;
    p["outputs"][0]["address"] = serde_json::json!(
        conf_addr(&AddressParams::LIQUID, bech32::Fe32::Q, &[0xabu8; 20], true)?);
    expect(&p, "OUT_HRP");
    let mut p = base_plan()?;
    p["outputs"][0]["address"] = serde_json::json!(
        conf_addr(&AddressParams::ELEMENTS, bech32::Fe32::Q, &[0xabu8; 20], false)?);
    expect(&p, "OUT_NOT_CONFIDENTIAL");
    let mut p = base_plan()?;
    p["outputs"][0]["address"] = serde_json::json!(
        conf_addr(&AddressParams::ELEMENTS, bech32::Fe32::P, &[0xabu8; 32], true)?);
    expect(&p, "OUT_ADDRESS_TYPE");

    // Inputs: key does not own the script; blinder pair broken both ways;
    // confidential input without commitments; commitment disagrees with the blinder.
    let mut p = base_plan()?;
    p["inputs"][0]["private_key"] = serde_json::json!(keypair(&[7u8; 32])?.1);
    expect(&p, "IN_SCRIPT_MISMATCH");

    for zero_asset in [true, false] {
        let mut p = base_plan()?;
        p["inputs"][0]["asset_blinder"] =
            serde_json::json!(if zero_asset { "00".repeat(32) } else { "11".repeat(32) });
        p["inputs"][0]["value_blinder"] =
            serde_json::json!(if zero_asset { "11".repeat(32) } else { "00".repeat(32) });
        expect(&p, "exactly one zero blinder");
    }

    let mut p = base_plan()?;
    p["inputs"][0]["asset_blinder"] = serde_json::json!("11".repeat(32));
    p["inputs"][0]["value_blinder"] = serde_json::json!("22".repeat(32));
    expect(&p, "confidential input without commitments");

    let mut p = base_plan()?;
    p["inputs"][0]["asset_blinder"] = serde_json::json!("11".repeat(32));
    p["inputs"][0]["value_blinder"] = serde_json::json!("22".repeat(32));
    p["inputs"][0]["asset_commitment"] = serde_json::json!("ab".repeat(34));
    p["inputs"][0]["value_commitment"] = serde_json::json!("cd".repeat(33));
    expect(&p, "IN_COMMITMENT_MISMATCH");

    // Money: balance and duplicate coins (same outpoint twice — the 20-input row above
    // proves different-vout-on-same-txid is NOT a duplicate).
    let mut p = base_plan()?;
    p["outputs"][0]["value_sat"] = serde_json::json!(100_001);
    expect(&p, "ERR_BALANCE");

    let mut p = base_plan()?;
    p["inputs"] = serde_json::json!([p["inputs"][0].clone(), p["inputs"][0].clone()]);
    p["outputs"][0]["value_sat"] = serde_json::json!(199_000);
    expect(&p, "ERR_INPUTS_DUPLICATE");

    // A well-formed base plan actually signs (nothing refuses by accident).
    expect_ok(&base_plan()?);
    Ok(())
}

// The FFI success shape (slice 4, review PR#23 round 1): {"hex","txid"} where the txid IS the
// txid of that exact returned hex — a drift between the pair is the same bug class that made
// the C2 guard unprovable. Agreement with the NODE is proven in the lab (probe_ffi.py calls
// this cdylib over the real C ABI with ctypes).
#[test]
fn ffi_json_success_carries_the_txid_of_its_own_hex() -> Result<(), String> {
    let out = liquid_send::build_and_sign_json(&mut OsRng, &base_plan()?.to_string())?;
    let v: serde_json::Value = serde_json::from_str(&out).map_err(|e| format!("not json: {e} / {out}"))?;
    let hex = v["hex"].as_str().ok_or("no hex field")?;
    let txid = v["txid"].as_str().ok_or("no txid field")?;
    assert!(txid.len() == 64 && txid.chars().all(|c| c.is_ascii_hexdigit()), "txid is not hex64: {txid}");
    let reparsed: elements::Transaction = elements::encode::deserialize(
        &hex::decode(hex).map_err(|e| format!("returned hex is not hex: {e}"))?,
    )
    .map_err(|e| format!("returned hex does not parse: {e}"))?;
    assert_eq!(elements::encode::serialize_hex(&reparsed), hex, "hex round-trip drift");
    assert_eq!(txid, reparsed.txid().to_string(), "txid is not the txid of the returned hex");
    Ok(())
}

#[test]
fn ffi_json_refusals_are_still_refusals() -> Result<(), String> {
    let mut p = base_plan()?;
    p["network"] = serde_json::json!("mars");
    let e = liquid_send::build_and_sign_json(&mut OsRng, &p.to_string())
        .err()
        .ok_or("a bad network must be an Err, never a JSON success")?;
    assert!(e.contains("PLAN_NETWORK"), "{e}");
    Ok(())
}
