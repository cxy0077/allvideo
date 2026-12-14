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

/// 第二季 / 第2季。中文季号必须单独认，否则「庆余年 第二季第3集」会把
/// 「第二季」粘进剧名，和「庆余年 S02E03」分成两个组。
final _seasonCn = RegExp(r'第\s*([0-9０-９]+|[一二三四五六七八九十]+)\s*季');

/// S01E05 / s1e5。前后都要有边界：否则 'XS01E05X' 这种型号串会被 confidently
/// 错 parse。Dart 的正则不用 lookbehind，用「开头或分隔符」吃掉前边界。
final _sxEy = RegExp(r'(?:^|[\s._\-])([Ss](\d{1,2})\s*[Ee](\d{1,3}))(?![0-9])');

/// 行首或分隔符后的 E12 / EP12 / ep12
final _eOnly = RegExp(r'(?:^|[\s._\-])[Ee][Pp]?(\d{1,3})(?=[\s._\-]|$)');

/// 发行标签和字幕组前缀。不剥掉的话「庆余年 第1集 1080p」和
/// 「庆余年 第2集 720p」会算成两部剧。
final _releaseTags = RegExp(
  r'\[[^\]]*\]|(1080[pP]|720[pP]|2160[pP]|4[KK]|WEB[-_]?DL|HDTV|x26[45]|HEVC|AAC|DTS|BluRay|BDRip|HDR)',
);

EpisodeInfo? parseEpisode(String title) {
  int? season;
  var working = title;

  // 先把中文季号摘出来记着，并从工作串里抹掉，免得粘进剧名
  final sm = _seasonCn.firstMatch(title);
  if (sm != null) {
    season = _parseNumber(sm.group(1)!);
    working = title.replaceRange(sm.start, sm.end, ' ');
  }

  // S01E05 信息最全，优先
  var m = _sxEy.firstMatch(working);
  if (m != null) {
    final inner = m.group(1)!;
    // 捕获组前面可能还有一个分隔符字符，算回内部串的真实起止位置
    final s = m.start + (m.group(0)!.length - inner.length);
    final e = s + inner.length;
    return EpisodeInfo(
      seriesName: _seriesName(working, s, e),
      season: season ?? int.tryParse(m.group(2)!),
      episode: int.tryParse(m.group(3)!),
      raw: title,
    );
  }

  m = _cnEp.firstMatch(working);
  if (m != null) {
    final ep = _parseNumber(m.group(1)!);
    if (ep != null) {
      return EpisodeInfo(
        seriesName: _seriesName(working, m.start, m.end),
        season: season,
        episode: ep,
        raw: title,
      );
    }
  }

  m = _eOnly.firstMatch(working);
  if (m != null) {
    final ep = int.tryParse(m.group(1)!);
    if (ep != null) {
      return EpisodeInfo(
        seriesName: _seriesName(working, m.start, m.end),
        season: season,
        episode: ep,
        raw: title,
      );
    }
  }

  return null;
}

/// 剧名取集数 token「前面」的那段 —— 后面通常跟着画质/发行标签。
/// 前面为空（集数在开头）才退回后面那段。最后剥掉发行标签和字幕组前缀。
String _seriesName(String title, int start, int end) {
  final before = title.substring(0, start).trim();
  final base = before.isNotEmpty ? before : title.substring(end);
  final s = base
      .replaceAll(_releaseTags, ' ')
      .replaceAll(RegExp(r'[\s._\-]+'), ' ')
      .trim();
  return s.isEmpty ? title : s;
}

/// 键归一化要抹掉的空白与标点。比 _seriesName 里那组更宽：跨源比较时
/// 「庆余年: 第一季」「庆余年（第一季）」「庆余年」应该是同一个键。
final _keyPunct = RegExp(
  r'''[\s._\-·•:：,，、!！?？~～()（）\[\]【】<>《》'"“”\/\|+*#@$%^&={}]+''',
);

/// 把标题归一化成「跨源分组 / 匹配键」：剥掉集数、季号、发行标签、
/// 大小写、空白与标点，只留剧名本体。聚合搜索用它把不同源里的同一部剧
/// 并进一组，播放页换源用它到其他源反查同一部剧。纯本地字符串计算。
///
/// 已知局限（有意不做）：繁简、中英译名、跨站别名会得到不同的键 ——
/// 匹配不上就不硬凑，用户在候选列表里手选，不引入模糊匹配或网络元数据。
String normalizeSeriesKey(String title) {
  final info = parseEpisode(title);
  final base = info != null ? info.seriesName : title;
  final s = base
      .replaceAll(_releaseTags, ' ')
      .replaceAll(_seasonCn, ' ')
      .toLowerCase()
      .replaceAll(_keyPunct, '');
  return s.isEmpty ? title.trim().toLowerCase() : s;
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
