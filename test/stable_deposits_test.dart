import 'dart:convert' show ascii;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/chain_balances.dart';
import 'package:wallet/stable_deposits.dart';
import 'package:wallet/stable_history.dart';
import 'package:wallet/wallet_seed.dart' show checksumEvmAddress, keccak256;

import 'stable_vectors.dart';

/// A node that answers by method and records what it was asked: a handler returning an Error/Exception THROWS.
RpcFn node(Map<String, Object? Function(List<dynamic>)> on, {List<String>? seen}) => (nodes, method, params) async {
  seen?.add(method);
  final h = on[method];
  if (h == null) throw UnimplementedError(method);
  final r = h(params);
  if (r is Error) throw r;
  if (r is Exception) throw r;
  return r;
};

final _sender = '0x${'ab' * 20}';
final _usdtPoly = polygonTokens['USDT']!;
final _usdcSol = solanaMints['USDC']!;

StableBalance bal(String network, String symbol, int? raw) => StableBalance(network, symbol, raw == null ? null : BigInt.from(raw));

/// The padded, lowercased receiver slot the scan filters on.
final _receiver = '0x${'0' * 24}${vEvmAddress.substring(2).toLowerCase()}';

/// A Transfer log as a node returns it: topics are [sig, from, to] — three slots, the from one ANY when the query
/// asks for transfers to us.
Map<String, Object?> log(String txid, int amount, {required int block, String? from, String? to}) => {
  'transactionHash': txid,
  'data': '0x${amount.toRadixString(16)}',
  'topics': [
    transferTopic,
    '0x${'0' * 24}${(from ?? _sender).substring(2).toLowerCase()}',
    '0x${'0' * 24}${(to ?? vEvmAddress).substring(2).toLowerCase()}',
  ],
  'blockNumber': '0x${block.toRadixString(16)}',
};

int hexOf(String s) => int.parse(s.replaceFirst('0x', ''), radix: 16);

