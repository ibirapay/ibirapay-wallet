// The gate's canonical LAB7 rows of /chain/balance (gate delta #6 report; pagcoin-wallet api/src/integrador_liquid.rs
// LAB7), verbatim: a confidential output self-blinded to index 7 of the abandon×11-about wallet (regtest tx
// cf00a33d…, vout 1, 6 confs) and its explicit twin (the txid is only a label there). The blinders are the output's
// own blinding factors in the node's DISPLAY order — rust/liquid-send/tests/lab7_row.rs signs this exact row and
// rebuilds both commitments from them, so a Dart test that keeps these strings byte for byte keeps that proof.

const lab7Confidential = <String, Object?>{
  'asset': 'e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139',
  'assetBlinder': 'afa605706bd168916de7f4d1dd994ffc1de4142e62ae898d89c499153e689de7',
  'assetCommitment': '0b8594effbe568cac54cda5b323242227cc16fa1b359fff066042515cb93b4b085',
  'confirmations': 6,
  'explicit': false,
  'index': 7,
  'scriptPubKey': '0014607cbdf31fd12a205a9a5c8d59759ab54d9ef87a',
  'txid': 'cf00a33d4c35530440b09689084231e04d05da08a0960be4394788a9449b61cb',
  'valueBlinder': '76410d4b02b70c2eacfff6fbeeb2bc1adc0527bd11fdb4598bc14259a40c80a0',
  'valueCommitment': '09f8b347d2830786c7d69b932bf4e482027aabc019dc9e192c9d7f5efee47dd1cd',
  'value_sat': 250000000,
  'vout': 1,
};

const lab7Explicit = <String, Object?>{
  'asset': 'e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139',
  'assetBlinder': null,
  'assetCommitment': null,
  'confirmations': 6,
  'explicit': true,
  'index': 7,
  'scriptPubKey': '0014607cbdf31fd12a205a9a5c8d59759ab54d9ef87a',
  'txid': 'cf00a33d4c35530440b09689084231e04d05da08a0960be4394788a9449b61cb',
  'valueBlinder': null,
  'valueCommitment': null,
  'value_sat': 250000000,
  'vout': 1,
};

/// The twelve keys of a delta #6 row.
const chainCoinKeys = {
  'txid', 'vout', 'index', 'asset', 'value_sat', 'confirmations', 'explicit', 'scriptPubKey',
  'assetCommitment', 'valueCommitment', 'assetBlinder', 'valueBlinder',
};
