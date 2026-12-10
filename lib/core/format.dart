/// 纯格式化工具，不引入 intl，避免和 Flutter SDK 的版本约束打架。
library;

/// `HH:MM:SS` 或 `MM:SS`。时长未知（<= 0）时返回 `--:--`。
String formatDuration(Duration d) {
  if (d <= Duration.zero) return '--:--';
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

/// 毫秒时间戳 -> 「3 分钟前」这类相对描述。null / 0 视为从未播放。
String formatRelative(int? epochMs) {
  if (epochMs == null || epochMs == 0) return '从未播放';
  final diff = DateTime.now().millisecondsSinceEpoch - epochMs;
  if (diff < 0) return '刚刚';
  final m = diff ~/ 60000;
  if (m < 1) return '刚刚';
  if (m < 60) return '$m 分钟前';
  final h = m ~/ 60;
  if (h < 24) return '$h 小时前';
  final d = h ~/ 24;
  if (d < 30) return '$d 天前';
  final mo = d ~/ 30;
  if (mo < 12) return '$mo 个月前';
  return '${mo ~/ 12} 年前';
}

/// 0.0~1.0 的观看进度 -> 「看到 45%」。
String formatProgress(int progressMs, int durationMs) {
  if (durationMs <= 0) return '未看完';
  final pct = (progressMs / durationMs * 100).clamp(0, 100).round();
  if (pct >= 97) return '已看完';
  if (pct <= 0) return '未开始';
  return '看到 $pct%';
}

/// 找到第一个不在双引号里的逗号。
///
/// M3U 的 `#EXTINF:` 行里，逗号左边是属性、右边是标题，但属性值本身可能带逗号
/// （`group-title="A,B"`），标题里也常带逗号。直接 `split(',')` 或 `lastIndexOf(',')`
/// 都会把标题切碎，所以得手动扫一遍引号状态。
///
/// 返回 -1 表示整行没有分隔逗号。
int indexOfUnquotedComma(String s) {
  var inQuote = false;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == '"') {
      inQuote = !inQuote;
    } else if (c == ',' && !inQuote) {
      return i;
    }
  }
  return -1;
}

/// 文件名 -> 展示用标题。去掉扩展名，把分隔符换成空格。
String prettyTitle(String raw) {
  var t = raw;

  // 顺序很重要：必须先砍掉目录再找扩展名的点。
  // 反过来的话 dot 是在完整路径上算的索引，拿它去 substring 一个已经变短的
  // 字符串会直接 RangeError —— '/videos/a.b.mp4' 就能触发。
  final slash = t.lastIndexOf('/');
  final back = t.lastIndexOf('\\');
  final lastSep = slash > back ? slash : back;
  if (lastSep >= 0) t = t.substring(lastSep + 1);

  final dot = t.lastIndexOf('.');
  if (dot > 0) t = t.substring(0, dot);

  return t.replaceAll(RegExp(r'[._]+'), ' ').trim();
}
