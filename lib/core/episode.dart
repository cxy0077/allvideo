/// 剧集名解析：把「流浪地球 第03集」「xxx S01E05」「xxx E12」这类标题
/// 拆成 剧名 + 季 + 集，供媒体库按剧分组、组内排序、跨集连播使用。
///
/// 只认通用写法，不认任何站点私有的编号规则；解析不出来就返回 null，
/// 调用方把整条标题当剧名平铺，不会丢条目。
library;

class EpisodeInfo {
  const EpisodeInfo({
    required this.seriesName,
    required this.raw,
    this.season,
    this.episode,
  });

  final String seriesName;
  final int? season;
  final int? episode;
  final String raw;

  bool get isEpisode => episode != null;
}

/// 第3集 / 第三集 / 第３集 / 第3话 / 第3期
final _cnEp = RegExp(r'第\s*([0-9０-９]+|[一二三四五六七八九十百零两]+)\s*[集话話期回]');

/// S01E05 / s1e5
final _sxEy = RegExp(r'[Ss](\d{1,2})\s*[Ee](\d{1,3})');

/// 行首或分隔符后的 E12 / EP12 / ep12
final _eOnly = RegExp(r'(?:^|[\s._\-])[Ee][Pp]?(\d{1,3})(?=[\s._\-]|$)');

EpisodeInfo? parseEpisode(String title) {
  // S01E05 信息最全，优先
  var m = _sxEy.firstMatch(title);
  if (m != null) {
    return EpisodeInfo(
      seriesName: _seriesName(title, m.start, m.end),
      season: int.tryParse(m.group(1)!),
      episode: int.tryParse(m.group(2)!),
      raw: title,
    );
  }

  m = _cnEp.firstMatch(title);
  if (m != null) {
    final ep = _parseNumber(m.group(1)!);
    if (ep != null) {
      return EpisodeInfo(
        seriesName: _seriesName(title, m.start, m.end),
        episode: ep,
        raw: title,
      );
    }
  }

  m = _eOnly.firstMatch(title);
  if (m != null) {
    final ep = int.tryParse(m.group(1)!);
    if (ep != null) {
      return EpisodeInfo(
        seriesName: _seriesName(title, m.start, m.end),
        episode: ep,
        raw: title,
      );
    }
  }

  return null;
}

/// 去掉集数 token，把剩下的部分归一成剧名。
/// 全去掉之后为空就退回原标题，保证不丢条目。
String _seriesName(String title, int start, int end) {
  final s = '${title.substring(0, start)} ${title.substring(end)}'
      .replaceAll(RegExp(r'[\s._\-]+'), ' ')
      .trim();
  return s.isEmpty ? title : s;
}

int? _parseNumber(String s) {
  // 全角数字先转半角
  final ascii = s.replaceAllMapped(
    RegExp('[０-９]'),
    (m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFF10 + 0x30),
  );
  final d = int.tryParse(ascii);
  if (d != null) return d;
  return _cnToInt(s);
}

/// 中文数字 -> 整数。覆盖到「九百九十九」足够剧集用了。
int? _cnToInt(String s) {
  const digits = {'零': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
  if (s.isEmpty) return null;

  var section = 0;
  var num = 0;
  for (final ch in s.split('')) {
    if (digits.containsKey(ch)) {
      num = digits[ch]!;
    } else if (ch == '十') {
      section += (num == 0 ? 1 : num) * 10;
      num = 0;
    } else if (ch == '百') {
      section += (num == 0 ? 1 : num) * 100;
      num = 0;
    } else {
      return null;
    }
  }
  final total = section + num;
  if (total == 0 && !digits.containsKey(s)) return null;
  return total;
}
