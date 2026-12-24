// Deposit detection for the stablecoin rails: the balance the home already reads is the DETECTOR — when a token's
// balance goes UP since the last baseline, the real transactions behind it are fetched with a small directed query
// (Polygon: `eth_getLogs` for Transfers TO us since the last scanned block; Solana: `getSignaturesForAddress` +
// `getTransaction` for the new signatures) and recorded in the history as they happened on-chain.
//
// The RPC budget is the point: a scan runs ONLY on a detected increase, one small query per token, never a history
// sweep. A scan that fails (a node down, a range refused) leaves the baseline where it was — the next read retries;
// a Polygon match whose block could not be dated also holds the baseline (it retries); a Solana signature that
// could not be valued is passed by the per-token high-water instead (the window never re-opens — see _scanSolana);
// nothing here ever throws at the caller and never guesses an amount.
//
// Known ceiling, by the nodes' own design: a deposit that arrived while the app was closed for longer than the scan
// window (public Polygon nodes cap the log range; the first window after a baseline without a block is
// [firstScanBlocks]) is not recorded — the balance is right, the row is missing. The block advances with every
// baseline, so after the first detection the window only matters after a long closure.
import 'chain_balances.dart';
import 'stable_history.dart';
import 'wallet_seed.dart' show checksumEvmAddress;

/// ERC-20 `Transfer(address,address,uint256)`, the log topic every token transfer carries. The test computes the
/// keccak256 of the signature string itself and pins BOTH this constant and the public value — a digit off here
/// (it was, until the 12-20 review) makes every scan match nothing, silently.
const transferTopic = '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef';

/// How far back a scan reaches when the baseline has no block yet: the first window after the first baseline.
const firstScanBlocks = 2000;
/// The retry window when a node refuses the range above (some public Polygon nodes cap at ~100).
const narrowScanBlocks = 100;
/// Signatures fetched per Solana scan (only the ones not already in the history are opened).
const solanaSigLimit = 25;

String _hex(BigInt v) => '0x${v.toRadixString(16)}';
BigInt _unhex(String s) => BigInt.parse(s.replaceFirst('0x', ''), radix: 16);
int _nowMs() => DateTime.now().millisecondsSinceEpoch;

/// What arrived since the last baseline, recorded; how many rows were written. [fresh] is the balance list the home
/// just read (the same read that shows the balance): the comparison is against the persisted baseline, so a deposit
/// that arrived while the app was closed is found on the first read after it opens.
Future<int> detectDeposits({
  required String polygon,
  required String solana,
  required List<StableBalance> fresh,
  required StableHistory history,
  RpcFn? call,
}) async {
  final ask = call ?? rpc;
  var recorded = 0;
  final known = {for (final t in await history.txs()) t.id};
  final seen = <String>{};
  for (final b in fresh) {
    seen.add('${b.network.toLowerCase()}:${b.symbol}');
    if (b.raw == null) continue; // unknown balance: nothing to compare, never guessed
    try {
      final key = '${b.network.toLowerCase()}:${b.symbol}';
      final meta = await history.meta(key);
      if (meta == null) {
        // the first read: the baseline IS now, nothing to detect (a deposit older than the install is out of reach)
        await history.appendMeta(StableMeta(key: key, balance: '${b.raw}', tsMs: _nowMs()));
        continue;
      }
      final prev = BigInt.parse(meta.balance);
      if (b.raw == prev) continue;
      if (b.raw! < prev) {
        // a spend: the send flow already recorded it; the baseline just follows (the block stays: a Transfer FROM us
        // is not what the scan looks for)
        await history.appendMeta(StableMeta(key: key, balance: '${b.raw}', block: meta.block, tsMs: _nowMs()));
        continue;
      }
      recorded += b.network == 'Polygon'
          ? await _scanPolygon(ask, wallet: polygon, symbol: b.symbol, meta: meta, balance: '${b.raw}', history: history, known: known)
          : await _scanSolana(ask, wallet: solana, symbol: b.symbol, meta: meta, balance: '${b.raw}', history: history, known: known);
    } catch (_) {
      // one token failing never stops the others, and never throws at the refresh: the baseline stays, next read retries
    }
  }
  // A token MISSING from the list was spent to zero — only the zero USDC.e row is omitted (chain_balances). The
  // baseline follows down WITHOUT a scan (the spend is the send hook's record), so a later deposit is measured from
  // zero, not from the pre-spend balance — which would read as a spend and lose the deposit row.
  for (final key in [
    for (final e in polygonTokens.entries) 'polygon:${e.key}',
    for (final e in solanaMints.entries) 'solana:${e.key}',
  ]) {
    if (seen.contains(key)) continue;
    final meta = await history.meta(key);
    if (meta != null && meta.balance != '0') {
      await history.appendMeta(StableMeta(key: key, balance: '0', block: meta.block, tsMs: _nowMs()));
    }
  }
  return recorded;
}

