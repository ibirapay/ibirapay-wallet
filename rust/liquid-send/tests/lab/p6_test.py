#!/usr/bin/env python3
# P6 ORACLE TEST (docs/LIQUID-SEND.md §7): Rust builds+signs a plan -> the node accepts,
# mines, and the receiving wallet sees exactly the intended (value, asset). Then round 2
# spends the confidential change with the gate's blinder/commitment fields. Run against the
# lab in ~/elements-*/ (elementregtest, rpc 127.0.0.1:18443) after probe6.py says LAB_OK.
import json, base64, os, subprocess, urllib.request

DATA = "/tmp/p6-lab3/data"
SIGN = os.path.expanduser("~/src/ibirapay-wallet/rust/liquid-send/target/release/sign_plan")
cookie = open(os.path.join(DATA, "elementregtest/.cookie")).read().strip()
POLICY = "e4fcd08d270c9079c23106baa02fee13e51c089d25c6f96f4d7065d5ee05f139"

def rpc(method, *params, wallet="lab"):
    url = "http://127.0.0.1:18443/wallet/" + wallet if wallet else "http://127.0.0.1:18443"
    body = json.dumps({"jsonrpc": "1.0", "id": "p", "method": method, "params": list(params)}).encode()
    req = urllib.request.Request(url, data=body)
    req.add_header("Authorization", "Basic " + base64.b64encode(cookie.encode()).decode())
    try:
        data = urllib.request.urlopen(req, timeout=300).read()
    except urllib.error.HTTPError as e:
        data = e.read()
    r = json.loads(data)
    if r["error"]:
        raise RuntimeError(f"{method}: {r['error']}")
    return r["result"]

def sign(plan):
    out = subprocess.run([SIGN], input=json.dumps(plan), capture_output=True, text=True)
    return out.stdout.strip()

def new_addr(label, kind):
    a = rpc("getnewaddress", label, kind)
    return a, (rpc("dumpblindingkey", a) if kind == "blech32" else None)

def inp_of(x, addr, wif):  # the gate's exact /utxos fields, whatever the node holds
    d = {"txid": x["txid"], "vout": x["vout"], "asset": x["asset"],
         "value_sat": int(round(x["amount"] * 1e8)),
         "script_pubkey": rpc("getaddressinfo", addr)["scriptPubKey"], "private_key": wif}
    if "amountcommitment" in x:
        d.update({"asset_blinder": x["assetblinder"], "value_blinder": x["amountblinder"],
                  "asset_commitment": x["assetcommitment"], "value_commitment": x["amountcommitment"]})
    return d

def expect_err(plan, code):
    got = sign(plan)
    assert got.startswith("ERROR:" + code), f"expected {code}, got {got[:80]}"

results = {}

# ---- setup: an explicit P2WPKH coin the Rust owns via WIF ----
p2wpkh = rpc("getnewaddress", "p6in", "bech32")
info = rpc("getaddressinfo", p2wpkh)
assert info["scriptPubKey"].startswith("0014"), f"not P2WPKH: {info}"
wif = rpc("dumpprivkey", p2wpkh)
fund_tx = rpc("sendtoaddress", p2wpkh, 2.0)
rpc("generatetoaddress", 2, rpc("getnewaddress"))
utxos = [x for x in rpc("listunspent", 1, 9999999, [p2wpkh]) if isinstance(x, dict)]
assert len(utxos) == 1, f"expected 1 funding utxo, got {len(utxos)}"
u = utxos[0]
assert "commitment" not in u, "funding utxo should be explicit"
in_value = int(round(u["amount"] * 1e8))

# ---- v1: explicit input -> blinded recipient + blinded change + explicit fee ----
rec, _ = new_addr("p6out", "blech32")
chg, chg_bk = new_addr("p6chg", "blech32")
FEE = 1000
REC = 150_000_000
plan1 = {
    "network": "elements", "policy_asset": POLICY,
    "inputs": [{"txid": u["txid"], "vout": u["vout"], "asset": u["asset"], "value_sat": in_value,
                "script_pubkey": info["scriptPubKey"], "private_key": wif}],
    "outputs": [{"address": rec, "asset": u["asset"], "value_sat": REC},
                {"address": chg, "asset": u["asset"], "value_sat": in_value - REC - FEE,
                 "blinding_private_key": chg_bk}],
    "fee_sat": FEE,
}
hex1 = sign(plan1)
assert hex1 and not hex1.startswith("ERROR:"), hex1
acc = rpc("testmempoolaccept", [hex1])
assert acc and acc[0].get("allowed") is True, f"testmempoolaccept: {acc}"
txid1 = rpc("sendrawtransaction", hex1)
dec = rpc("decoderawtransaction", hex1)
results["tx1_sizes"] = {k: dec.get(k) for k in ("size", "vsize", "weight", "discountvsize", "discountweight")}
rpc("generatetoaddress", 1, rpc("getnewaddress"))

