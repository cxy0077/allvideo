import 'dart:convert';

import 'package:sqflite/sqflite.dart';

/// 一个源的健康度快照:最近一段时间的搜索成功率 / 平均延迟。
class SourceHealth {
  const SourceHealth({
    required this.ok,
    required this.fail,
    required this.avgMs,
    required this.lastAt,
  });

  final int ok;
  final int fail;
  final int avgMs;

  /// 最后一次记录的时间戳(毫秒)。
  final int lastAt;

  double get okRate => (ok + fail) == 0 ? 0 : ok / (ok + fail);

  /// 一行人话,源管理展示用。
  String get label {
    final total = ok + fail;
    if (total == 0) return '还没用过';
    final pct = (okRate * 100).round();
    final sec = (avgMs / 1000).toStringAsFixed(1);
    if (fail == 0) return '近 $total 次全成功 · 平均 ${sec}s';
    if (ok == 0) return '近 $total 次全失败';
    return '近 $total 次:成功 $pct% · 平均 ${sec}s';
  }
}

/// 源健康度仓:每次聚合搜索顺手记一笔(kv `source_health:<id>` 一条 JSON),
/// 换源候选排序 / 源管理展示消费 —— 慢源放后面、常挂的源一眼可见。
///
/// 存 kv 而不是新表:数据形状简单、每源一条,免一次 schema 迁移。
/// 滚动窗口:总量超过 30 次就把 ok/fail 整体减半,老历史自然衰减。
///
/// 不接数据库也能跑(所有方法静默 no-op)—— 测试环境不挂库不受影响。
class SourceHealthStore {
  SourceHealthStore._();
  static final SourceHealthStore instance = SourceHealthStore._();

  Future<Database>? _db;

  /// 由 main() 接上数据库;不接则全部 no-op。
  void attach(Future<Database> db) => _db = db;

  Future<void> record(String sourceId, {required bool ok, required int elapsedMs}) async {
    final dbF = _db;
    if (dbF == null) return;
    try {
      final db = await dbF;
      final key = 'source_health:$sourceId';
      final rows = await db.query('kv', where: 'k = ?', whereArgs: [key], limit: 1);
      var h = const SourceHealth(ok: 0, fail: 0, avgMs: 0, lastAt: 0);
      if (rows.isNotEmpty) h = _decode(rows.first['v'] as String?) ?? h;

      final next = merge(h, ok: ok, elapsedMs: elapsedMs);
      await db.insert(
        'kv',
        {
          'k': key,
          'v': jsonEncode({
            'ok': next.ok,
            'fail': next.fail,
            'avg': next.avgMs,
            'at': next.lastAt,
          }),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (_) {
      // 统计是锦上添花,任何失败都不该影响搜索主流程
    }
  }

  /// 把一次搜索结果并进旧快照(30 次后整体减半衰减 + 均值滚动)。
  /// 单独抽成纯函数:DB 只是 IO,衰减/均值这层逻辑值得被测试盯死。
  static SourceHealth merge(SourceHealth prev, {required bool ok, required int elapsedMs}) {
    var okN = prev.ok;
    var failN = prev.fail;
    if (okN + failN >= 30) {
      okN >>= 1;
      failN >>= 1;
    }
    final total = okN + failN;
    final avg = total == 0
        ? elapsedMs
        : ((prev.avgMs * total + elapsedMs) / (total + 1)).round();
    return SourceHealth(
      ok: okN + (ok ? 1 : 0),
      fail: failN + (ok ? 0 : 1),
      avgMs: avg,
      lastAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 全量读取(kv 里 source_health: 前缀的条目)。
  Future<Map<String, SourceHealth>> loadAll() async {
    final dbF = _db;
    if (dbF == null) return const {};
    try {
      final db = await dbF;
      final rows = await db.query('kv', where: 'k LIKE ?', whereArgs: ['source_health:%']);
      final out = <String, SourceHealth>{};
      for (final r in rows) {
        final k = r['k'] as String;
        final h = _decode(r['v'] as String?);
        if (h != null) out[k.substring('source_health:'.length)] = h;
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  static SourceHealth? _decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final m = jsonDecode(raw);
      if (m is Map) {
        return SourceHealth(
          ok: (m['ok'] as num?)?.toInt() ?? 0,
          fail: (m['fail'] as num?)?.toInt() ?? 0,
          avgMs: (m['avg'] as num?)?.toInt() ?? 0,
          lastAt: (m['at'] as num?)?.toInt() ?? 0,
        );
      }
    } catch (_) {}
    return null;
  }
}
