import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet/stable_history.dart';

void main() {
  late Directory dir;
  late StableHistory h;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('stable_history');
    h = StableHistory.dir(dir);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  StableTx tx(String id, {String status = 'pending', int ts = 1}) => StableTx(
    id: id,
    net: 'polygon',
    symbol: 'USDT',
    amount: '123456',
    dir: 'out',
    cp: '0xabc',
    tsMs: ts,
    status: status,
  );

  test('a send round-trips exactly, amount as text (never a double)', () async {
    await h.appendTx(tx('aa', ts: 1703000000000));
    final got = await h.txs();
    expect(got, hasLength(1));
    expect(
      got.single,
      isA<StableTx>()
          .having((t) => t.id, 'id', 'aa')
          .having((t) => t.amount, 'amount', '123456')
          .having((t) => t.tsMs, 'ts', 1703000000000)
          .having((t) => t.status, 'status', 'pending')
          .having((t) => t.cp, 'cp', '0xabc'),
    );
  });

  test('fromSend is the pending row of a signed send', () {
    final t = StableTx.fromSend(id: 's', net: 'solana', symbol: 'USDC', amount: '5', to: 'addr', createdMs: 9);
    expect((t.dir, t.status, t.cp, t.tsMs), ('out', 'pending', 'addr', 9));
  });

  test('the last line per id wins: a settle update follows its pending row', () async {
    await h.appendTx(tx('aa', status: 'pending', ts: 1));
    await h.appendTx(tx('aa', status: 'confirmed', ts: 2));
    await h.appendTx(tx('bb', status: 'returned', ts: 3));
    final got = await h.txs();
    expect(got.map((t) => (t.id, t.status)), [('aa', 'confirmed'), ('bb', 'returned')]);
  });

  test('a torn or corrupt line is skipped, never fatal', () async {
    await h.appendTx(tx('aa'));
    final f = File('${dir.path}/stable_history.jsonl');
    await f.writeAsString('{"kind":"tx","id":"torn\n', mode: FileMode.append);
    await f.writeAsString('not json at all\n', mode: FileMode.append);
    await h.appendTx(tx('bb'));
    final got = await h.txs();
    expect(got.map((t) => t.id), ['aa', 'bb']);
  });

  test('meta round-trips, the last row per key wins', () async {
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '10', block: 100, tsMs: 1));
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '20', block: 200, tsMs: 2));
    await h.appendMeta(const StableMeta(key: 'solana:USDC', balance: '7', tsMs: 3));
    final a = await h.meta('polygon:USDT');
    expect((a!.balance, a.block), ('20', 200));
    expect((await h.meta('solana:USDC'))!.balance, '7');
    expect(await h.meta('polygon:USDC.e'), isNull);
  });

  test('over the cap the file compacts: last per id, still parseable, at the cap', () async {
    // maxLines + 5 rows, ids overlapping so the compaction has something to collapse
    for (var i = 0; i <= StableHistory.maxLines + 4; i++) {
      await h.appendTx(tx('id${i % 10}', status: i.isEven ? 'pending' : 'confirmed', ts: i));
    }
    final lines = (await File('${dir.path}/stable_history.jsonl').readAsLines()).where((l) => l.trim().isNotEmpty);
    expect(lines.length, lessThanOrEqualTo(StableHistory.maxLines));
    final got = await h.txs();
    expect(got, hasLength(10));
    for (final t in got) {
      expect(t.tsMs % 10, int.parse(t.id.substring(2)), reason: 'the row kept is a real one, of its own id');
      expect(t.status, t.tsMs.isEven ? 'pending' : 'confirmed', reason: 'the LAST row per id wins');
    }
    // and the compacted file reads again cleanly
    expect((await h.txs()).length, 10);
  });

  test('appendMeta compacts too: meta-only churn cannot grow the file forever', () async {
    // 2001 lines the store cannot parse (junk kind): over the cap, so the next appendMeta must rewrite the file
    final f = File('${dir.path}/stable_history.jsonl');
    await f.writeAsString('${List.filled(StableHistory.maxLines + 1, '{"kind":"junk"}').join('\n')}\n');
    await h.appendMeta(const StableMeta(key: 'polygon:USDT', balance: '1', tsMs: 1));
    final lines = (await f.readAsLines()).where((l) => l.trim().isNotEmpty).toList();
    expect(lines, hasLength(1), reason: 'the junk is gone and the meta is the only line left');
    expect((await h.meta('polygon:USDT'))!.balance, '1');
  });

  test('the file is created 0600 (POSIX)', () async {
    await h.appendTx(tx('aa'));
    if (Platform.isWindows) return;
    final st = await Process.run('stat', ['-c', '%a', '${dir.path}/stable_history.jsonl']);
    expect(st.stdout.toString().trim(), '600');
  });
}
