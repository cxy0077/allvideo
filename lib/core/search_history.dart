/// 搜索历史的纯逻辑:去重、置顶、限量。
/// 存储(kv 里一个 JSON 数组)在 Repository,这里只算不存,方便单测。
library;

/// 把 [query] 合并进历史列表:
/// - 去掉首尾空白,空串原样返回历史;
/// - 与已有记录按「小写去空白」判重,命中则把旧记录挪到最前(保留旧记录的原文);
/// - 未命中则插到最前;
/// - 超过 [cap] 条从尾部截断。
List<String> mergeSearchHistory(List<String> existing, String query, {int cap = 20}) {
  final q = query.trim();
  if (q.isEmpty) return List.of(existing);

  String norm(String s) => s.trim().toLowerCase();
  final out = <String>[q];
  for (final e in existing) {
    if (norm(e) == norm(q)) {
      // 旧记录原文挪到最前(用户当时输入的大小写/空格保持原样)
      out[0] = e;
      continue;
    }
    out.add(e);
  }
  return out.length > cap ? out.sublist(0, cap) : out;
}

/// 从历史里删掉一条(按原文精确匹配)。
/// 名字带 Entry 后缀,避免和 Repository.removeSearchHistory 方法同名
/// —— 同类里方法名会遮蔽顶层函数,同名会写成无限递归。
List<String> removeSearchHistoryEntry(List<String> existing, String query) =>
    existing.where((e) => e != query).toList();
