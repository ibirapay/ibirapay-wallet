// The wallet's Liquid chain (liquid_chain.dart): the key material and proofs cross-checked against the GATE's own
// vectors (~/src/pagcoin-wallet/api/src/liquid_chain.rs tests::{XPUB, MBK, VECTORS} and the find proof of
// liquid.rs `chain_find_names_the_seeds_own_chain_and_nothing_else`), and the client against a fake gate that
// answers with the real /chain/* shapes (find 404 NO_CHAIN or {chain_id, active}, register {chain_id, known,
// active}, balance {state, chain_id, coins (the delta #6 row, 12 keys: {txid, vout, index, asset, value_sat,
// confirmations, explicit, scriptPubKey} + per-output {assetCommitment, valueCommitment, assetBlinder, valueBlinder},
// the factors in DISPLAY order, all four null when explicit), assets, ...}, history
// {state, chain_id, txs: [{txid, height, confirmations, unopened, received, sent}]}, errors as {"error": CODE}) and the
// send routes keyed by the chain (app delta #4: /send, /tx, /fees with `x-liquid-chain-key`, the address inside the
// window). The node paths (/watch, /utxos, /txs) and /chain/next (the PDV's allocator — the app derives its own
// address, delta #5) answer 410 and are COUNTED: none of them may ever be asked. No widget test here: the widget
// binding answers every HttpClient with a fake 400 — the Receive sheet is tested in liquid_receive_test.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/liquid_balances.dart';
import 'package:wallet/liquid_chain.dart';
import 'package:wallet/liquid_send_flow.dart';
import 'package:wallet/liquid_send_gate.dart';
import 'package:wallet/liquid_send_intents.dart';
import 'package:wallet/wallet_seed.dart';

import 'liquid_lab7_fixture.dart';

// --- the gate's literals, copied verbatim (liquid_chain.rs tests, liquid.rs chain_find test) ---
const gateXpub = 'xpub6CRFzUgHFDaiDAQFNX7VeV9JNPDRabq6NYSpzVZ8zW8ANUCiDdenkb1gBoEZuXNZb3wPc1SVcDXgD2ww5UBtTb8s8ArAbTkoRQ8qn34KgcY';
const gateMbk = '9c8e4f05c7711a98c838be228bcb84924d4570ca53f35fa1c793e58841d47023';
const gateProof = 'cc80e90d30ce3691837bb61498f23250562ae04abf73aabdac0a83f9337ead7b';
const gateAddrs = {
  0: 'lq1qqvxk052kf3qtkxmrakx50a9gc3smqad2ync54hzntjt980kfej9kkfe0247rp5h4yzmdftsahhw64uy8pzfe7cpg4fgykm7cv',
  1: 'lq1qqfk0uw9vlmqlggzs7cxmw49x8ks37l87udspmpt3ssgxjrkqqlww63xvus3c5gaz89r2kd393c4fvurwxf06qj87y2kd3vsln',
  7: 'lq1qq0lgx4slavy8rgml2zz8h4nxws7tr0zzc2l6ne76pjj26ehclt4kscruhhe3l5f2ypdf5hydt96e4d2dnmu855hyjr5pmyfm7',
  299: 'lq1qqg28extxy60pew3esu5m4jssc7h6w5zkru99rt0scxmem2xl4gnq9806t8aqulrxfs53h7653t09ytf6963hzrs3zytclqxjl',
};
// hex(pubkey || chain_code) of gateXpub and the v2 keys, computed apart (python hashlib, the gate's formula)
const keyMaterial = '0355c7dcef2be5b35e515eb43ad18dd2ca819d275aa0a4e35fb504c52b5b55f11bbf0f6257cf20595793ce467fbb2ddfad87edfad96420e085b3a287d44ca8fe6f';
const keyMain = 'e414f5f332ddbc9620f59919f8503c9d3f0ac42d5a155fa9eddf0cad8bbe3683';
const keyW = 'bdd6b8f396dd3cc3363637e078b18cae00a86607bc87fbcc315855bcf27f1e08';

// /chain/register's sig (gate 07/12: proof of the xpub's PRIVATE key). Computed apart by a pure-python RFC 6979 signer
// with the gate's tests::XPUB_SK (d0730105…, checked there to BE the xpub's key): fingerprint, digest, low-S DER.
const gateFp = 'b5f3e407b21dc5fbe898db63a7d3a9871ad9e7546dd12124890298c5600f84d2';
const gateSig = '304502210095c6e24ab9a0db6e07ac6c9182ff77c5b756cc2d18f8fb2ccf921b5e76630340022013d965b1f6bea1029d407c581efdfb791d99563198f6d6049ac8730470409e46';

const chainId = 'w_0123456789abcdef';

// index 0's P2WPKH under abandon×11 about: the only script the send path signs for
final ownScript = liquidScriptPubKeyHex(mnemonicToSeed([...List.filled(11, 'abandon'), 'about']));

/// One coin of /chain/balance EXACTLY as the gate lists it (the delta #6 contract: these twelve keys, the commitments
/// and the blinding factors null when explicit). Confidential by default, with the gate's canonical LAB7 factors and
/// commitments (display order, passed through untouched).
Map<String, Object?> coin(String txid, int vout, int index, String asset, int sat, {int conf = 5, bool explicit = false}) => {
      'txid': txid, 'vout': vout, 'index': index, 'asset': asset, 'value_sat': sat, 'confirmations': conf,
      'explicit': explicit, 'scriptPubKey': index == 0 ? ownScript : '0014${'cd' * 20}',
      'assetCommitment': explicit ? null : lab7Confidential['assetCommitment'],
      'valueCommitment': explicit ? null : lab7Confidential['valueCommitment'],
      'assetBlinder': explicit ? null : lab7Confidential['assetBlinder'],
      'valueBlinder': explicit ? null : lab7Confidential['valueBlinder'],
    };

/// A fake gate holding ONE chain's state the way wallet-api does: registered or not, its id, `active`. Each path's
/// answer can be overridden.
class _Gate {
  bool registered = false;
  String id = chainId;
  bool active = true;
  final hits = <({String method, String path, Uri uri, Map<String, String> headers, Object? body})>[];

