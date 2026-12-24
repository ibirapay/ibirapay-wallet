// Cross-repo contract (app delta #6, gate delta #6): the gate's canonical LAB7 row of /chain/balance — a
// confidential output self-blinded to index 7 of the abandon×11-about wallet (regtest tx cf00a33d…, vout 1, 2.5
// L-BTC) — goes into a plan EXACTLY as the app passes it through: assetBlinder/valueBlinder in the node's DISPLAY
// order (this crate un-reverses them, build.rs hex_display32), commitments as serialized bytes. The crate must
// accept the row and the commitments it rebuilds from (asset, value, factors) must BE the gate's (N6) — anything
// else is IN_COMMITMENT_MISMATCH on every confidential send.
// The constants are the gate's report verbatim (pagcoin-wallet api/src/integrador_liquid.rs LAB7). The index-7 key
// was derived apart (pure-python BIP32, m/84'/1776'/0'/0/7) and its P2WPKH is the row's scriptPubKey — checked here.
// No unwrap/expect/panic! (owner rule): fallible helpers return Result.

use elements::address::{Address, AddressParams, Payload};
use elements::bitcoin::hashes::Hash as _;
use elements::bitcoin::key::PrivateKey as WifKey;
use elements::bitcoin::NetworkKind;
use elements::secp256k1_zkp::{PublicKey, SecretKey, Secp256k1};
use rand_core::OsRng;

const LAB7_TXID: &str = "cf00a33d4c35530440b09689084231e04d05da08a0960be4394788a9449b61cb";
const LAB7_VOUT: u32 = 1;
const LAB7_ASSET: &str = "e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139"; // the lab's policy asset
const LAB7_VALUE: u64 = 250_000_000;
const LAB7_SCRIPT: &str = "0014607cbdf31fd12a205a9a5c8d59759ab54d9ef87a";
const LAB7_ASSET_BLINDER: &str = "afa605706bd168916de7f4d1dd994ffc1de4142e62ae898d89c499153e689de7";
const LAB7_VALUE_BLINDER: &str = "76410d4b02b70c2eacfff6fbeeb2bc1adc0527bd11fdb4598bc14259a40c80a0";
const LAB7_ASSET_COMMITMENT: &str = "0b8594effbe568cac54cda5b323242227cc16fa1b359fff066042515cb93b4b085";
const LAB7_VALUE_COMMITMENT: &str = "09f8b347d2830786c7d69b932bf4e482027aabc019dc9e192c9d7f5efee47dd1cd";
/// m/84'/1776'/0'/0/7 of abandon×11 about — the key the row's script belongs to.
const SK7: &str = "e02b5e427fd8ea14b830b123867c67ea44ae2a476eaaddeb1977bcbe36e6a2e2";
/// HMAC-SHA256(SLIP-77 master, LAB7_SCRIPT): the script's blinding KEY (it opens the output, pagcoin-wallet
/// api/tests/unblind_selfblinded.rs) — NOT a blinding FACTOR of the output.
const SLIP77_BLINDER7: &str = "ed6f3545e9657952555600064bcd64026bd58db52d8be28434ba0b27b572e9cf";
const GEN: &str = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"; // G
const FEE: u64 = 1000;

fn wif7() -> Result<String, String> {
    let sk = hex::decode(SK7).map_err(|e| e.to_string())?;
    let secp = Secp256k1::signing_only();
    let pk = PublicKey::from_secret_key(&secp, &SecretKey::from_slice(&sk).map_err(|e| e.to_string())?);
    let h = elements::bitcoin::hashes::hash160::Hash::hash(&pk.serialize());
    let script = format!("0014{}", hex::encode(h.to_byte_array()));
    if script != LAB7_SCRIPT {
        return Err(format!("SK7 is not the key of the LAB7 script: {script}"));
    }
    let btc_sk = elements::bitcoin::secp256k1::SecretKey::from_slice(&sk).map_err(|e| e.to_string())?;
    Ok(WifKey::new(btc_sk, NetworkKind::Test).to_wif())
}

