/// 极简 JSON 路径解析器。
///
/// 只支持两种语法：`a.b.c`（取 Map 的键）和 `a.b[0].c`（取 List 的第 n 个）。
/// 够用了 —— 手动覆盖映射时填的都是条目内部的短路径，真正的「找数组」
/// 由 SchemaSniffer 自动完成，不需要路径表达式。
library;

Object? resolvePath(Object? root, String path) {
  final p = path.trim();
  if (p.isEmpty || p == r'$' || p == '.') return root;

  final tokens = _tokenize(p);
  if (tokens == null) return null; // 非法路径

  Object? cur = root;
  for (final token in tokens) {
    if (cur == null) return null;
    if (token.startsWith('[')) {
      final idx = int.tryParse(token.substring(1, token.length - 1));
      if (idx == null || cur is! List || idx < 0 || idx >= cur.length) return null;
      cur = cur[idx];
    } else {
      if (cur is! Map) return null;
      cur = cur[token];
    }
  }
  return cur;
}

/// 返回 null 表示路径非法（比如有没闭合的 `[`）。
List<String>? _tokenize(String path) {
  final out = <String>[];
  final buf = StringBuffer();

  void flush() {
    if (buf.isNotEmpty) {
      out.add(buf.toString());
      buf.clear();
    }
  }

  for (var i = 0; i < path.length; i++) {
    final c = path[i];
    if (c == '.') {
      flush();
    } else if (c == '[') {
      flush();
      final close = path.indexOf(']', i);
      if (close < 0) return null;
      out.add(path.substring(i, close + 1));
      i = close;
    } else {
      buf.write(c);
    }
  }
  flush();
  return out;
}