  /// path → queued (status, body) answers that win over the model, consumed in order.
  final overrides = <String, List<(int, Map<String, Object?>)>>{};

  Map<String, Object?> historyBody = {
    'state': 'ok',
    'chain_id': chainId,
    'txs': [
      {'txid': 'bb' * 32, 'height': null, 'confirmations': 0, 'unopened': 0, 'received': [{'asset': depixAsset, 'value_sat': 21000000}], 'sent': <Object?>[]},
      {'txid': 'aa' * 32, 'height': 4199995, 'confirmations': 5, 'unopened': 0, 'received': [{'asset': depixAsset, 'value_sat': 830000000}], 'sent': <Object?>[]},
      // a send: 100000 in, 97500 back as change — the card shows what left, fee included
      {'txid': 'cc' * 32, 'height': 4199990, 'confirmations': 9, 'unopened': 0, 'received': [{'asset': lbtcAsset, 'value_sat': 97500}], 'sent': [{'asset': lbtcAsset, 'value_sat': 100000}]},
    ],
  };

  /// /send: what each POST answers (default: delivered with the txid of the build); /tx: per txid.
  final sendAnswers = <(int, Map<String, Object?>)>[];
  final txAnswers = <String, (int, Map<String, Object?>)>{};

  Map<String, Object?> balanceBody = {
    'state': 'ok',
    'chain_id': chainId,
    'coins': [
      coin('d0' * 32, 1, 0, lbtcAsset, 100000, explicit: true), // index 0, explicit: the only L-BTC the send can spend
      coin('d1' * 32, 0, 0, depixAsset, 830000000), // index 0, confidential: spent with the row's own factors
      coin('d2' * 32, 0, 1, lbtcAsset, 900000000), // index 1: the chain's biggest coin, under a key the send does not hold
    ],
    'window': [0, 30],
    'outputs_opened': 2,
    'unopened_outputs': 0,
    'assets': {
      lbtcAsset: {'confirmed_sat': 100000, 'pending_sat': 0},
      depixAsset: {'confirmed_sat': 830000000, 'pending_sat': 21000000},
    },
    'tip': {'electrum': 4200000, 'node': 4200000},
  };
  late final HttpServer server;

  /// Paths that never answer (the request is recorded, the response left open until the server closes).
  final stall = <String>{};

  int count(String path) => hits.where((h) => h.path == path).length;

  Future<String> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final path = req.uri.path.substring('/api/liquid'.length);
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k] = v.join(','));
      final body = text.isEmpty ? null : jsonDecode(text);
      hits.add((method: req.method, path: path, uri: req.uri, headers: headers, body: body));
      if (stall.contains(path)) return;
      final (status, resp) = _answer(path, req, body);
      req.response.statusCode = status;
      req.response.write(jsonEncode(resp));
      await req.response.close();
    });
    return 'http://127.0.0.1:${server.port}/api/liquid';
  }

  (int, Map<String, Object?>) _answer(String path, HttpRequest req, Object? body) {
    final q = overrides[path];
    if (q != null && q.isNotEmpty) return q.removeAt(0);
    final b = body is Map ? body : const {};
    final key = req.headers.value('x-liquid-chain-key');
    switch (path) {
      case '/chain/find':
        if (b['proof'] != gateProof) return (404, {'error': 'NO_CHAIN'});
        return registered ? (200, {'chain_id': id, 'active': active}) : (404, {'error': 'NO_CHAIN'});
      case '/chain/register':
        if (b.keys.toSet().difference({'xpub', 'mbk', 'proof', 'sig'}).isNotEmpty || b.length != 4) return (400, {'error': 'BAD_BODY'});
        if (b['xpub'] != gateXpub || b['mbk'] != gateMbk || b['proof'] != gateProof || b['sig'] != gateSig) return (401, {'error': 'PROOF'});
        final known = registered;
        registered = true;
        return (200, {'chain_id': id, 'known': known, 'active': active});
      case '/chain/balance':
        if (!registered || key != chainKey(id, keyMaterial, gateMbk) || req.uri.queryParameters['chain_id'] != id) return (401, {'error': 'CHAIN_KEY'});
        return (200, balanceBody);
      case '/chain/history':
        if (!registered || key != chainKey(id, keyMaterial, gateMbk) || req.uri.queryParameters['chain_id'] != id) return (401, {'error': 'CHAIN_KEY'});
        return (200, historyBody);
      case '/send':
      case '/tx':
      case '/fees':
        // delta #4: the chain key in the header, the address inside the chain's window (the gate finds the chain by it)
        final a = path == '/send' ? b['address'] : req.uri.queryParameters['address'];
        if (!registered || key != chainKey(id, keyMaterial, gateMbk)) return (401, {'error': 'CHAIN_KEY'});
        if (!gateAddrs.values.contains(a)) return (403, {'error': 'ADDRESS_OUTSIDE_CHAIN'});
        if (path == '/fees') return (200, {'feerate_sat_per_kvB': 100, 'errors': <Object?>[]});
        if (path == '/tx') return txAnswers[req.uri.queryParameters['txid']] ?? (404, {'error': 'BTC_NOT_FOUND'});
        if (sendAnswers.isNotEmpty) return sendAnswers.removeAt(0);
        return (200, {'status': 'delivered', 'txid': (b['hex'] as String).substring((b['hex'] as String).length - 64)});
      case '/watch':
      case '/utxos':
      case '/txs':
        return (410, {'error': 'NODE_PATH'}); // the gate refuses `w_` chains here: the app must never ask
      case '/chain/next':
        return (410, {'error': 'PDV_ONLY'}); // the PDV's allocator: the app derives its address (delta #5), never asks
    }
    return (404, {});
  }
}

