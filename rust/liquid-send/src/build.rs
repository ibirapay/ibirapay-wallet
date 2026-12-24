// build_and_sign: the whole money path (docs/LIQUID-SEND.md §6). Plan JSON in, signed hex out.
// Order is load-bearing: build explicit -> blind -> sign -> self-checks (checks.rs) -> hex.
// NOTE: elements 0.27 has its OWN Script/Witness/LockTime/Txid types; do not mix with bitcoin's.

use crate::checks;
use crate::plan::{Input, Output, Plan};
use elements::bitcoin::hashes::{hash160, Hash as _};
use elements::bitcoin::key::PrivateKey as WifKey;
use elements::confidential::{Asset, AssetBlindingFactor, Nonce, Value, ValueBlindingFactor};
use elements::secp256k1_zkp::{SecretKey, Secp256k1};
use elements::{
    Address, AddressParams, AssetId, LockTime, OutPoint, Sequence, Transaction, TxIn, TxOut,
    TxOutSecrets, Txid,
};
use rand_core::{CryptoRng, RngCore};
use std::collections::BTreeMap;

// Elements consensus value bound (MAX_SAT); at or over 2^52 the crate's rangeproof settings fail.
pub const MAX_VALUE: u64 = 1 << 52;

/// §3.3: the gate's /tx scans at most 20 inputs; building more would sign a tx we cannot
/// fully confirm later. Also stays far under the C surjection limit (256, aborts past it).
pub const MAX_INPUTS: usize = 20;

pub type Err = String;

pub fn hex_bytes(s: &str, field: &str) -> Result<Vec<u8>, Err> {
    hex::decode(s).map_err(|e| format!("PLAN_FIELD: {field}: {e}"))
}

pub fn hex_asset(s: &str, field: &str) -> Result<AssetId, Err> {
    // Elements hex for asset ids is display order (internal bytes reversed) — parse with the
    // crate's FromStr, never from_byte_array (that would silently flip the asset: P6 lab test).
    s.parse::<AssetId>().map_err(|e| format!("PLAN_FIELD: {field}: {e}"))
}

/// 32-byte scalar hex as the node's RPC prints it (display order) -> raw bytes for Rust.
fn hex_display32(s: &str, field: &str) -> Result<Vec<u8>, Err> {
    let mut b = hex_bytes(s, field)?;
    if b.len() != 32 {
        return Err(format!("PLAN_FIELD: {field}: not 32 bytes"));
    }
    b.reverse();
    Ok(b)
}

pub(crate) struct ParsedInput {
    pub(crate) outpoint: OutPoint,
    pub(crate) script_code: elements::Script, // BIP143 scriptCode: the P2PKH equivalent, NOT the witness program
    pub(crate) asset: AssetId,
    pub(crate) value_sat: u64,
    pub(crate) prevout: TxOut,        // what verify_tx_amt_proofs checks against
    pub(crate) secrets: TxOutSecrets, // what blinding/surjection uses
    pub(crate) sign_sk: SecretKey,
    pub(crate) sighash_value: Value, // Elements BIP143 commits the input's value CT
}