/// Transfers TO the wallet since the baseline's block. A node that refuses the range is asked once more with
/// [narrowScanBlocks]; a second refusal (or any other failure) leaves the baseline alone.
Future<int> _scanPolygon(
  RpcFn rpc, {
  required String wallet,
  required String symbol,
  required StableMeta meta,
  required String balance,
  required StableHistory history,
  required Set<String> known,
}) async {
  final contract = polygonTokens[symbol];
  if (contract == null) return 0;
  final latest = _unhex(await rpc(polygonRpcs, 'eth_blockNumber', const []) as String);
  final wide = meta.block != null ? BigInt.from(meta.block!) + BigInt.one : latest - BigInt.from(firstScanBlocks);
  final receiver = '0x${'0' * 24}${wallet.replaceFirst('0x', '').toLowerCase()}';
  // The Transfer topics are [sig, from, to]: the NULL in the from slot matches any sender. Putting OUR address in
  // the from slot (as this did until the 12-20 review) selects the transfers OUT of the wallet — the deposits never
  // match and unrecorded outflows would be recorded as inbound.
  Future<dynamic> logs(BigInt from) =>
      rpc(polygonRpcs, 'eth_getLogs', [
        {'address': contract, 'topics': [transferTopic, null, receiver], 'fromBlock': _hex(from), 'toBlock': _hex(latest)},
      ]);
  Object? result;
  try {
    result = await logs(wide);
  } on RpcError {
    result = await logs(latest - BigInt.from(narrowScanBlocks)); // a range refusal says nothing about a narrower one
  }
  if (result is! List) return 0;
  final times = <String, int>{}; // block hash/number -> ms: one read per distinct block of the scan
  var recorded = 0;
  var undated = 0; // matches that could not be dated: a transient failure — the baseline stays, the next read retries
  for (final l in result) {
    if (l is! Map) continue;
    final txid = l['transactionHash'];
    final data = l['data'];
    final topics = l['topics'];
    final blockN = l['blockNumber'];
    if (txid is! String || data is! String || topics is! List || topics.length < 3 || topics[1] is! String || blockN is! String) continue;
    if (topics[2] != receiver) continue; // to-slot sanity: a log not addressed to us is never a deposit, filter or no filter
    if (known.contains(txid)) continue; // recorded on an earlier scan: never a second row
    final bn = _unhex(blockN);
    final t = await _blockTime(rpc, blockN, times);
    if (t == null) {
      undated++;
      continue; // a block that cannot be dated is skipped, never guessed
    }
    await history.appendTx(
      StableTx(
        id: txid,
        net: 'polygon',
        symbol: symbol,
        amount: _unhex(data).toString(),
        dir: 'in',
        cp: checksumEvmAddress('0x${(topics[1] as String).replaceFirst('0x', '').substring(24).toLowerCase()}'),
        tsMs: t,
        status: 'confirmed',
        block: bn.toInt(),
      ),
    );
    known.add(txid);
    recorded++;
  }
  // The baseline moves only when EVERY match was accounted for. An undated match (a block whose header could not be
  // fetched) must retry — advancing would absorb it into the baseline and lose the row forever. An empty or fully
  // known scan advances: the window was consumed, rescanning it finds nothing new.
  if (undated == 0) {
    await history.appendMeta(StableMeta(key: 'polygon:$symbol', balance: balance, block: latest.toInt(), tsMs: _nowMs()));
  }
  return recorded;
}