fn recipient() -> Result<String, String> {
    let pk = PublicKey::from_slice(&hex::decode(GEN).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    Ok(Address {
        payload: Payload::WitnessProgram { version: bech32::Fe32::Q, program: vec![0xab; 20] },
        params: &AddressParams::ELEMENTS,
        blinding_pubkey: Some(pk),
    }
    .to_string())
}

/// The plan input the app builds from the row (lib/liquid_send_policy.dart liquidPlanJson): the row's fields
/// passed through untouched, plus our script and WIF.
fn plan(input: serde_json::Value) -> Result<serde_json::Value, String> {
    Ok(serde_json::json!({
        "network": "elements", "policy_asset": LAB7_ASSET,
        "inputs": [input],
        "outputs": [{"address": recipient()?, "asset": LAB7_ASSET, "value_sat": LAB7_VALUE - FEE}],
        "fee_sat": FEE,
    }))
}

fn confidential_input(asset_blinder: &str, value_blinder: &str) -> Result<serde_json::Value, String> {
    Ok(serde_json::json!({
        "txid": LAB7_TXID, "vout": LAB7_VOUT, "asset": LAB7_ASSET, "value_sat": LAB7_VALUE,
        "script_pubkey": LAB7_SCRIPT, "private_key": wif7()?,
        "asset_blinder": asset_blinder, "value_blinder": value_blinder,
        "asset_commitment": LAB7_ASSET_COMMITMENT, "value_commitment": LAB7_VALUE_COMMITMENT,
    }))
}

fn sign(plan: &serde_json::Value) -> Result<String, String> {
    liquid_send::build_and_sign(&mut OsRng, &plan.to_string())
}

fn reversed(display: &str) -> Result<String, String> {
    let mut b = hex::decode(display).map_err(|e| e.to_string())?;
    b.reverse();
    Ok(hex::encode(b))
}

#[test]
fn the_gate_lab7_row_signs_and_its_commitments_rebuild() -> Result<(), String> {
    let hex = sign(&plan(confidential_input(LAB7_ASSET_BLINDER, LAB7_VALUE_BLINDER)?)?)
        .map_err(|e| format!("the canonical LAB7 row must sign, got {e}"))?;
    let tx: elements::Transaction = elements::encode::deserialize(&hex::decode(&hex).map_err(|e| e.to_string())?)
        .map_err(|e| format!("signed hex does not parse: {e}"))?;
    assert_eq!(tx.input.len(), 1);
    assert_eq!(tx.input[0].previous_output.txid.to_string(), LAB7_TXID);
    assert_eq!(tx.input[0].previous_output.vout, LAB7_VOUT);
    Ok(())
}

#[test]
fn the_lab7_factors_are_display_order_and_the_check_is_live() -> Result<(), String> {
    // the same factors in Rust (serialized) order: the crate would read other scalars — the contract is display order
    let flipped = sign(&plan(confidential_input(&reversed(LAB7_ASSET_BLINDER)?, &reversed(LAB7_VALUE_BLINDER)?)?)?);
    assert!(matches!(&flipped, Err(e) if e.contains("IN_COMMITMENT_MISMATCH")), "flipped factors: {flipped:?}");

    // the script's SLIP-77 key is not a factor of the output (the app must never derive one for a plan)
    let derived = sign(&plan(confidential_input(SLIP77_BLINDER7, SLIP77_BLINDER7)?)?);
    assert!(matches!(&derived, Err(e) if e.contains("IN_COMMITMENT_MISMATCH")), "SLIP-77 as factor: {derived:?}");

    // one factor right, the other not: still a mismatch (each commitment is checked)
    let half = sign(&plan(confidential_input(LAB7_ASSET_BLINDER, SLIP77_BLINDER7)?)?);
    assert!(matches!(&half, Err(e) if e.contains("IN_COMMITMENT_MISMATCH") && e.contains("value")), "{half:?}");

    // a commitment one byte off: the gate's row is what is compared, byte for byte
    let mut p = plan(confidential_input(LAB7_ASSET_BLINDER, LAB7_VALUE_BLINDER)?)?;
    p["inputs"][0]["asset_commitment"] = serde_json::json!(format!("{}86", &LAB7_ASSET_COMMITMENT[..64]));
    let off = sign(&p);
    assert!(matches!(&off, Err(e) if e.contains("IN_COMMITMENT_MISMATCH") && e.contains("asset")), "{off:?}");
    Ok(())
}

#[test]
fn the_explicit_lab7_row_signs_without_factors() -> Result<(), String> {
    // the gate's EXPLICIT twin (blinders and commitments null): the app sends none of the four keys
    let input = serde_json::json!({
        "txid": LAB7_TXID, "vout": LAB7_VOUT, "asset": LAB7_ASSET, "value_sat": LAB7_VALUE,
        "script_pubkey": LAB7_SCRIPT, "private_key": wif7()?,
    });
    sign(&plan(input)?).map_err(|e| format!("an explicit row must sign, got {e}"))?;
    Ok(())
}