void main() {
  final seed = mnemonicToSeed([...List.filled(11, 'abandon'), 'about']);

  group('key material and proofs = the gate\'s vectors', () {
    test('liquidChainMaterial of abandon×11 about gives the gate\'s XPUB and MBK, and the find proof is the gate\'s', () {
      final (xpub, mbk) = liquidChainMaterial(seed);
      expect(xpub, gateXpub);
      expect(mbk, gateMbk);
      expect(xpubKeyMaterialHex(xpub), keyMaterial);
      expect(chainFindProof(xpubKeyMaterialHex(xpub), mbk), gateProof);
    });

    test('chainKey and chainFindProof with fixed vectors (sha256, lowercase hex, the exact separators)', () {
      expect(chainFindProof(keyMaterial, gateMbk), gateProof);
      expect(chainKey('main', keyMaterial, gateMbk), keyMain);
      expect(chainKey(chainId, keyMaterial, gateMbk), keyW);
      expect(chainKey('main', '', gateMbk), isNot(keyMain), reason: 'the v1 key (no key material) is not the v2 key');
      expect(chainFindProof(keyMaterial, gateMbk), isNot(chainKey('', keyMaterial, gateMbk)), reason: 'another domain');
    });

    test('liquidAddressAt re-derives the gate\'s addresses, and index 0 is the address the app always showed', () {
      for (final e in gateAddrs.entries) {
        expect(liquidAddressAt(gateXpub, gateMbk, e.key), e.value, reason: 'index ${e.key}');
      }
      expect(liquidAddressAt(gateXpub, gateMbk, 0), liquidAddress(seed));
      expect(() => liquidAddressAt(gateXpub, gateMbk.toUpperCase(), 0), throwsA(isA<WalletError>()));
    });

    test('the register sig: the gate\'s fingerprint, and the account key\'s RFC 6979 low-S DER signature over it', () {
      expect(chainFingerprint(gateXpub, gateMbk), gateFp);
      expect(chainRegisterSig(seed, gateXpub, gateMbk), gateSig);
      expect(chainRegisterSig(seed, gateXpub, gateMbk), gateSig, reason: 'deterministic');
      expect(chainRegisterSig(seed, gateXpub, 'ab' * 32), isNot(gateSig), reason: 'bound to the (xpub, mbk) pair');
    });

  });

  test('the holds run on a MONOTONIC source AND the wall clock by default (a Stopwatch + DateTime.now)', () async {
    expect(LiquidChainClient.elapsed, LiquidChainClient.monotonic);
    expect(LiquidChainClient.wallNow, DateTime.now);
    final a = LiquidChainClient.monotonic();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(LiquidChainClient.monotonic() - a, greaterThanOrEqualTo(const Duration(milliseconds: 5)));
  });

  group('client against a fake gate', () {
    late _Gate gate;
    LiquidChainClient client() => LiquidChainClient(xpub: gateXpub, mbkHex: gateMbk, registerSig: chainRegisterSig(seed, gateXpub, gateMbk));
    var now = Duration.zero; // the monotonic time the holds read (LiquidChainClient.elapsed)
    final wall0 = DateTime.utc(2026, 12, 7);
    var wall = Duration.zero; // the wall clock the holds read (LiquidChainClient.wallNow), as an offset from wall0

    setUp(() async {
      gate = _Gate();
      now = Duration.zero;
      wall = Duration.zero;
      LiquidChainClient.elapsed = () => now;
      LiquidChainClient.wallNow = () => wall0.add(wall);
      LiquidChainClient.backoffRandom = Random(1);
      liquidTimeout = const Duration(seconds: 20);
      liquidGateUrl = await gate.start();
    });
    tearDown(() async {
      await gate.server.close(force: true);
      LiquidChainClient.elapsed = LiquidChainClient.monotonic;
      LiquidChainClient.wallNow = DateTime.now;
    });

    test('happy path: find 404 → register (mbk in the BODY) → balance, keys only in the header', () async {
      final c = client();
      final s = await c.ensureChain();
      expect(s, (chainId: chainId, active: true, why: null));
      expect(gate.hits.map((h) => h.path).toList(), ['/chain/find', '/chain/register']);
      expect(gate.hits[0].body, {'proof': gateProof});
      expect(gate.hits[1].body, {'xpub': gateXpub, 'mbk': gateMbk, 'proof': gateProof, 'sig': gateSig});

      final b = await c.chainBalance();
      expect(b.state, 'ok');
      expect(b.asset(lbtcAsset)!.confirmed, BigInt.from(100000));
      expect(b.asset(depixAsset)!.confirmed, BigInt.from(830000000));
      expect(b.asset(depixAsset)!.pending, BigInt.from(21000000)); // never summed in
      expect(b.txs, isNull, reason: 'the chain read has no history: unavailable, never an empty one');

      final bal = gate.hits.firstWhere((h) => h.path == '/chain/balance');
      expect(bal.method, 'GET');
      expect(bal.uri.queryParameters, {'chain_id': chainId});
      expect(bal.headers['x-liquid-chain-key'], keyW);
      for (final h in gate.hits) {
        expect(h.uri.toString(), isNot(contains(gateMbk)), reason: 'no key material in a URL');
        expect(h.uri.toString(), isNot(contains(keyW)));
      }
      // the chain is kept for the run: no second find
      await c.chainBalance();
      expect(gate.count('/chain/find'), 1);
      expect(gate.count('/chain/register'), 1);
    });

    test('a chain already registered: find 200 and NO register', () async {
      gate.registered = true;
      final c = client();
      expect(await c.ensureChain(), (chainId: chainId, active: true, why: null));
      expect((await c.chainBalance()).state, 'ok');
      expect(gate.count('/chain/register'), 0);
    });

    test('401 PROOF is fail-closed: a declared state everywhere, never a zero, never an address', () async {
      gate.overrides['/chain/register'] = [(401, {'error': 'PROOF'})];
      final c = client();
      expect((await c.ensureChain()).why, 'PROOF');
      gate.overrides['/chain/register'] = [(401, {'error': 'PROOF'})];
      final b = await c.chainBalance();
      expect((b.state, b.why), ('unknown', 'PROOF'));
      expect(b.assets, isEmpty);
      expect(gate.count('/chain/balance'), 0);
      expect(gate.count('/chain/register'), 1, reason: 'PROOF is held in memory (backoff): not POSTed again at once');
    });

    test('503 states (ELECTRUM_DISABLED, CHAINS_FULL) and an undeployed route are states, never a register retry', () async {
      gate.overrides['/chain/register'] = [(503, {'error': 'CHAINS_FULL'})];
      expect((await client().chainBalance()).why, 'CHAINS_FULL');
      gate.overrides['/chain/find'] = [(404, {})]; // a bare 404: the route, not "not registered"
      expect((await client().ensureChain()).why, 'HTTP_404');
      expect(gate.count('/chain/register'), 1);
      gate.overrides['/chain/find'] = [(503, {'error': 'LIQUID_CHAINS_UNAVAILABLE'})];
      expect((await client().chainBalance()).why, 'LIQUID_CHAINS_UNAVAILABLE');
    });

    test('active:false (answered by register) is the declared state CHAIN_DISABLED: no balance', () async {
      // register answers `active` too (find's case is the test below) — e.g. an operator entry over this key that the
      // find proof does not match (another mbk): find keeps saying NO_CHAIN, register known:false.
      gate.active = false;
      gate.registered = true;
      const noChain = (404, {'error': 'NO_CHAIN'});
      gate.overrides['/chain/find'] = [noChain, noChain, noChain];
      final c = client();
      final s = await c.ensureChain();
      expect((s.chainId, s.active, s.why), (chainId, false, 'CHAIN_DISABLED'));
      final b = await c.chainBalance();
      expect((b.state, b.why), ('unknown', 'CHAIN_DISABLED'));
      expect((await c.read()).why, 'CHAIN_DISABLED');
      expect(gate.count('/chain/register'), 3, reason: 'never cached: asked again every time');
      expect(gate.count('/chain/balance'), 0);
    });

    test('Receive is index 0 DERIVED here: the address shown is the words\' m/84\'/1776\'/0\'/0/0, no gate in the loop', () async {
      // what the home's Receive shows (wallet.liquid = liquidAddress(seed)) is the chain's index 0 re-derived from the
      // account xpub + mbk the gate holds — the same string, with no request at all
      final (xpub, mbk) = liquidChainMaterial(seed);
      expect(liquidAddress(seed), liquidAddressAt(xpub, mbk, 0));
      expect(liquidAddress(seed), gateAddrs[0]);
      expect(gate.hits, isEmpty, reason: 'deriving the address asks nothing');
      // and a whole run of the client — card read, history, coins — never asks the PDV's allocator
      final c = client();
      expect((await c.read()).state, 'ok');
      await c.history();
      await c.coinsBody();
      expect(gate.count('/chain/next'), 0);
    });

    test('a SHOP chain (find also matches it): the card counts the whole window, the send sees only index 0', () async {
      gate.registered = true;
      gate.id = 'shop_42'; // an operator chain whose PDV allocations start at index 1
      gate.balanceBody = {
        ...gate.balanceBody,
        'chain_id': 'shop_42',
        'coins': [coin('d0' * 32, 1, 0, lbtcAsset, 1000, explicit: true), coin('e1' * 32, 0, 3, lbtcAsset, 99000, explicit: true)],
        'assets': {lbtcAsset: {'confirmed_sat': 100000, 'pending_sat': 0}},
      };
      final c = client();
      final s = await c.read();
      expect((s.state, s.why), ('ok', null), reason: 'no NOT_INDEX_0 any more: the card is never locked by an allocation');
      expect(s.asset(lbtcAsset)!.confirmed, BigInt.from(100000), reason: 'the card: the whole window');
      final coins = await LiquidSendGate(chain: c, ownScriptPubKey: ownScript).coins();
      expect(coins!.map((u) => u.outpoint), ['${'d0' * 32}:1'], reason: 'the send: index 0 only');
      expect(gate.count('/chain/next'), 0);
    });

    test('CHAIN_WARMING is scanning; CHAIN_MOVING is asked once more; a stale chain key re-finds ONCE', () async {
      gate.registered = true;
      gate.overrides['/chain/balance'] = [(503, {'error': 'CHAIN_WARMING'})];
      expect((await client().chainBalance()).state, 'scanning');

      gate.overrides['/chain/balance'] = [(503, {'error': 'CHAIN_MOVING'})];
      expect((await client().chainBalance()).state, 'ok');
      gate.overrides['/chain/balance'] = [(503, {'error': 'CHAIN_MOVING'}), (503, {'error': 'CHAIN_MOVING'})];
      expect((await client().chainBalance()).why, 'CHAIN_MOVING');

      final c = client();
      await c.ensureChain();
      final finds = gate.count('/chain/find');
      gate.overrides['/chain/balance'] = [(401, {'error': 'CHAIN_KEY'})];
      expect((await c.chainBalance()).state, 'ok');
      expect(gate.count('/chain/find'), finds + 1);
      gate.overrides['/chain/balance'] = [(401, {'error': 'CHAIN_KEY'}), (401, {'error': 'CHAIN_KEY'})];
      expect((await c.chainBalance()).why, 'CHAIN_KEY');
    });

    test('a balance body we cannot fully read is BAD_BODY, never a half-read zero; an empty map is a real zero', () async {
      gate.registered = true;
      gate.balanceBody = {'state': 'ok', 'chain_id': chainId, 'assets': {depixAsset: {'confirmed_sat': '830000000', 'pending_sat': 0}}};
      expect((await client().chainBalance()).why, 'BAD_BODY');
      gate.balanceBody = {'state': 'ok', 'chain_id': chainId};
      expect((await client().chainBalance()).why, 'BAD_BODY');
      gate.balanceBody = {'state': 'ok', 'chain_id': 'w_someone_else', 'assets': <String, Object?>{}};
      expect((await client().chainBalance()).why, 'BAD_BODY');
      gate.balanceBody = {'state': 'ok', 'chain_id': chainId, 'assets': <String, Object?>{}};
      final s = await client().chainBalance();
      expect(s.state, 'ok');
      expect(s.assets, isEmpty);
    });

    test('active:false answered by FIND is CHAIN_DISABLED: no register, no balance, no history', () async {
      gate.registered = true;
      gate.active = false;
      final c = client();
      final s = await c.ensureChain();
      expect((s.chainId, s.active, s.why), (chainId, false, 'CHAIN_DISABLED'));
      final b = await c.read();
      expect((b.state, b.why), ('unknown', 'CHAIN_DISABLED'));
      expect(b.assets, isEmpty);
      expect(await c.history(), isNull);
      expect(gate.count('/chain/register'), 0, reason: 'find named the chain: nothing to register');
      expect(gate.count('/chain/balance') + gate.count('/chain/history') + gate.count('/watch') + gate.count('/txs'), 0);
      // and it is asked again every time: an operator re-enabling the chain is seen on the next read
      gate.active = true;
      expect((await c.read()).state, 'ok');
    });

    test('a find body without a bool `active` is BAD_BODY, never a guessed "active"', () async {
      gate.registered = true;
      gate.overrides['/chain/find'] = [(200, {'chain_id': chainId})];
      expect((await client().ensureChain()).why, 'BAD_BODY');
      gate.overrides['/chain/find'] = [(200, {'chain_id': chainId, 'active': 'true'})];
      expect((await client().chainBalance()).why, 'BAD_BODY');
      expect(gate.count('/chain/register') + gate.count('/chain/balance'), 0);
    });

    test('history: /chain/history with the chain key, rows drawn received > 0 / sent > 0, attached to the balance', () async {
      final c = client();
      final s = await c.read();
      expect(s.state, 'ok');
      expect(s.asset(depixAsset)!.confirmed, BigInt.from(830000000), reason: 'the balance is still /chain/balance');
      final txs = s.txs!;
      expect(txs.map((t) => (t.asset, t.amountSat, t.pending, t.time)).toList(), [
        (depixAsset, BigInt.from(21000000), true, null), // 0 conf: pending; the gate gives no time, none is drawn
        (depixAsset, BigInt.from(830000000), false, null),
        (lbtcAsset, BigInt.from(-2500), false, null), // a send: what left, fee included — never the change as a receive
      ], reason: 'the gate\'s order (height desc), one row per asset moved');

      final h = gate.hits.singleWhere((h) => h.path == '/chain/history');
      expect(h.method, 'GET');
      expect(h.uri.queryParameters, {'chain_id': chainId});
      expect(h.headers['x-liquid-chain-key'], keyW);
      expect(h.headers.containsKey('x-liquid-token'), isFalse);
      expect(gate.count('/watch') + gate.count('/txs') + gate.count('/utxos'), 0, reason: 'one path: no node route, ever');
      for (final x in gate.hits) {
        expect(x.uri.toString(), isNot(contains(liquidAccount(seed).blinder)), reason: 'no blinder anywhere');
        expect(jsonEncode(x.body ?? {}), isNot(contains(liquidAccount(seed).blinder)));
      }
      // an empty history is a real answer, distinct from an unreadable one
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'txs': <Object?>[]};
      final empty = await c.read();
      expect((empty.txs?.length, empty.hiddenTxs), (0, 0));
      // a tx whose every asset nets zero draws nothing (it is not "a receive of 0")
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'txs': [
        {'txid': 'ee' * 32, 'height': 1, 'confirmations': 3, 'unopened': 0, 'received': [{'asset': lbtcAsset, 'value_sat': 7}], 'sent': [{'asset': lbtcAsset, 'value_sat': 7}]},
      ]};
      expect((await c.read()).txs, isEmpty);
    });

    test('history rows carry the gate\'s best-effort `time` (unix seconds); absent stays null; a non-int time voids the body', () async {
      final c = client();
      Map<String, Object?> row(Object? time) => {
        'txid': 'aa' * 32, 'height': 1, 'confirmations': 3, 'unopened': 0,
        'received': [{'asset': lbtcAsset, 'value_sat': 5}], 'sent': <Object?>[],
        'time': ?time,
      };
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'txs': [row(1700000005)]};
      expect((await c.history())!.txs.single.time, 1700000005);
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'txs': [row(null)]};
      expect((await c.history())!.txs.single.time, isNull, reason: 'no time from the gate: none drawn');
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'txs': [row('1700000005')]};
      expect((await c.read()).txs, isNull, reason: 'a time that is not an int is unread, like the rest');
    });

    test('an unreadable history is "unavailable" (null), never an empty list: a bad row, a code', () async {
      final c = client();
      Map<String, Object?> body(Object? txs, {String id = chainId}) => {'state': 'ok', 'chain_id': id, 'txs': txs};
      final good = {'txid': 'aa' * 32, 'height': 1, 'confirmations': 3, 'unopened': 0, 'received': [{'asset': lbtcAsset, 'value_sat': 5}], 'sent': <Object?>[]};
      for (final (why, b) in [
        ('a tx without its own `unopened`', body([{...good}..remove('unopened')])),
        ('`unopened` not an int', body([{...good, 'unopened': '0'}])),
        ('a negative `unopened`', body([{...good, 'unopened': -1}])),
        ('an unopened tx is still read strictly', body([good, {...good, 'unopened': 1, 'txid': 'zz'}])),
        ('a value as a string', body([{...good, 'received': [{'asset': lbtcAsset, 'value_sat': '5'}]}])),
        ('a negative value', body([{...good, 'sent': [{'asset': lbtcAsset, 'value_sat': -5}]}])),
        ('an asset that is not hex', body([{...good, 'received': [{'asset': 'L-BTC', 'value_sat': 5}]}])),
        ('no sent list', {...body([{...good}..remove('sent')])}),
        ('no confirmations', body([{...good}..remove('confirmations')])),
        ('a bad txid', body([{...good, 'txid': 'zz'}])),
        ('a height that is not a number', body([{...good, 'height': 'tip'}])),
        ('no txs', {...body(null)}..remove('txs')),
        ('another chain\'s history', body([good], id: 'w_someone_else')),
        ('not ok', {'state': 'scanning'}),
      ]) {
        gate.historyBody = b;
        final s = await c.read();
        expect((s.state, s.txs), ('ok', null), reason: why);
      }
      gate.historyBody = body([good]);
      expect((await c.read()).txs, hasLength(1), reason: 'and the good body reads again');
      for (final code in [(503, 'CHAIN_WARMING'), (502, 'NODE_STALE'), (503, 'CHAIN_READ_TIMEOUT')]) {
        gate.overrides['/chain/history'] = [(code.$1, {'error': code.$2})];
        final s = await c.read();
        expect((s.state, s.txs), ('ok', null), reason: code.$2);
        expect(s.asset(lbtcAsset)!.confirmed, BigInt.from(100000), reason: 'a failed history never hides the balance');
      }
      // a stale key re-finds once; CHAIN_MOVING is asked once more — the same rules as the balance
      gate.overrides['/chain/history'] = [(401, {'error': 'CHAIN_KEY'})];
      expect((await c.history())!.txs, hasLength(1));
      gate.overrides['/chain/history'] = [(503, {'error': 'CHAIN_MOVING'})];
      expect((await c.history())!.txs, hasLength(1));
    });

    test('a tx with `unopened` > 0 draws no row but is COUNTED; the rest renders; the top-level count voids nothing', () async {
      final c = client();
      Map<String, Object?> tx(String id, int sat, {int unopened = 0}) =>
          {'txid': id * 32, 'height': 1, 'confirmations': 3, 'unopened': unopened, 'received': [{'asset': depixAsset, 'value_sat': sat}], 'sent': <Object?>[]};
      // the DePix case of 11-25: a dust blinded to a third party's key on the public address, next to real receives
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'unopened_outputs': 1, 'txs': [tx('aa', 500), tx('bb', 1, unopened: 1), tx('cc', 700)]};
      var s = await c.read();
      expect(s.txs!.map((t) => t.amountSat.toInt()), [500, 700], reason: 'the unopened tx is not drawn — never a wrong amount');
      expect(s.hiddenTxs, 1);
      // every tx unopened: no rows, and the count says why — never a silent "no transactions"
      gate.historyBody = {'state': 'ok', 'chain_id': chainId, 'txs': [tx('aa', 1, unopened: 2), tx('bb', 1, unopened: 1)]};
      s = await c.read();
      expect((s.txs?.length, s.hiddenTxs), (0, 2));
      expect(parseChainHistory({'state': 'ok', 'txs': [tx('aa', 9)], 'unopened_outputs': 'whatever'})!.txs, hasLength(1));
    });

    test('REG_BUDGET, CHAINS_FULL, RATE_LIMITED, PROOF answered by REGISTER are held 20-40 min: no POST inside', () async {
      for (final code in ['REG_BUDGET', 'CHAINS_FULL', 'RATE_LIMITED', 'PROOF']) {
        now = Duration.zero;
        gate.hits.clear();
        gate.overrides['/chain/register'] = [(code == 'RATE_LIMITED' ? 429 : 503, {'error': code})];
        final c = client();
        expect((await c.read()).why, code);
        final posts = gate.hits.length;
        expect(gate.count('/chain/register'), 1);
        now += const Duration(minutes: 19, seconds: 59); // inside every window (the shortest is 20 min)
        expect((await c.read()).why, code);
        expect(await c.history(), isNull);
        expect(await c.coinsBody(), isNull);
        expect(gate.hits.length, posts, reason: '$code: shown from memory, nothing sent');
        now += const Duration(minutes: 20, seconds: 2); // past every window (the longest is 40 min)
        expect((await c.read()).state, 'ok', reason: '$code: asked again after the window');
        expect(gate.count('/chain/register'), 2);
        gate.registered = false;
      }
      // the windows: long = 30 min ± 10, short = 60-120 s
      for (var i = 0; i < 200; i++) {
        expect(LiquidChainClient.backoffFor('PROOF').inSeconds, inInclusiveRange(1200, 2400));
        expect(LiquidChainClient.backoffFor('REG_BUDGET').inSeconds, inInclusiveRange(1200, 2400));
        expect(LiquidChainClient.shortBackoff().inSeconds, inInclusiveRange(60, 120));
      }
    });

    test('a hold ends when EITHER clock ran its length: the phone slept (wall on, Stopwatch stopped) → it ends', () async {
      gate.overrides['/chain/register'] = [(503, {'error': 'REG_BUDGET'})];
      final c = client();
      expect((await c.read()).why, 'REG_BUDGET');
      expect(gate.count('/chain/register'), 1);
      wall += const Duration(minutes: 41); // asleep past the longest window: Android's Stopwatch did not count it
      expect((await c.read()).state, 'ok', reason: 'sleep must not stretch a hold');
      expect(gate.count('/chain/register'), 2);
    });

    test('both clocks still (a suspended process) keeps the hold; a wall clock set BACK counts as zero, never stretches', () async {
      gate.overrides['/chain/register'] = [(503, {'error': 'REG_BUDGET'})];
      final c = client();
      expect((await c.read()).why, 'REG_BUDGET');
      expect((await c.read()).why, 'REG_BUDGET', reason: 'no clock moved: still held');
      wall -= const Duration(days: 3); // set back
      now += const Duration(minutes: 19, seconds: 59);
      expect((await c.read()).why, 'REG_BUDGET');
      expect(gate.count('/chain/register'), 1, reason: 'held: nothing sent');
      now += const Duration(minutes: 20, seconds: 2); // the monotonic one alone ends it, however far the wall went back
      expect((await c.read()).state, 'ok');
      expect(gate.count('/chain/register'), 2);
    });

    test('a 429 on FIND (even RATE_LIMITED) is a SHORT hold: nothing inside 60 s, a new find after 120 s', () async {
      gate.registered = true;
      gate.overrides['/chain/find'] = [(429, {'error': 'RATE_LIMITED'})];
      final c = client();
      expect((await c.read()).why, 'RATE_LIMITED');
      expect(gate.count('/chain/find'), 1);
      now += const Duration(seconds: 59);
      expect((await c.read()).why, 'RATE_LIMITED');
      expect(await c.history(), isNull);
      expect(gate.count('/chain/find'), 1, reason: 'inside the short hold: nothing sent');
      now += const Duration(seconds: 62); // 121 s: past every short window — never the 20-40 min one
      expect((await c.read()).state, 'ok');
      expect(gate.count('/chain/find'), 2);
      expect(gate.count('/chain/register'), 0);
    });

    test('a 429 or an unreachable gate on BALANCE/HISTORY holds the reads short, then reads again', () async {
      gate.registered = true;
      final c = client();
      expect((await c.read()).state, 'ok');
      final reads = gate.count('/chain/balance');
      gate.overrides['/chain/balance'] = [(429, {'error': 'RATE_LIMITED'})];
      expect((await c.chainBalance()).why, 'RATE_LIMITED');
      now += const Duration(seconds: 59);
      expect((await c.read()).why, 'RATE_LIMITED');
      expect(gate.count('/chain/balance'), reads + 1, reason: 'held: no read inside the window');
      now += const Duration(seconds: 62);
      expect((await c.read()).state, 'ok');
      // a gate that does not answer in time is a network failure: the same short hold
      final keep = liquidTimeout;
      addTearDown(() => liquidTimeout = keep);
      liquidTimeout = const Duration(milliseconds: 300);
      gate.stall.add('/chain/history');
      expect(await c.history(), isNull);
      gate.stall.remove('/chain/history');
      final hist = gate.count('/chain/history');
      expect((await c.read()).why, 'GATE_TIMEOUT');
      expect(gate.count('/chain/history'), hist, reason: 'held after the timeout');
      now += const Duration(seconds: 121);
      expect((await c.read()).txs, hasLength(3));
    });

    test('CHAIN_DISABLED and read errors are not held: asked again on the next tick', () async {
      gate.registered = true;
      gate.active = false;
      final c = client();
      expect((await c.read()).why, 'CHAIN_DISABLED');
      expect((await c.read()).why, 'CHAIN_DISABLED');
      expect(gate.count('/chain/find'), 2);
      gate.active = true;
      gate.overrides['/chain/balance'] = [(503, {'error': 'NODE_STALE'})];
      expect((await c.read()).why, 'NODE_STALE');
      expect((await c.read()).state, 'ok');
    });

    test('a history slower than its bound costs only the history, never the balance', () async {
      final keep = LiquidChainClient.historyTimeout;
      addTearDown(() => LiquidChainClient.historyTimeout = keep);
      LiquidChainClient.historyTimeout = const Duration(milliseconds: 300);
      gate.stall.add('/chain/history'); // a slow history read: it does not answer
      final s = await client().read();
      expect((s.state, s.txs), ('ok', null));
      expect(s.asset(lbtcAsset)!.confirmed, BigInt.from(100000));
    });

    test('an http gate that is not loopback never receives the key material', () async {
      final keep = liquidGateUrl;
      addTearDown(() => liquidGateUrl = keep);
      liquidGateUrl = 'http://gate.invalid/api/liquid';
      expect((await client().chainBalance()).why, 'INSECURE_GATE');
      liquidGateUrl = '';
      expect((await client().ensureChain()).why, 'GATE_OFF');
      expect(gate.hits, isEmpty);
    });

    group('the send path on the chain (app delta #4): one path, the chain key, index 0 only', () {
      final ours = 'ab' * 32; // the txid the fake build signs; the fake /send answers delivered with it
      late List<String> builds;
      late MemoryLiquidIntentStore store;
      LiquidSendFlow flowOn(LiquidChainClient c) => LiquidSendFlow(
            driver: LiquidSendDriver(store: store, address: gateAddrs[0]!, blinder: liquidAccount(seed).blinder, gate: LiquidSendGate(chain: c, ownScriptPubKey: ownScript)),
            store: store,
            network: 'liquid',
            wif: 'cT1',
            scriptPubKey: ownScript,
            build: (plan) {
              builds.add(plan);
              return '{"hex":"0200000001$ours","txid":"$ours"}';
            },
          );
      setUp(() {
        builds = [];
        store = MemoryLiquidIntentStore();
      });

      test('read + history + quote + send + poll: coins of /chain/balance, /send with the chain key, and NO /watch, /utxos or /txs', () async {
        final c = client();
        final flow = flowOn(c);
        final card = await c.read(); // the home tick: balance + history
        expect((card.state, card.txs?.length), ('ok', 3));

        final q = await flow.quote(payAsset: lbtcAsset, targetSat: BigInt.from(50000), recipient: gateAddrs[7]!);
        expect(q.why, isNull);
        // the plan's snapshot is the index-0 rows of ONE /chain/balance read; the index-1 coin is not even in it
        expect(q.q!.utxos.map((u) => u.outpoint), ['${'d0' * 32}:1', '${'d1' * 32}:0']);
        final plan = jsonDecode(q.q!.planJson) as Map;
        expect([for (final i in plan['inputs'] as List) '${i['txid']}:${i['vout']}'], ['${'d0' * 32}:1']);
        expect((plan['inputs'] as List).single['script_pubkey'], ownScript);
        expect((plan['inputs'] as List).single.keys, isNot(contains('value_blinder')), reason: 'an explicit coin: nothing to open');
        expect((plan['inputs'] as List).single.keys, isNot(contains('value_commitment')));
        final fees = gate.hits.singleWhere((h) => h.path == '/fees');
        expect((fees.uri.queryParameters['address'], fees.headers['x-liquid-chain-key']), (gateAddrs[0], keyW));

        final r = await flow.send(q.q!);
        expect(r.state, 'sent');
        final post = gate.hits.singleWhere((h) => h.path == '/send');
        expect(post.method, 'POST');
        expect(post.body, {'address': gateAddrs[0], 'hex': '0200000001$ours'});
        expect(post.headers['x-liquid-chain-key'], keyW);
        expect(post.headers.containsKey('x-liquid-token'), isFalse);
        expect(store.items.single.status, liquidIntentVerificando);

        gate.txAnswers[ours] = (200, {'confirmations': 2, 'blockheight': 4200001});
        await flow.poll();
        expect(store.items.single.status, liquidIntentConfirmada);
        final probe = gate.hits.lastWhere((h) => h.path == '/tx');
        expect(probe.uri.queryParameters, {'address': gateAddrs[0], 'txid': ours});
        expect(probe.headers['x-liquid-chain-key'], keyW);

        expect((gate.count('/watch'), gate.count('/utxos'), gate.count('/txs')), (0, 0, 0), reason: 'the node paths die at the gate: never asked');
        for (final h in gate.hits) {
          expect(h.uri.toString(), isNot(contains(keyW)), reason: 'the chain key only in the header');
          expect(jsonEncode(h.body ?? {}), isNot(contains(liquidAccount(seed).blinder)), reason: 'the blinder never leaves for a send');
        }
      });

      test('index != 0 never enters the plan: a target only the index-1 coin could pay is refused, nothing built or POSTed', () async {
        final flow = flowOn(client());
        final q = await flow.quote(payAsset: lbtcAsset, targetSat: BigInt.from(500000), recipient: gateAddrs[7]!);
        expect(q.q, isNull);
        expect(q.why, startsWith('SELECT:'));
        expect(builds, isEmpty);
        expect(gate.count('/send'), 0);
      });

      test('a confidential index-0 coin is SPENT with the row\'s own factors: quote → plan → build → /send', () async {
        final c = client();
        final flow = flowOn(c);
        // only the confidential DePix coin can pay this; the fee comes from the explicit L-BTC one
        final q = await flow.quote(payAsset: depixAsset, targetSat: BigInt.from(1000), recipient: gateAddrs[7]!);
        expect(q.why, isNull);
        final plan = jsonDecode(q.q!.planJson) as Map;
        final inputs = {for (final i in (plan['inputs'] as List).cast<Map>()) '${i['txid']}:${i['vout']}': i};
        expect(inputs.keys.toSet(), {'${'d0' * 32}:1', '${'d1' * 32}:0'});
        final ct = inputs['${'d1' * 32}:0']!;
        // byte for byte what the gate sent: display order, lowercase, no prefix — the crate un-reverses the factors
        expect((ct['asset_blinder'], ct['value_blinder'], ct['asset_commitment'], ct['value_commitment']), (
          lab7Confidential['assetBlinder'], lab7Confidential['valueBlinder'],
          lab7Confidential['assetCommitment'], lab7Confidential['valueCommitment'],
        ));
        expect(ct['value_blinder'], isNot(liquidAccount(seed).blinder), reason: 'never the SLIP-77 key of the script');
        final ex = inputs['${'d0' * 32}:1']!;
        for (final k in ['asset_blinder', 'value_blinder', 'asset_commitment', 'value_commitment']) {
          expect(ex.containsKey(k), isFalse, reason: 'explicit: no $k');
        }
        expect(builds, isEmpty, reason: 'a quote signs nothing');

        final r = await flow.send(q.q!);
        expect(r.state, 'sent');
        expect(builds.single, q.q!.planJson, reason: 'the plan the crate is handed is this one');
        expect((gate.hits.singleWhere((h) => h.path == '/send').body as Map)['hex'], '0200000001$ours');
        final coins = await LiquidSendGate(chain: c, ownScriptPubKey: ownScript).coins();
        final depix = coins!.singleWhere((u) => u.asset == depixAsset);
        expect((depix.spendable, depix.valueBlinder), (true, lab7Confidential['valueBlinder']));
      });

      test('a /chain/balance of the delta #5 shape (no blinders) is no coin list: UTXOS, nothing built', () async {
        final flow = flowOn(client());
        Map<String, Object?> strip(Object? r) => Map.of(r! as Map<String, Object?>)..remove('assetBlinder')..remove('valueBlinder');
        gate.balanceBody = {...gate.balanceBody, 'coins': [for (final r in gate.balanceBody['coins']! as List) strip(r)]};
        expect((await flow.quote(payAsset: lbtcAsset, targetSat: BigInt.from(50000), recipient: gateAddrs[7]!)).why, 'UTXOS');
        expect(builds, isEmpty);
        expect(gate.count('/send'), 0);
      });

      test('a failed coins read before the plan is a declared error (UTXOS), never a partial plan', () async {
        final c = client();
        final flow = flowOn(c);
        for (final (status, code) in [(503, 'CHAIN_WARMING'), (502, 'NODE_STALE'), (503, 'CHAIN_READ_TIMEOUT')]) {
          gate.overrides['/chain/balance'] = [(status, {'error': code})];
          expect((await flow.quote(payAsset: lbtcAsset, targetSat: BigInt.from(50000), recipient: gateAddrs[7]!)).why, 'UTXOS', reason: code);
        }
        // a coin we cannot read, an index-0 coin under a script that is not ours, another chain's body: no plan at all
        final good = gate.balanceBody;
        for (final bad in [
          {...good, 'coins': [...(good['coins'] as List), {...coin('d3' * 32, 0, 1, lbtcAsset, 5), 'value_sat': '5'}]},
          {...good, 'coins': [{...coin('d0' * 32, 1, 0, lbtcAsset, 100000), 'scriptPubKey': '0014${'ef' * 20}'}]},
          {...good, 'chain_id': 'w_someone_else'},
        ]) {
          gate.balanceBody = bad;
          expect((await flow.quote(payAsset: lbtcAsset, targetSat: BigInt.from(50000), recipient: gateAddrs[7]!)).why, 'UTXOS');
        }
        expect(builds, isEmpty);
        expect(gate.count('/send') + gate.count('/utxos') + gate.count('/watch'), 0);
      });

      test('a stale chain key on /send re-finds ONCE and re-POSTs the same hex; an address outside the window is not "delivered"', () async {
        final c = client();
        final flow = flowOn(c);
        final q = (await flow.quote(payAsset: lbtcAsset, targetSat: BigInt.from(50000), recipient: gateAddrs[7]!)).q!;
        final finds = gate.count('/chain/find');
        gate.sendAnswers.add((401, {'error': 'CHAIN_KEY'}));
        expect((await flow.send(q)).state, 'sent');
        expect(gate.count('/chain/find'), finds + 1);
        expect(gate.hits.where((h) => h.path == '/send').map((h) => (h.body as Map)['hex']).toSet(), {'0200000001$ours'});
        // the gate's window check: a driver speaking for an address that is not the chain's gets no acceptance
        final outside = await LiquidSendGate(chain: c, ownScriptPubKey: ownScript).send(address: 'lq1qnot-ours', hex: 'ff');
        expect(outside.status, 'unknown');
      });
    });
  });
}