/// The new signatures of the wallet, valued from the transactions themselves (the token-balance delta of OUR account
/// for the mint): a signature already in the history, a failed or pruned transaction is skipped, never valued by guess.
Future<int> _scanSolana(
  RpcFn rpc, {
  required String wallet,
  required String symbol,
  required StableMeta meta,
  required String balance,
  required StableHistory history,
  required Set<String> known,
}) async {
  final mint = solanaMints[symbol];
  if (mint == null) return 0;
  final sigs = await rpc(solanaRpcs, 'getSignaturesForAddress', [
    wallet,
    {'limit': solanaSigLimit},
  ]) as List?;
  if (sigs == null) return 0;
  // meta.block is the HIGH-WATER for Solana (the blockTime, in seconds, of the signatures a previous scan already
  // saw): without it an increase the scan could not value re-opened the SAME 25-signature window on every refresh,
  // hammering the public nodes forever. Ceiling accepted: a signature that could not be valued once is not retried
  // (the balance stays right, the row is missing), and a deposit in the same second as the newest seen one is not
  // recorded — same philosophy as the file itself: the chains remain the truth.
  final hwm = meta.block;
  var recorded = 0;
  int? newest;
  for (final s in sigs) {
    if (s is! Map) continue;
    final sig = s['signature'];
    final bt = s['blockTime'];
    if (sig is! String || bt is! int) continue; // a pending signature has no blockTime yet: it comes back confirmed
    if (newest == null || bt > newest) newest = bt;
    if (hwm != null && bt <= hwm) continue; // seen on an earlier scan: never re-fetched
    if (known.contains(sig)) continue;
    // ponytail: a swap INTO the token credits our account too and is recorded as a deposit from the funding account
    // (the amount and the time are real); filtering it needs parsed-instruction inspection — add when it misleads.
    final tx = await rpc(solanaRpcs, 'getTransaction', [
      sig,
      {'encoding': 'jsonParsed', 'maxSupportedTransactionVersion': 0},
    ]);
    if (tx is! Map) continue; // pruned, failed or unread: skipped, never valued by guess
    final txMeta = tx['meta'];
    if (txMeta is! Map || txMeta['err'] != null) continue;
    final delta = _ourDelta(txMeta, wallet, mint);
    if (delta == null || delta <= BigInt.zero) continue;
    await history.appendTx(
      StableTx(
        id: sig,
        net: 'solana',
        symbol: symbol,
        amount: delta.toString(),
        dir: 'in',
        cp: _counterparty(txMeta, wallet, mint),
        tsMs: bt * 1000,
        status: 'confirmed',
      ),
    );
    known.add(sig);
    recorded++;
  }
  // The balance advances only when something was actually found; the high-water advances whenever the window moved —
  // an increase that could not be valued then retries with ONLY the signatures newer than the high-water (one light
  // call per refresh), instead of re-opening the same window forever.
  if (recorded > 0 || (newest != null && (hwm == null || newest > hwm))) {
    await history.appendMeta(StableMeta(key: 'solana:$symbol', balance: recorded > 0 ? balance : meta.balance, block: newest ?? hwm, tsMs: _nowMs()));
  }
  return recorded;
}

/// OUR token-balance delta for [mint] in one transaction: post minus pre, per account of ours that holds it.
BigInt? _ourDelta(Map txMeta, String wallet, String mint) {
  final pre = txMeta['preTokenBalances'];
  final post = txMeta['postTokenBalances'];
  if (pre is! List || post is! List) return null;
  BigInt? sum;
  for (final p in post) {
    if (p is! Map || p['owner'] != wallet || p['mint'] != mint) continue;
    final amt = p['uiTokenAmount'];
    if (amt is! Map || amt['amount'] is! String) continue;
    BigInt before = BigInt.zero;
    for (final q in pre) {
      if (q is Map && q['accountIndex'] == p['accountIndex']) {
        final qa = q['uiTokenAmount'];
        if (qa is Map && qa['amount'] is String) before = BigInt.parse(qa['amount'] as String);
      }
    }
    sum = (sum ?? BigInt.zero) + (BigInt.parse(amt['amount'] as String) - before);
  }
  return sum;
}

/// The sender of a transfer to us: the account of the SAME mint that went DOWN. Best effort — '' when the transaction
/// does not show it (the amount and the time are what the feed shows; the counterparty is a courtesy).
String _counterparty(Map txMeta, String wallet, String mint) {
  final pre = txMeta['preTokenBalances'];
  final post = txMeta['postTokenBalances'];
  if (pre is! List || post is! List) return '';
  for (final q in pre) {
    if (q is! Map || q['owner'] == wallet || q['mint'] != mint) continue;
    for (final p in post) {
      if (p is! Map || p['accountIndex'] != q['accountIndex']) continue;
      final qa = q['uiTokenAmount'];
      final pa = p['uiTokenAmount'];
      if (qa is! Map || pa is! Map || qa['amount'] is! String || pa['amount'] is! String) continue;
      if (BigInt.parse(qa['amount'] as String) > BigInt.parse(pa['amount'] as String)) return '${q['owner']}';
    }
  }
  return '';
}

/// The block's timestamp in ms, one read per distinct block (the scan's blocks are few and repeat).
Future<int?> _blockTime(RpcFn rpc, String blockN, Map<String, int> times) async {
  final cached = times[blockN];
  if (cached != null) return cached;
  try {
    final b = await rpc(polygonRpcs, 'eth_getBlockByNumber', [blockN, false]);
    if (b is! Map || b['timestamp'] is! String) return null;
    final t = _unhex(b['timestamp'] as String) * BigInt.from(1000);
    times[blockN] = t.toInt();
    return t.toInt();
  } catch (_) {
    return null;
  }
}
