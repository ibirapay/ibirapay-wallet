// The stablecoin rails' own history (Polygon + Solana): one JSON object per line, append-only, in the app's support
// directory. Sends are recorded when signed (status `pending`) and updated when they settle; deposits are recorded
// when detected. The file is the record of what the app SAW — the chains remain the truth.
//
// A torn line (the app killed mid-write) is skipped on read, never fatal; over [_maxLines] the file is compacted
// (last line per id wins) through a temp + rename, so a crash during compaction leaves the old file whole.
//
// Not a secret store: no key, no token, no blinder — only what a block explorer already shows (id, address, amount).
// The file lives 0600 where `install(1)` exists (POSIX); on Windows and inside the Android sandbox the folder is
// already private to the app.
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// One history row. [id] is the transaction hash (Polygon) or the signature (Solana) — the dedup key; [amount] is
/// smallest units (6 decimals) AS TEXT, the same convention as [PendingSend], so it round-trips exactly.
class StableTx {
  const StableTx({
    required this.id,
    required this.net,
    required this.symbol,
    required this.amount,
    required this.dir,
    required this.cp,
    required this.tsMs,
    required this.status,
    this.block,
  });

  /// Builds the row of a signed send: status `pending` when it was signed, the settle outcome when it is cleared.
  StableTx.fromSend({
    required String id,
    required String net,
    required String symbol,
    required String amount,
    required String to,
    required int createdMs,
    String status = 'pending',
  }) : this(id: id, net: net, symbol: symbol, amount: amount, dir: 'out', cp: to, tsMs: createdMs, status: status);

  final String id;
  final String net; // 'polygon' | 'solana'
  final String symbol; // 'USDT' | 'USDC' | 'USDC.e'
  final String amount;
  final String dir; // 'in' | 'out'
  final String cp; // counterparty: the recipient (out) or the sender (in); '' when unknown
  final int tsMs; // unix milliseconds
  final String status; // 'pending' | 'confirmed' | 'returned' (out); 'confirmed' (in)
  final int? block; // Polygon block, for the deposits a scan found; null otherwise

  Map<String, Object?> toJson() => {
    'kind': 'tx',
    'id': id,
    'net': net,
    'symbol': symbol,
    'amount': amount,
    'dir': dir,
    'cp': cp,
    'ts': tsMs,
    'status': status,
    if (block != null) 'block': block,
  };

  factory StableTx.fromJson(Map<String, Object?> j) => StableTx(
    id: j['id'] as String,
    net: j['net'] as String,
    symbol: j['symbol'] as String,
    amount: j['amount'] as String,
    dir: j['dir'] as String,
    cp: j['cp'] as String? ?? '',
    tsMs: j['ts'] as int,
    status: j['status'] as String,
    block: j['block'] as int?,
  );
}

/// Where a deposit scan left off, per `<net>:<SYMBOL>`: the balance the scan saw (the increase detector's baseline)
/// and a per-network resume point in [block]. One line per key, the last one wins.
class StableMeta {
  const StableMeta({required this.key, required this.balance, this.block, required this.tsMs});

  final String key; // 'polygon:USDT' | 'solana:USDC'
  final String balance; // smallest units, as text
  final int? block; // Polygon: the block to resume `eth_getLogs` from; Solana: the high-water, the blockTime (s)
  // of the signatures a previous scan already saw (see stable_deposits.dart)
  final int tsMs;

  Map<String, Object?> toJson() => {
    'kind': 'meta',
    'key': key,
    'balance': balance,
    if (block != null) 'block': block,
    'ts': tsMs,
  };

  factory StableMeta.fromJson(Map<String, Object?> j) =>
      StableMeta(key: j['key'] as String, balance: j['balance'] as String, block: j['block'] as int?, tsMs: j['ts'] as int);
}

/// The JSONL store. Every operation, reads included, runs one at a time under one lock shared by all instances —
/// the same discipline as the pending store: a compaction must not overwrite an append it never saw.
class StableHistory {
  StableHistory() : _dir = null;