void main() {
  late Directory dir;
  late StableHistory h;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('deposits');
    h = StableHistory.dir(dir);
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('the first read is the baseline: no scan, nothing recorded', () async {
    final seen = <String>[];
    final n = await detectDeposits(polygon: vEvmAddress, solana: vSolAddress, fresh: [bal('Polygon', 'USDT', 16)], history: h, call: node(const {}, seen: seen));
    expect(n, 0);
    expect(seen, isEmpty);
    expect((await h.meta('polygon:USDT'))!.balance, '16');
  });

  test('an equal balance is nothing; an unknown balance is never compared', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '16', block: 100, tsMs: 1));
    final seen = <String>[];
    final n = await detectDeposits(polygon: vEvmAddress, solana: vSolAddress, fresh: [bal('Polygon', 'USDT', 16), bal('Solana', 'USDC', null)], history: h, call: node(const {}, seen: seen));
    expect(n, 0);
    expect(seen, isEmpty);
  });

  test('a spend moves the baseline and scans nothing', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '16', block: 100, tsMs: 1));
    final seen = <String>[];
    final n = await detectDeposits(polygon: vEvmAddress, solana: vSolAddress, fresh: [bal('Polygon', 'USDT', 10)], history: h, call: node(const {}, seen: seen));
    expect(n, 0);
    expect(seen, isEmpty);
    final m = await h.meta('polygon:USDT');
    expect((m!.balance, m.block), ('10', 100));
  });

  test('a Polygon increase records the real transfer: amount, counterparty, block time', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    final seen = <String>[];
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({
        'eth_blockNumber': (_) => '0x65',
        'eth_getLogs': (p) {
          expect(hexOf(p[0]['fromBlock'] as String), 101, reason: 'the scan resumes right after the baseline block');
          expect(p[0]['address'], _usdtPoly);
          // the topics are [sig, from, to]: ANY sender, US. Putting our address in the from slot (the mistake until
          // the 12-20 review) would select our OWN outflows as deposits.
          expect(p[0]['topics'], [transferTopic, null, _receiver]);
          return [log('0xtx1', 6, block: 101)];
        },
        'eth_getBlockByNumber': (p) => {'timestamp': '0x${(1700000100).toRadixString(16)}'},
      }, seen: seen),
    );
    expect(n, 1);
    expect(seen, ['eth_blockNumber', 'eth_getLogs', 'eth_getBlockByNumber']);
    final row = (await h.txs()).single;
    expect(
      row,
      isA<StableTx>()
          .having((t) => t.id, 'id', '0xtx1')
          .having((t) => t.net, 'net', 'polygon')
          .having((t) => t.dir, 'dir', 'in')
          .having((t) => t.status, 'status', 'confirmed')
          .having((t) => t.amount, 'amount', '6')
          .having((t) => t.cp, 'cp', checksumEvmAddress(_sender))
          .having((t) => t.tsMs, 'ts', 1700000100000)
          .having((t) => t.block, 'block', 101),
    );
    final m = await h.meta('polygon:USDT');
    expect((m!.balance, m.block), ('16', 101));
  });

  test('a transaction already in the history is never recorded twice', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    await h.appendTx(StableTx(id: '0xtx1', net: 'polygon', symbol: 'USDT', amount: '6', dir: 'in', cp: _sender, tsMs: 2, status: 'confirmed'));
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({'eth_blockNumber': (_) => '0x65', 'eth_getLogs': (_) => [log('0xtx1', 6, block: 101)], 'eth_getBlockByNumber': (_) => {'timestamp': '0x65746f6f'}}),
    );
    expect(n, 0);
    expect(await h.txs(), hasLength(1));
    expect((await h.meta('polygon:USDT'))!.block, 101, reason: 'the baseline still advances');
  });

  test('a node refusing the wide range is asked once more, narrow', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    var asks = 0;
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({
        'eth_blockNumber': (_) => '0x186a0', // 100000: the wide range is huge, the narrow one small
        'eth_getLogs': (p) {
          asks++;
          final from = hexOf(p[0]['fromBlock'] as String);
          if (from < 99900) throw RpcError('query returned more than 10000 results');
          return [log('0xtx1', 6, block: 100000)];
        },
        'eth_getBlockByNumber': (_) => {'timestamp': '0x65746f6f'},
      }),
    );
    expect((n, asks), (1, 2));
    expect((await h.txs()).single.id, '0xtx1');
  });

  test('a refused scan twice leaves the baseline alone: the next read retries', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({'eth_blockNumber': (_) => '0x65', 'eth_getLogs': (_) => throw RpcError('nope')}),
    );
    expect(n, 0);
    expect((await h.meta('polygon:USDT'))!.balance, '10');
  });

  test('a Solana increase is valued from the token-balance delta, the counterparty from the account that went down', () async {
    await h.appendMeta(const StableMeta(key: 'solana:USDC', balance: '10', tsMs: 1));
    // sigOld is already in the history; sigNew is the deposit
    await h.appendTx(StableTx(id: 'sigOld', net: 'solana', symbol: 'USDC', amount: '1', dir: 'in', cp: '', tsMs: 2, status: 'confirmed'));
    final seen = <String>[];
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Solana', 'USDC', 16)],
      history: h,
      call: node({
        'getSignaturesForAddress': (_) => [
          {'signature': 'sigOld', 'blockTime': 100},
          {'signature': 'sigNew', 'blockTime': 1700000100},
        ],
        'getTransaction': (p) => {
          'meta': {
            'err': null,
            'preTokenBalances': [
              {'accountIndex': 1, 'mint': _usdcSol, 'owner': vSolAddress, 'uiTokenAmount': {'amount': '10'}},
              {'accountIndex': 2, 'mint': _usdcSol, 'owner': _sender, 'uiTokenAmount': {'amount': '100'}},
            ],
            'postTokenBalances': [
              {'accountIndex': 1, 'mint': _usdcSol, 'owner': vSolAddress, 'uiTokenAmount': {'amount': '16'}},
              {'accountIndex': 2, 'mint': _usdcSol, 'owner': _sender, 'uiTokenAmount': {'amount': '94'}},
            ],
          },
        },
      }, seen: seen),
    );
    expect(n, 1);
    expect(seen, ['getSignaturesForAddress', 'getTransaction'], reason: 'the known signature is never opened');
    final row = (await h.txs()).firstWhere((t) => t.id == 'sigNew');
    expect((row.net, row.dir, row.amount, row.cp, row.tsMs, row.status), ('solana', 'in', '6', _sender, 1700000100000, 'confirmed'));
    expect((await h.meta('solana:USDC'))!.balance, '16');
  });

  test('a failed or unopenable Solana transaction is skipped and the baseline stays', () async {
    await h.appendMeta(const StableMeta(key: 'solana:USDC', balance: '10', tsMs: 1));
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Solana', 'USDC', 16)],
      history: h,
      call: node({'getSignaturesForAddress': (_) => [
        {'signature': 'sigX', 'blockTime': 100},
      ], 'getTransaction': (_) => null}),
    );
    expect(n, 0);
    expect(await h.txs(), isEmpty);
    expect((await h.meta('solana:USDC'))!.balance, '10');
    expect((await h.meta('solana:USDC'))!.block, 100, reason: 'the high-water persists so the window never re-opens');
  });

  // ── the 12-20 review regressions ──

  test('the Transfer topic is the real ERC-20 one, computed from the signature string', () {
    // the vector is computed here — independently of the lib constant — and pinned to the public value too
    final hash = keccak256(Uint8List.fromList(ascii.encode('Transfer(address,address,uint256)')));
    final computed = '0x${hash.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    expect(computed, '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef');
    expect(transferTopic, computed, reason: 'a digit off in the constant makes every Polygon scan match nothing');
  });

  test('a log not addressed to us is never a deposit, even if a node returns it', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({
        'eth_blockNumber': (_) => '0x65',
        // a misbehaving node answers the to-us filter with a transfer FROM us anyway
        'eth_getLogs': (_) => [log('0xout', 6, block: 101, from: vEvmAddress, to: _sender)],
        'eth_getBlockByNumber': (_) => {'timestamp': '0x65746f6f'},
      }),
    );
    expect(n, 0);
    expect(await h.txs(), isEmpty);
  });

  test('a Polygon match whose block cannot be dated keeps the baseline: the next read retries it', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    final n = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({
        'eth_blockNumber': (_) => '0x65',
        'eth_getLogs': (_) => [log('0xtx1', 6, block: 101)],
        'eth_getBlockByNumber': (_) => throw RpcError('header down'),
      }),
    );
    expect(n, 0);
    final m = await h.meta('polygon:USDT');
    expect((m!.balance, m.block), ('10', 100), reason: 'an undated match must not be absorbed into the baseline');
    // the retry, with a healthy node: the row lands now
    final n2 = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 16)],
      history: h,
      call: node({'eth_blockNumber': (_) => '0x65', 'eth_getLogs': (_) => [log('0xtx1', 6, block: 101)], 'eth_getBlockByNumber': (_) => {'timestamp': '0x65746f6f'}}),
    );
    expect(n2, 1);
    expect((await h.txs()).single.id, '0xtx1');
  });

  test('a Solana increase that cannot be valued does not re-open the same window forever', () async {
    await h.appendMeta(const StableMeta(key: 'solana:USDC', balance: '10', tsMs: 1));
    final opened = <String>[];
    Object? txHandler(List<dynamic> p) {
      opened.add(p[0] as String);
      return null; // nothing can be opened: the increase stays unresolved
    }

    final n1 = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Solana', 'USDC', 16)],
      history: h,
      call: node({
        'getSignaturesForAddress': (_) => [
          {'signature': 'sigA', 'blockTime': 100},
          {'signature': 'sigB', 'blockTime': 200},
        ],
        'getTransaction': txHandler,
      }),
    );
    expect(n1, 0);
    expect(opened, ['sigA', 'sigB'], reason: 'the first scan opens the whole window');
    expect((await h.meta('solana:USDC'))!.block, 200, reason: 'the high-water persists even with nothing recorded');

    // the next refresh: sigA and sigB are behind the high-water — only the NEW one is opened
    opened.clear();
    final n2 = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Solana', 'USDC', 16)],
      history: h,
      call: node({
        'getSignaturesForAddress': (_) => [
          {'signature': 'sigA', 'blockTime': 100},
          {'signature': 'sigB', 'blockTime': 200},
          {'signature': 'sigC', 'blockTime': 300},
        ],
        'getTransaction': txHandler,
      }),
    );
    expect(n2, 0);
    expect(opened, ['sigC'], reason: 'the high-water moved: one light call per refresh, not 25 opens forever');
    expect((await h.meta('solana:USDC'))!.balance, '10', reason: 'an unresolved increase keeps its baseline');
  });

  test('a token spent to zero (the omitted USDC.e row) follows the baseline down, so a later deposit scans', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDC.e', balance: '100', block: 100, tsMs: 1));
    // readStableBalances omits the USDC.e row only when the balance is zero: absent from fresh == spent to zero
    final n = await detectDeposits(polygon: vEvmAddress, solana: vSolAddress, fresh: [bal('Polygon', 'USDT', 5)], history: h, call: node(const {}));
    expect(n, 0);
    expect((await h.meta('polygon:USDC.e'))!.balance, '0', reason: 'the baseline follows the spend to zero, without a scan');
    // a deposit of 50 is now measured from 0: an increase, so the scan runs and records it
    final n2 = await detectDeposits(
      polygon: vEvmAddress,
      solana: vSolAddress,
      fresh: [bal('Polygon', 'USDT', 5), bal('Polygon', 'USDC.e', 50)],
      history: h,
      call: node({
        'eth_blockNumber': (_) => '0x65',
        'eth_getLogs': (_) => [log('0xtx9', 50, block: 101, from: _sender)],
        'eth_getBlockByNumber': (_) => {'timestamp': '0x65746f6f'},
      }),
    );
    expect(n2, 1);
    expect((await h.txs()).single.id, '0xtx9');
  });
}
