// The §6 self-checks: what we meant to encode must decode back, plus sign-and-verify.

use crate::build::{hex_bytes, Err};
use crate::build::ParsedInput;
use crate::plan::Plan;
use elements::confidential::{Asset, AssetBlindingFactor, Nonce, Value, ValueBlindingFactor};
use elements::secp256k1_zkp::{Message, SecretKey, Secp256k1};
use elements::sighash::SighashCache;
use elements::{
    Address, AssetId, CtLocation, CtLocationType, EcdsaSighashType, RangeProofMessage, Transaction,
};
use std::collections::BTreeMap;

pub(crate) fn a_commitment_hex(a: &Asset) -> Result<String, Err> {
    match a {
        Asset::Explicit(_) => Ok(String::new()),
        _ => Ok(hex::encode(elements::encode::serialize(a))),
    }
}

pub(crate) fn v_commitment_hex(v: &Value) -> Result<String, Err> {
    match v {
        Value::Explicit(_) => Ok(String::new()),
        _ => Ok(hex::encode(elements::encode::serialize(v))),
    }
}

/// Elements BIP143 commits the input's value CT, so this runs AFTER blinding.
/// Sign and verify in one pass: "verifica cada assinatura" (§6).
pub(crate) fn sign_inputs(
    secp: &Secp256k1<elements::secp256k1_zkp::All>,
    tx: &mut Transaction,
    ins: &[ParsedInput],
) -> Result<(), Err> {
    let mut digests = Vec::new();
    for (i, inp) in ins.iter().enumerate() {
        let mut cache = SighashCache::new(&*tx);
        digests.push(
            cache.segwitv0_sighash(
                i,
                &inp.script_code,
                inp.sighash_value.clone(),
                EcdsaSighashType::All,
            ),
        );
    }
    for (i, inp) in ins.iter().enumerate() {
        let msg = Message::from_digest_slice(digests[i].as_ref())
            .map_err(|e| format!("SIGN_SIGHASH: {e}"))?;
        // §2 low-R (assert (b) in §4 sizes the tx assuming 71-byte DER).
        let sig = secp.sign_ecdsa_low_r(&msg, &inp.sign_sk);
        let mut sig_bytes = sig.serialize_der().to_vec();
        sig_bytes.push(0x01); // EcdsaSighashType::All on the wire
        let pk = elements::secp256k1_zkp::PublicKey::from_secret_key(secp, &inp.sign_sk);
        let mut wit = elements::Witness::new();
        wit.push(&sig_bytes);
        wit.push(pk.serialize());
        tx.input[i].witness.script_witness = wit;
        secp.verify_ecdsa(&msg, &sig, &pk)
            .map_err(|e| format!("CHECK_SIGNATURE {i}: {e}"))?;
    }
    Ok(())
}

/// Every confidential output re-opened with the right primitive (§6, N6/F2/R3-7):
/// ours with TxOut::unblind under OUR blinder (proves we blinded to our own key);
/// theirs with the rangeproof rewind under the SENDER ECDH secret, receiver B re-parsed
/// from the address. Both assert (value, asset, vbf, abf) equal what we intended.
pub(crate) fn reopen_outputs(
    secp: &Secp256k1<elements::secp256k1_zkp::All>,
    tx: &Transaction,
    plan: &Plan,
    outs: &[(Address, AssetId)],
    blinds: &BTreeMap<
        CtLocation,
        (AssetBlindingFactor, ValueBlindingFactor, SecretKey),
    >,
) -> Result<(), Err> {
    for (oi, po) in plan.outputs.iter().enumerate() {
        // Transaction::blind keys output blinders by output index with type Input.
        let loc = CtLocation {
            input_index: oi,
            ty: CtLocationType::Input,
        };
        let (abf, vbf, eph) = blinds
            .get(&loc)
            .ok_or(format!("CHECK_REOPEN: no blind record for output {oi}"))?;
        let out = &tx.output[oi];

        if let Some(sk_hex) = &po.blinding_private_key {
            let sk = SecretKey::from_slice(&hex_bytes(sk_hex, "blinding_private_key")?)
                .map_err(|e| format!("PLAN_FIELD: blinding_private_key: {e}"))?;
            let got = out
                .unblind(secp, sk)
                .map_err(|e| format!("CHECK_REOPEN_OWN {oi}: blinded to another key? {e}"))?;
            if got.asset != outs[oi].1
                || got.value != po.value_sat
                || got.asset_bf != *abf
                || got.value_bf != *vbf
            {
                return Err(format!("CHECK_REOPEN_OWN {oi}: secrets differ from the plan"));
            }
        } else {
            let receiver_pk = outs[oi]
                .0
                .blinding_pubkey
                .ok_or(format!("INTERNAL: output {oi} without blinder"))?;
            let (sender_nonce, shared) = Nonce::with_ephemeral_sk(secp, *eph, &receiver_pk);
            if sender_nonce != out.nonce {
                return Err(format!(
                    "CHECK_REOPEN_NONCE {oi}: eph key does not bind this output"
                ));
            }
            let (value, asset) = match (out.value, out.asset) {
                (Value::Confidential(c), Asset::Confidential(g)) => (c, g),
                _ => return Err(format!("CHECK_REOPEN_FOREIGN {oi}: output not confidential")),
            };
            let rp = out
                .witness
                .rangeproof
                .as_ref()
                .ok_or(format!("CHECK_REOPEN_FOREIGN {oi}: no rangeproof"))?;
            let (opening, _) = rp
                .rewind(secp, value, shared, out.script_pubkey.as_bytes(), asset)
                .map_err(|e| format!("CHECK_REOPEN_FOREIGN {oi}: rewind: {e}"))?;
            if opening.value != po.value_sat || opening.blinding_factor != vbf.into_inner() {
                return Err(format!(
                    "CHECK_REOPEN_FOREIGN {oi}: value/vbf differ from the plan"
                ));
            }
            let msg_bytes = opening
                .message
                .as_ref()
                .split_first_chunk::<64>()
                .ok_or(format!("CHECK_REOPEN_FOREIGN {oi}: range message"))?
                .0;
            let msg = RangeProofMessage::from_byte_array(secp, *msg_bytes, &out.asset)
                .map_err(|e| format!("CHECK_REOPEN_FOREIGN {oi}: message: {e}"))?;
            if *msg.asset_id() != outs[oi].1 || *msg.blinding_factor() != *abf {
                return Err(format!(
                    "CHECK_REOPEN_FOREIGN {oi}: asset/abf differ from the plan"
                ));
            }
        }
    }
    Ok(())
}

pub(crate) fn check_fee_output(
    tx: &Transaction,
    policy: AssetId,
    fee_sat: u64,
) -> Result<(), Err> {
    let fee = tx.output.last().ok_or("CHECK_FEE: no outputs")?;
    if !fee.is_fee() {
        return Err("CHECK_FEE: last output is not a fee output".into());
    }
    if fee.asset.explicit() != Some(policy) || fee.value.explicit() != Some(fee_sat) {
        return Err("CHECK_FEE: fee output is not (policy asset, plan fee)".into());
    }
    Ok(())
}