  /// Tests: the file goes into [dir], no path_provider.
  StableHistory.dir(Directory dir) : _dir = dir;

  final Directory? _dir;
  static const _name = 'stable_history.jsonl';

  /// Lines kept before a compaction rewrites the file (last per id wins). A few thousand rows is a few hundred KB.
  static const maxLines = 2000;

  static Future<void> _tail = Future<void>.value();
  static Future<T> _locked<T>(Future<T> Function() f) {
    final run = _tail.then((_) => f());
    _tail = run.then<void>(
      (_) {},
      onError: (_) {},
    );
    return run;
  }

  Future<File> _file() async {
    final d = _dir ?? await getApplicationSupportDirectory();
    if (!await d.exists()) await d.create(recursive: true);
    final f = File('${d.path}/$_name');
    if (!await f.exists()) {
      if (!Platform.isWindows) await Process.run('install', ['-m', '600', '/dev/null', f.path]);
      if (!await f.exists()) await f.create();
    }
    return f;
  }

  /// Appends one row. A history that cannot be written must NEVER stop a send or a refresh: the caller catches.
  Future<void> appendTx(StableTx tx) => _locked(() async {
    final f = await _file();
    await f.writeAsString('${jsonEncode(tx.toJson())}\n', mode: FileMode.append, flush: true);
    await _compact(f);
  });

  /// Appends one baseline row (the deposit scanner's own bookkeeping). Compacts like [appendTx]: a wallet whose
  /// balance moves only through external activity would otherwise grow the file one meta line per refresh, forever.
  Future<void> appendMeta(StableMeta m) => _locked(() async {
    final f = await _file();
    await f.writeAsString('${jsonEncode(m.toJson())}\n', mode: FileMode.append, flush: true);
    await _compact(f);
  });

  /// Every row, the LAST line per id winning (a settle update follows its `pending` row). A row that cannot be
  /// parsed is skipped, never fatal: it is a torn or corrupted line, not a reason to lose the rest.
  Future<List<StableTx>> txs() async => (await _read()).$1;

  Future<StableMeta?> meta(String key) async => (await _read()).$2[key];

  Future<(List<StableTx>, Map<String, StableMeta>)> _read() async {
    final f = await _file();
    if (!await f.exists()) return (const <StableTx>[], const <String, StableMeta>{});
    final byId = <String, StableTx>{}; // insertion order kept; a repeated id replaces its row
    final metas = <String, StableMeta>{};
    for (final line in await f.readAsLines()) {
      if (line.trim().isEmpty) continue;
      final Map<String, Object?>? j;
      try {
        final d = jsonDecode(line);
        j = d is Map<String, Object?> ? d : null;
      } catch (_) {
        continue; // torn or corrupt line: skipped, the file heals on the next compaction
      }
      if (j == null) continue;
      final kind = j['kind'];
      try {
        if (kind == 'tx') {
          final tx = StableTx.fromJson(j);
          byId[tx.id] = tx;
        } else if (kind == 'meta') {
          final m = StableMeta.fromJson(j);
          metas[m.key] = m;
        }
      } catch (_) {
        continue; // a row with a missing field is not a reason to lose the rest
      }    }
    return (byId.values.toList(), metas);
  }

  /// Over the cap: rewrite through a temp file + rename (atomic, like the secret store), keeping the last line per
  /// id and the last row per meta key. Under the cap this does nothing.
  Future<void> _compact(File f) async {
    final lines = await f.readAsLines();
    if (lines.length <= maxLines) return;
    final (txs, metas) = await _read();
    final tmp = File('${f.path}.tmp');
    if (await tmp.exists()) await tmp.delete();
    final buf = StringBuffer();
    for (final t in txs) {
      buf.writeln(jsonEncode(t.toJson()));
    }
    for (final m in metas.values) {
      buf.writeln(jsonEncode(m.toJson()));
    }
    await tmp.writeAsString(buf.toString(), flush: true);
    await tmp.rename(f.path);
  }
}