lu = [x for x in rpc("listunspent", 1, 9999999, [rec]) if isinstance(x, dict)]
assert len(lu) == 1 and lu[0]["txid"] == txid1 and lu[0]["amount"] == 1.5, f"recipient view: {lu}"
assert lu[0]["asset"] == POLICY
lu_chg = [x for x in rpc("listunspent", 1, 9999999, [chg]) if isinstance(x, dict)]
assert len(lu_chg) == 1 and lu_chg[0]["amount"] * 1e8 == in_value - REC - FEE, f"change view: {lu_chg}"
results["tx1"] = {"accepted_and_mined": True, "recipient_sees": 1.5, "change_sees": in_value - REC - FEE,
                  "node_weight_eq_rust_decode": rpc("getrawtransaction", txid1, True, rpc("getbestblockhash"))["weight"] == dec["weight"]}

# ---- v2: spend the CONFIDENTIAL change (gate fields verbatim; no-change case: 1 CT out) ----
c = lu_chg[0]
rec2, _ = new_addr("p6out2", "blech32")
in2 = int(round(c["amount"] * 1e8))
plan2 = {
    "network": "elements", "policy_asset": POLICY,
    "inputs": [inp_of(c, chg, rpc("dumpprivkey", chg))],
    "outputs": [{"address": rec2, "asset": c["asset"], "value_sat": in2 - FEE}],
    "fee_sat": FEE,
}
hex2 = sign(plan2)
assert not hex2.startswith("ERROR:"), hex2
txid2 = rpc("sendrawtransaction", hex2)
rpc("generatetoaddress", 1, rpc("getnewaddress"))
lu2 = [x for x in rpc("listunspent", 1, 9999999, [rec2]) if isinstance(x, dict)]
assert len(lu2) == 1 and lu2[0]["amount"] * 1e8 == in2 - FEE, f"rec2 view: {lu2}"
results["tx2_spend_confidential_change"] = {"accepted_and_mined": True, "to": in2 - FEE}

# ---- negatives: each must REFUSE with its named code (asserted, not recorded) ----
bad = json.loads(json.dumps(plan1)); bad["outputs"][0]["value_sat"] += 1
expect_err(bad, "ERR_BALANCE")
bad = json.loads(json.dumps(plan1)); bad["inputs"][0]["private_key"] = rpc("dumpprivkey", rpc("getnewaddress"))
expect_err(bad, "IN_SCRIPT_MISMATCH")
bad = json.loads(json.dumps(plan1)); bad["value_commitment_typo"] = 1
expect_err(bad, "PLAN_JSON")
bad = json.loads(json.dumps(plan1))
bad["inputs"][0]["value_commitment"] = "ab" * 32
expect_err(bad, "IN_COMMITMENT_MISMATCH")
# the panic the reviewer found: everything to fee, nothing to blind.
bad = json.loads(json.dumps(plan1)); bad["outputs"] = []; bad["fee_sat"] = in_value
expect_err(bad, "ERR_OUTPUTS_EMPTY")
# F2: change blinded to OUR key but plan claims another blinder -> unblind must fail here.
bad = json.loads(json.dumps(plan1))
bad["outputs"][1]["blinding_private_key"] = rpc("dumpblindingkey", rpc("getnewaddress", "wrongbk", "blech32"))
expect_err(bad, "CHECK_REOPEN_OWN")
# finding 5: our own script as output without the blinder (the real v1 wallet has one key,
# so change always reuses an input script — reproduce that: pay the input address itself).
bad = {
    "network": "elements", "policy_asset": POLICY,
    "inputs": [inp_of(c, chg, rpc("dumpprivkey", chg))],
    "outputs": [{"address": chg, "asset": POLICY, "value_sat": in2 - FEE}],
    "fee_sat": FEE,
}
expect_err(bad, "OUT_OWN_KEY_NO_BLINDER")
# finding 7: fee above the §4 cap.
bad = json.loads(json.dumps(plan1)); bad["fee_sat"] = 2001
bad["outputs"][1]["value_sat"] = in_value - REC - 2001
expect_err(bad, "ERR_FEE_RANGE")