fn parse_input(
    secp: &Secp256k1<elements::secp256k1_zkp::All>,
    inp: &Input,
) -> Result<ParsedInput, Err> {
    if inp.value_sat == 0 || inp.value_sat >= MAX_VALUE {
        return Err(format!(
            "ERR_VALUE_RANGE: input {}:{} value out of range",
            inp.txid, inp.vout
        ));
    }
    let txid: Txid = inp
        .txid
        .parse()
        .map_err(|e| format!("PLAN_FIELD: txid: {e}"))?;
    let asset = hex_asset(&inp.asset, "input asset")?;

    // The key must own the script it claims to sign for (P2WPKH only; §5 scope).
    let wif = WifKey::from_wif(&inp.private_key).map_err(|e| format!("IN_WIF: {e}"))?;
    let sign_sk = SecretKey::from_slice(&wif.inner.secret_bytes())
        .map_err(|e| format!("IN_WIF: {e}"))?;
    let pk = elements::secp256k1_zkp::PublicKey::from_secret_key(secp, &sign_sk);
    let h160 = hash160::Hash::hash(&pk.serialize());
    let want: Vec<u8> = [&[0x00u8, 0x14][..], h160.as_ref()].concat();
    let spk = elements::Script::from_hex_no_prefix(&inp.script_pubkey)
        .map_err(|e| format!("PLAN_FIELD: script_pubkey: {e}"))?;
    if want != spk.as_bytes() {
        return Err(format!(
            "IN_SCRIPT_MISMATCH: {}:{} is not the WIF's P2WPKH script",
            inp.txid, inp.vout
        ));
    }
    // BIP143 scriptCode for P2WPKH (and elements segwitv0_sighash): the P2PKH equivalent.
    let script_code = elements::Script::from_hex_no_prefix(&format!(
        "76a914{}88ac",
        hex::encode(h160.to_byte_array())
    ))
    .map_err(|e| format!("INTERNAL: script_code: {e}"))?;

    // N6: recompute the prevout commitments from the secrets; compare against what the gate gave.
    // CONTRACT (measured in the lab, P6): the node's assetblinder/amountblinder hex is display
    // order (C++ uint256 = reversed bytes vs Rust scalars); commitments are raw serialized bytes
    // (no flip); blinding_private_key (dumpblindingkey) is raw (no flip).
    let (abf, vbf) = match (&inp.asset_blinder, &inp.value_blinder) {
        (Some(a), Some(v)) => (
            AssetBlindingFactor::from_slice(&hex_display32(a, "asset_blinder")?)
                .map_err(|e| format!("PLAN_FIELD: asset_blinder: {e}"))?,
            ValueBlindingFactor::from_slice(&hex_display32(v, "value_blinder")?)
                .map_err(|e| format!("PLAN_FIELD: value_blinder: {e}"))?,
        ),
        (None, None) => (AssetBlindingFactor::zero(), ValueBlindingFactor::zero()),
        _ => return Err("PLAN_FIELD: asset_blinder/value_blinder must come in pairs".into()),
    };
    let explicit = abf == AssetBlindingFactor::zero() && vbf == ValueBlindingFactor::zero();
    if (abf == AssetBlindingFactor::zero()) != (vbf == ValueBlindingFactor::zero()) {
        return Err(format!(
            "PLAN_FIELD: {}:{} exactly one zero blinder",
            inp.txid, inp.vout
        ));
    }

    let (asset_ct, value_ct, sighash_value) = if explicit {
        (
            Asset::Explicit(asset),
            Value::Explicit(inp.value_sat),
            Value::Explicit(inp.value_sat),
        )
    } else {
        let a = Asset::new_confidential(secp, asset, abf);
        let v = Value::new_confidential_from_assetid(secp, inp.value_sat, asset, vbf, abf);
        (a, v.clone(), v)
    };

    // N6: a confidential prevout MUST carry both commitments — a Dart mapping that drops them
    // would silently skip the "we see the same coins the app showed" guarantee (§6).
    if !explicit && (inp.asset_commitment.is_none() || inp.value_commitment.is_none()) {
        return Err(format!(
            "PLAN_FIELD: {}:{} confidential input without commitments",
            inp.txid, inp.vout
        ));
    }
    if let Some(want) = &inp.asset_commitment {
        if checks::a_commitment_hex(&asset_ct)? != want.to_lowercase() {
            return Err(format!(
                "IN_COMMITMENT_MISMATCH: {}:{} asset",
                inp.txid, inp.vout
            ));
        }
    }
    if let Some(want) = &inp.value_commitment {
        if checks::v_commitment_hex(&value_ct)? != want.to_lowercase() {
            return Err(format!(
                "IN_COMMITMENT_MISMATCH: {}:{} value",
                inp.txid, inp.vout
            ));
        }
    }

    let prevout = TxOut {
        asset: asset_ct,
        value: value_ct,
        nonce: Nonce::Null,
        script_pubkey: spk,
        witness: Default::default(),
    };
    let secrets = TxOutSecrets::new(asset, abf, inp.value_sat, vbf);

    Ok(ParsedInput {
        outpoint: OutPoint::new(txid, inp.vout),
        script_code,
        asset,
        value_sat: inp.value_sat,
        prevout,
        secrets,
        sign_sk,
        sighash_value,
    })
}

