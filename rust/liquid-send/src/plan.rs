// The FFI plan contract (docs/LIQUID-SEND.md §6): the plan carries the network EXPLICITLY
// (policy asset + network for the address HRP) — regtest and mainnet differ in both.
// Field names mirror the gate's /utxos rows (§2/P2) so a plan line IS a UTXO line plus keys.

use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)] // Dart and Rust drift must fail loudly, never silently (money path).
pub struct Plan {
    /// "liquid" | "liquidtestnet" | "elements" (elementregtest lab). Selects the address
    /// params; every output address must parse under exactly these params.
    pub network: String,
    /// Policy asset, hex64. The fee output is always this asset (B1).
    pub policy_asset: String,
    pub inputs: Vec<Input>,
    /// Recipients and change, in order. The fee output is appended by the builder, last.
    pub outputs: Vec<Output>,
    pub fee_sat: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Input {
    pub txid: String,
    pub vout: u32,
    /// asset hex64 (as in /utxos).
    pub asset: String,
    pub value_sat: u64,
    /// From /utxos: the node's unblinding gave these; None = the prevout is explicit.
    #[serde(default)]
    pub asset_blinder: Option<String>,
    #[serde(default)]
    pub value_blinder: Option<String>,
    /// The gate's commitments for this prevout; when present we recompute from the secrets
    /// and refuse on mismatch (N6: the Rust must see the SAME coins the app was shown).
    #[serde(default)]
    pub asset_commitment: Option<String>,
    #[serde(default)]
    pub value_commitment: Option<String>,
    /// scriptPubKey hex of the prevout (the app's own P2WPKH script).
    pub script_pubkey: String,
    /// WIF of the key that owns script_pubkey.
    pub private_key: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Output {
    /// Confidential address (blech32 with blinding key) — §5 v1 accepts only these.
    pub address: String,
    pub asset: String,
    pub value_sat: u64,
    /// Set for OUR OWN outputs (change): lets the Rust do the §6/F2 check with
    /// TxOut::unblind under our blinder — a blind to the wrong key fails HERE, not in P7.
    #[serde(default)]
    pub blinding_private_key: Option<String>,
}