# ---- v3: DePix vector — transfer an ISSUED ASSET, fee paid in L-BTC (two assets) ----
iss = rpc("issueasset", 10.0, 0, False)  # explicit issuance (23.x sig: assetamount tokenamount blind)
A = iss["asset"]
rpc("generatetoaddress", 1, rpc("getnewaddress"))
luA = [x for x in rpc("listunspent", 1, 9999999) if isinstance(x, dict) and x["asset"] == A]
assert luA, "no issued asset utxo"
a_u = luA[0]
depix_addr, _ = new_addr("p6depix", "blech32")
luLBTC = [x for x in rpc("listunspent", 1, 9999999, [p2wpkh]) if isinstance(x, dict)]
if not luLBTC:
    rpc("sendtoaddress", p2wpkh, 0.1); rpc("generatetoaddress", 1, rpc("getnewaddress"))
    luLBTC = [x for x in rpc("listunspent", 1, 9999999, [p2wpkh]) if isinstance(x, dict)]
lb = luLBTC[0]
a_val = int(round(a_u["amount"] * 1e8)); lb_val = int(round(lb["amount"] * 1e8))
plan3 = {
    "network": "elements", "policy_asset": POLICY,
    "inputs": [inp_of(a_u, a_u["address"], rpc("dumpprivkey", a_u["address"])),
               inp_of(lb, lb["address"], rpc("dumpprivkey", lb["address"]))],
    "outputs": [
        {"address": depix_addr, "asset": A, "value_sat": 600_000_000},
        {"address": rec2, "asset": A, "value_sat": a_val - 600_000_000},
        {"address": chg, "asset": POLICY, "value_sat": lb_val - 1000, "blinding_private_key": chg_bk},
    ],
    "fee_sat": 1000,
}
hex3 = sign(plan3)
assert not hex3.startswith("ERROR:"), hex3
acc3 = rpc("testmempoolaccept", [hex3])
assert acc3 and acc3[0].get("allowed") is True, f"tx3 accept: {acc3}"
rpc("sendrawtransaction", hex3)
rpc("generatetoaddress", 1, rpc("getnewaddress"))
lu3 = [x for x in rpc("listunspent", 1, 9999999, [depix_addr]) if isinstance(x, dict)]
assert len(lu3) == 1 and lu3[0]["asset"] == A and lu3[0]["amount"] == 6.0, f"depix view: {lu3}"
results["tx3_depix"] = {"accepted_and_mined": True, "asset_to": 6.0, "fee_in_policy": True}

# ---- v4: the real P8 shape — confidential DePix in + confidential L-BTC in, both CT ----
luA2 = [x for x in rpc("listunspent", 1, 9999999) if isinstance(x, dict) and x["asset"] == A and "amountcommitment" in x]
luP2 = [x for x in rpc("listunspent", 1, 9999999) if isinstance(x, dict) and x["asset"] == POLICY and "amountcommitment" in x]
assert luA2 and luP2, "need confidential inputs of both assets for v4"
a2, p2 = luA2[0], luP2[0]
depix2, _ = new_addr("p6depix2", "blech32")
btc2, btc2_bk = new_addr("p6btc2", "blech32")
a2v = int(round(a2["amount"] * 1e8)); p2v = int(round(p2["amount"] * 1e8))
plan4 = {
    "network": "elements", "policy_asset": POLICY,
    "inputs": [inp_of(a2, a2["address"], rpc("dumpprivkey", a2["address"])),
               inp_of(p2, p2["address"], rpc("dumpprivkey", p2["address"]))],
    "outputs": [{"address": depix2, "asset": A, "value_sat": a2v},
                {"address": btc2, "asset": POLICY, "value_sat": p2v - FEE, "blinding_private_key": btc2_bk}],
    "fee_sat": FEE,
}
hex4 = sign(plan4)
assert not hex4.startswith("ERROR:"), hex4
acc4 = rpc("testmempoolaccept", [hex4])
assert acc4 and acc4[0].get("allowed") is True, f"v4 accept: {acc4}"
rpc("sendrawtransaction", hex4)
rpc("generatetoaddress", 1, rpc("getnewaddress"))
lu4a = [x for x in rpc("listunspent", 1, 9999999, [depix2]) if isinstance(x, dict)]
lu4b = [x for x in rpc("listunspent", 1, 9999999, [btc2]) if isinstance(x, dict)]
assert len(lu4a) == 1 and lu4a[0]["amount"] == a2["amount"] and lu4a[0]["asset"] == A, f"v4 asset view: {lu4a}"
assert len(lu4b) == 1 and lu4b[0]["amount"] * 1e8 == p2v - FEE, f"v4 btc view: {lu4b}"
results["tx4_confidential_depix_plus_btc"] = {"accepted_and_mined": True}

results["ALL_ASSERTIONS_PASSED"] = True
print(json.dumps(results, indent=1, default=str))