fn parse_output(out: &Output, params: &'static AddressParams) -> Result<(Address, AssetId), Err> {
    if out.value_sat == 0 || out.value_sat >= MAX_VALUE {
        return Err("ERR_VALUE_RANGE: output value out of range".into());
    }
    let addr: Address = out
        .address
        .parse()
        .map_err(|e| format!("OUT_ADDRESS: {}: {e}", out.address))?;
    if addr.params != params {
        return Err(format!("OUT_HRP: {} is not on the plan's network", out.address));
    }
    if addr.blinding_pubkey.is_none() {
        return Err(format!("OUT_NOT_CONFIDENTIAL: {}", out.address));
    }
    // §5 v1: P2WPKH/P2WSH only. from_str also accepts witness v1..16 and legacy confidential
    // (VJL...) addresses; a v2+ program would be unspendable by the recipient (finding 8).
    match addr.payload {
        elements::address::Payload::WitnessProgram { version, ref program }
            if version.to_u8() == 0 && matches!(program.len(), 20 | 32) => {}
        _ => return Err(format!("OUT_ADDRESS_TYPE: {} is not v0 P2WPKH/P2WSH", out.address)),
    }
    Ok((addr, hex_asset(&out.asset, "output asset")?))
}

pub fn build_and_sign<R: RngCore + CryptoRng>(
    rng: &mut R,
    plan_json: &str,
) -> Result<String, Err> {
    let plan: Plan = serde_json::from_str(plan_json).map_err(|e| format!("PLAN_JSON: {e}"))?;
    let params = match plan.network.as_str() {
        "liquid" => &AddressParams::LIQUID,
        "liquidtestnet" => &AddressParams::LIQUID_TESTNET,
        "elements" => &AddressParams::ELEMENTS,
        _ => return Err("PLAN_NETWORK: must be liquid|liquidtestnet|elements".into()),
    };
    let policy = hex_asset(&plan.policy_asset, "policy_asset")?;
    // The policy asset is explicit in the plan (the lab chain has no reserved id) but on the
    // real chains it is fixed — a DePix id passed as policy would pay the fee in DePix.
    match plan.network.as_str() {
        "liquid" if policy != AssetId::LIQUID_BTC => return Err("ERR_POLICY_ASSET: not L-BTC".into()),
        "liquidtestnet" if policy != AssetId::LIQUIDTESTNET_BTC =>
            return Err("ERR_POLICY_ASSET: not L-BTC (testnet)".into()),
        _ => {}
    }
    if plan.inputs.is_empty() {
        return Err("ERR_INPUTS_EMPTY".into());
    }
    // §3.3/§4: the gate scans at most ~20 inputs; the C surjection lib ABORTS (not panics —
    // uncatchable across extern "C") past 256. Refuse beyond our own cap, before any C call.
    if plan.inputs.len() > MAX_INPUTS {
        return Err(format!("ERR_INPUTS_TOO_MANY: {} > {}", plan.inputs.len(), MAX_INPUTS));
    }
    if plan.outputs.is_empty() {
        return Err("ERR_OUTPUTS_EMPTY".into());
    }
    // Absolute cap from §4 — a Dart units bug must burn a refusal, not the money.
    if plan.fee_sat == 0 || plan.fee_sat > 2_000 {
        return Err("ERR_FEE_RANGE".into());
    }

    let secp = Secp256k1::new();
    let ins: Vec<ParsedInput> = plan
        .inputs
        .iter()
        .map(|i| parse_input(&secp, i))
        .collect::<Result<_, _>>()?;
    // Keyed on the PARSED outpoint, so upper/lower-case txid spellings of one coin collide.
    let mut seen: std::collections::BTreeSet<OutPoint> = Default::default();
    for i in &ins {
        if !seen.insert(i.outpoint) {
            return Err("ERR_INPUTS_DUPLICATE: same prevout twice in the plan".into());
        }
    }
    let outs: Vec<(Address, AssetId)> = plan
        .outputs
        .iter()
        .map(|o| parse_output(o, params))
        .collect::<Result<_, _>>()?;

    // Balance per asset, before any cryptography (a clear error beats a blind-time failure).
    let mut bal: BTreeMap<AssetId, i128> = Default::default();
    for i in &ins {
        *bal.entry(i.asset).or_default() += i.value_sat as i128;
    }
    for (po, (_, asset)) in plan.outputs.iter().zip(&outs) {
        *bal.entry(*asset).or_default() -= po.value_sat as i128;
    }
    *bal.entry(policy).or_default() -= plan.fee_sat as i128;
    if bal.values().any(|v| *v != 0) {
        return Err("ERR_BALANCE: inputs - outputs - fee != 0 per asset".into());
    }

    // §6/F2: an output that pays an ADDRESS WE OWN (script equals one of the input scripts —
    // the v1 wallet has one key, so change always does) must carry its blinding_private_key,
    // otherwise it would be checked only by the foreign rewind, which proves nothing about
    // the key (review finding 5).
    for (po, (addr, _)) in plan.outputs.iter().zip(&outs) {
        if po.blinding_private_key.is_none()
            && ins.iter().any(|i| i.prevout.script_pubkey.as_bytes() == addr.script_pubkey().as_bytes())
        {
            return Err(format!(
                "OUT_OWN_KEY_NO_BLINDER: {} is our own script but carries no blinding_private_key",
                po.address
            ));
        }
    }

    // 1. Explicit tx; blinded outputs carry the RECEIVER BLINDER PK as the nonce (the crate's
    //    documented prepare step for Transaction::blind; blind() replaces it with the ECDH nonce).
    let mut tx = Transaction {
        version: 2,
        lock_time: LockTime::ZERO,
        input: ins
            .iter()
            .map(|i| TxIn {
                previous_output: i.outpoint,
                is_pegin: false,
                script_sig: Default::default(),
                // §2/§8.5: nSequence = 0xffffffff, no RBF in v1 — the 2x rebuild must COLLIDE
                // with our unmined variant (txn-mempool-conflict -> §3.2 lookup path), never
                // silently replace it.
                sequence: Sequence::MAX,
                asset_issuance: Default::default(),
                witness: Default::default(),
            })
            .collect(),
        output: Vec::new(),
    };
    for (po, (addr, asset)) in plan.outputs.iter().zip(&outs) {
        tx.output.push(TxOut {
            asset: Asset::Explicit(*asset),
            value: Value::Explicit(po.value_sat),
            nonce: Nonce::from_commitment(
                &addr.blinding_pubkey.ok_or("INTERNAL: output without blinder")?.serialize(),
            )
            .map_err(|e| format!("OUT_NONCE: {e}"))?,
            script_pubkey: addr.script_pubkey(),
            witness: Default::default(),
        });
    }
    tx.output.push(TxOut::new_fee(plan.fee_sat, policy));

    let in_secrets: Vec<TxOutSecrets> = ins.iter().map(|i| i.secrets.clone()).collect();
    let blinds = tx
        .blind(rng, &secp, &in_secrets, false)
        .map_err(|e| format!("BLIND: {e}"))?;

    // 2. Sign (Elements BIP143 commits the input's value CT, so sign AFTER blinding).
    checks::sign_inputs(&secp, &mut tx, &ins)?;

    // 3. Self-checks (§6): everything we meant to encode must decode back, from the outside.
    let prevouts: Vec<TxOut> = ins.iter().map(|i| i.prevout.clone()).collect();
    tx.verify_tx_amt_proofs(&secp, &prevouts)
        .map_err(|e| format!("CHECK_AMT_PROOFS: {e}"))?;
    checks::reopen_outputs(&secp, &tx, &plan, &outs, &blinds)?;
    checks::check_fee_output(&tx, policy, plan.fee_sat)?;

    Ok(elements::encode::serialize_hex(&tx))
}

/// The FFI success shape (P7 slice 4): the app's intent record must hold the hex AND its own
/// txid — the txid is a property of the hex, never a gate answer (review PR#23 round 1: without
/// it the C2 guard could never close). It is computed HERE, from the hex being returned: the pair
/// is re-derived from one re-parse of that hex, so it cannot drift apart. Both fields are hex
/// by construction, so the JSON needs no escaping; the error shape ("ERROR:<CODE> <detail>")
/// and the sign_plan oracle (hex only) are unchanged.
pub fn build_and_sign_json<R: RngCore + CryptoRng>(
    rng: &mut R,
    plan_json: &str,
) -> Result<String, Err> {
    let hex = build_and_sign(rng, plan_json)?;
    let tx: Transaction = elements::encode::deserialize(&hex::decode(&hex).map_err(|e| format!("INTERNAL_TXID: {e}"))?)
        .map_err(|e| format!("INTERNAL_TXID: {e}"))?;
    Ok(format!("{{\"hex\":\"{hex}\",\"txid\":\"{}\"}}", tx.txid()))
}
