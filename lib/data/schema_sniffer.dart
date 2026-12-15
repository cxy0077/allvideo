/// 响应结构自动映射器。
///
/// 不同源的搜索接口返回长得完全不一样，但「媒体条目列表」这件事在 JSON 里
/// 有相当强的统计特征：它是一个数组，元素是对象，对象里有一个像 URL 的字符串、
/// 一个像标题的短字符串、经常还有一个像封面的 URL。
///
/// 这里的做法是：先在整棵响应树里把「最像条目列表」的数组找出来，再对每个元素
/// 按「键名启发式 + 值形态启发式」分配角色（标题/ID/封面/分组/播放地址）。
/// 猜错了可以在源配置里用 overrides 手动纠正。
///
/// 全程不针对任何具体站点写死字段名，只认通用的命名习惯和值形态。
library;

import '../core/json_path.dart';
import '../models/api_source.dart';

class SchemaSniffer {
  /// 多线路分隔符。苹果CMS（maccms）标准：`vod_play_from`（线路名）和
  /// `vod_play_url`（播放数据）的线路组之间都用 `$$$` 分隔，按位对应。
  /// 抽成常量是因为 `cms.dart` 也要按它拆组，两边口径必须完全一致。
  static const String lineSeparator = r'$$$';

  // 键名启发式。只认跨产品通用的命名习惯，不认某家私有的。
  static final _titleKeys = RegExp(r'(name|title|nm|bt|subject|heading)', caseSensitive: false);
  static final _idKeys = RegExp(r'(^|[_\-.])(id|code|key|no)([_\-.]|$)', caseSensitive: false);
  static final _posterKeys = RegExp(r'(pic|img|image|poster|cover|thumb|logo|photo)', caseSensitive: false);
  static final _groupKeys = RegExp(r'(type|class|cate|categ|group|channel|tag)', caseSensitive: false);
  static final _playKeys = RegExp(r'(play|url|video|source|line|stream|addr|path)', caseSensitive: false);

  /// 在整棵 JSON 树里找「最像媒体条目列表」的数组。没有就返回空列表。
  static List<Map<String, dynamic>> findItems(Object? root) {
    final candidates = <_Candidate>[];
    void walk(Object? node, int depth) {
      if (depth > 12) return;
      if (node is List) {
        if (node.isNotEmpty) candidates.add(_Candidate(node, depth));
        for (final e in node) {
          walk(e, depth + 1);
        }
      } else if (node is Map) {
        for (final v in node.values) {
          walk(v, depth + 1);
        }
      }
    }

    walk(root, 0);

    List<Map<String, dynamic>>? best;
    var bestScore = 0;
    for (final c in candidates) {
      final maps = c.list.whereType<Map>().toList();
      if (maps.isEmpty) continue;
      // 数组里大部分元素得是对象，否则不算条目列表
      if (maps.length * 2 < c.list.length) continue;

      var score = 0;
      var anyTitle = false;
      for (final m in maps.take(10)) {
        final mm = _asStringKeyed(m);
        if (!anyTitle && _hasTitleish(mm)) anyTitle = true;
        score += _itemScore(mm);
      }
      // 硬门槛：连一个像标题的字符串都没有的数组（比如内层的
      // MediaSources: [{Path: url}]）不可能是条目列表，直接排除。
      // 放宽到一层嵌套：有些接口把标题放在 info.cn 这种子对象里，
      // 靠 overrides 才能取到，但列表本身仍然应该被认出来。
      if (!anyTitle) continue;

      // 条目多一点更可信，但 clamp 住，别让一个几千条的纯 ID 数组赢过真条目
      score += maps.length.clamp(0, 50);
      // 搜索结果数组通常比内嵌的播放地址数组浅，浅的加分
      score += (8 - c.depth).clamp(0, 8);

      if (score > bestScore) {
        bestScore = score;
        best = maps.map(_asStringKeyed).toList();
      }
    }

    return best ?? const [];
  }

  /// 条目里有没有「像标题」的字符串。顶层没有就看一层嵌套。
  static bool _hasTitleish(Map<String, dynamic> item) {
    if (_firstTitleishValue(item) != null) return true;
    for (final v in item.values) {
      if (v is Map && _firstTitleishValue(_asStringKeyed(v)) != null) return true;
    }
    return false;
  }

  static String? _firstTitleishValue(Map<String, dynamic> item) {
    for (final e in item.entries) {
      final v = e.value;
      if (v is! String) continue;
      // 分组/封面/播放这几类键的值即使「像标题」也不能当标题，
      // 否则 type_name=科幻 会把 vod_name 挤掉
      if (_groupKeys.hasMatch(e.key) || _posterKeys.hasMatch(e.key) || _playKeys.hasMatch(e.key)) {
        continue;
      }
      if (_isTitleish(v)) return v.trim();
    }
    return null;
  }

  /// 详情接口常常返回单个对象而不是列表，这里两种都兜住：
  /// 根对象自己够格就直接用它，否则退回 findItems 的第一个。
  static Map<String, dynamic>? firstItemLike(Object? root) {
    if (root is Map) {
      final m = _asStringKeyed(root);
      if (_itemScore(m) >= 4) return m;
    }
    final list = findItems(root);
    if (list.isNotEmpty) return list.first;
    return null;
  }

  static Map<String, dynamic> _asStringKeyed(Map m) =>
      m.map((k, v) => MapEntry(k.toString(), v));
  static int _itemScore(Map<String, dynamic> item) {
    var score = 0;
    var hasTitle = false;
    var hasUrl = false;
    var hasPlay = false;

    for (final e in item.entries) {
      final v = e.value;
      if (v is String) {
        if (looksLikeUrl(v)) {
          hasUrl = true;
          if (_playKeys.hasMatch(e.key) || looksLikePlayBlob(v)) hasPlay = true;
          if (_posterKeys.hasMatch(e.key)) score += 1;
        } else if (_isTitleish(v)) {
          hasTitle = true;
        }
      } else if (v is List && v.any((x) => x is String && looksLikeUrl(x))) {
        hasUrl = true;
        hasPlay = true;
      }
    }

    if (hasTitle) score += 3;
    if (hasUrl) score += 2;
    if (hasPlay) score += 3;
    if (item.length >= 2) score += 1;
    return score;
  }

  static bool _isTitleish(String s) {
    final t = s.trim();
    if (t.length < 2 || t.length > 80) return false;
    if (looksLikeUrl(t)) return false;
    if (RegExp(r'^[\d.\-]+$').hasMatch(t)) return false; // 纯数字不像标题
    return true;
  }

  /// 键名像标题，且不属于分组/封面/播放这几类。
  /// `type_name` 同时含 type 和 name，必须排除，否则标题会变成「科幻」。
  static bool _looksLikeTitleKey(String k) =>
      _titleKeys.hasMatch(k) &&
      !_groupKeys.hasMatch(k) &&
      !_posterKeys.hasMatch(k) &&
      !_playKeys.hasMatch(k);

  /// 把一个条目对象映射成统一模型。映射不出来（连标题都没有）返回 null。
  static UnifiedMedia? toUnified(Map<String, dynamic> item, {ApiSourceConfig? config, int? index}) {
    final ov = config?.overrides ?? const {};

    final title = _readString(item, ov['title'], (k, v) => _isTitleish(v) && _looksLikeTitleKey(k)) ??
        _firstTitleishValue(item);
    if (title == null) return null;

    final id = _readString(item, ov['id'], (k, v) => _idKeys.hasMatch(k)) ??
        (index != null ? 'idx-$index' : title);

    final poster = _readString(item, ov['poster'], (k, v) => _posterKeys.hasMatch(k) && looksLikeUrl(v)) ??
        _firstUrlMatching(item, _posterKeys);

    final group = _readString(item, ov['group'], (k, v) => _groupKeys.hasMatch(k) && v.trim().length <= 30);

    var plays = parsePlays(_readRaw(item, ov['plays'], (k) => _playKeys.hasMatch(k)));

    // 第一个 play 键字段不一定是地址本体 —— 苹果CMS 的 vod_play_from 是
    // 线路名（"wjm3u8"），解析不出任何 plays。把所有 play 样子的字段挨个试一遍。
    if (plays.isEmpty) {
      for (final e in item.entries) {
        if (!_playKeys.hasMatch(e.key)) continue;
        plays = parsePlays(e.value);
        if (plays.isNotEmpty) break;
      }
    }

    // 还是空：任何「值里带一堆 URL」的字段都当成播放地址，
    // 但跳过封面类键 —— 否则 CMS 响应会按字段顺序把 vod_pic 当成播放地址。
    if (plays.isEmpty) {
      for (final e in item.entries) {
        if (_posterKeys.hasMatch(e.key)) continue;
        plays = parsePlays(e.value);
        if (plays.isNotEmpty) break;
      }
    }

    return UnifiedMedia(
      id: id,
      title: title,
      poster: poster,
      group: group,
      plays: plays,
    );
  }

  /// 把各种形态的「播放地址」值统一拆成 [PlayEntry] 列表。
  ///
  /// 认的形态：
  /// - 单个 URL 字符串
  /// - `标签$url#标签$url` 这种用 `#` 分隔、`$` 切标签和地址的串
  /// - URL 字符串数组
  /// - 对象数组（对象里再猜 label / url）
  /// - 嵌套的 Map / List
  static List<PlayEntry> parsePlays(Object? v) {
    if (v == null) return const [];

    if (v is String) {
      final s = v.trim();
      if (s.isEmpty) return const [];

      if (looksLikeUrl(s) && !s.contains('#') && !s.contains(r'$')) {
        return [PlayEntry(label: '播放', url: s)];
      }

      // `第01集$http://a#第02集$http://b`
      if (s.contains('#') || s.contains(r'$')) {
        // 苹果CMS 标准的多线路形态：`第01集$u1#第02集$u2$$$第01集$u3`。
        // 必须先把 '$$$' 组拆开再逐组解析，否则 '$$$第01集$u3' 会粘在 u2 的
        // 尾巴上，产出一条必然打不开的坏地址。
        // 组间取舍与下面的 '|' 一致：谁解析出的有效地址多算谁，
        // 并列时取靠前的那一组（通常是站点的主线路）。
        if (s.contains(lineSeparator)) {
          var best = const <PlayEntry>[];
          for (final g in s.split(lineSeparator)) {
            final entries = _parseHashGroup(g);
            if (entries.length > best.length) best = entries;
          }
          if (best.isNotEmpty) return best;
        }

        // 另一派站点用 '|' 分组：`线路1内容|线路2内容`。同样必须先拆组，
        // 否则 '|' 会粘在前一组最后一条 URL 的尾巴上。
        if (s.contains('|')) {
          var best = const <PlayEntry>[];
          for (final g in s.split('|')) {
            final entries = _parseHashGroup(g);
            if (entries.length > best.length) best = entries;
          }
          if (best.isNotEmpty) return best;
        }
        final out = _parseHashGroup(s);
        if (out.isNotEmpty) return out;
      }

      if (looksLikeUrl(s)) return [PlayEntry(label: '播放', url: _cutLineSep(s))];
      return const [];
    }

    if (v is List) {
      final out = <PlayEntry>[];
      for (var i = 0; i < v.length; i++) {
        final e = v[i];
        if (e is String && looksLikeUrl(e)) {
          out.add(PlayEntry(label: '播放 ${i + 1}', url: _cutLineSep(e)));
        } else if (e is Map) {
          final m = _asStringKeyed(e);
          final url = _firstUrlMatching(m, _playKeys) ?? _firstUrlValue(m);
          final label = _readString(m, null, (k, val) => _titleKeys.hasMatch(k) && _isTitleish(val)) ??
              '播放 ${out.length + 1}';
          if (url != null) out.add(PlayEntry(label: label, url: _cutLineSep(url)));
        }
      }
      return out;
    }

    if (v is Map) {
      return parsePlays(v.values.firstWhere(
        (x) => parsePlays(x).isNotEmpty,
        orElse: () => null,
      ));
    }

    return const [];
  }

  /// 解析一段用 `#` 分隔的播放串（可含 `标签$地址`）。
  /// 从 [parsePlays] 的字符串分支拆出来，让 `线路1$$$线路2` /
  /// `线路1|线路2` 这两种多线路形态都能先按组拆开再逐组解析。
  static List<PlayEntry> _parseHashGroup(String s) {
    final out = <PlayEntry>[];
    for (final part in s.split('#')) {
      final p = part.trim();
      if (p.isEmpty) continue;
      final dollar = p.indexOf(r'$');
      if (dollar >= 0) {
        final label = p.substring(0, dollar).trim();
        final url = _cutLineSep(p.substring(dollar + 1).trim());
        if (looksLikeUrl(url)) {
          out.add(PlayEntry(label: label.isEmpty ? '播放 ${out.length + 1}' : label, url: url));
        }
      } else if (looksLikeUrl(p)) {
        out.add(PlayEntry(label: '播放 ${out.length + 1}', url: _cutLineSep(p)));
      }
    }
    return out;
  }

  /// 把地址尾巴上残留的线路分隔符（`$$$`）截掉。
  ///
  /// 双保险：正常路径已经先按 [lineSeparator] 拆过组，走到这里的串一般不含
  /// 它；但只要有「整串直接进来」或「先按 '|' 拆」的调用路径漏了一条，
  /// 产出的 URL 就会带着 `$$$第02集$...` —— 播放器拿到的必然是一个 404 地址，
  /// 而且用户看不出哪里错了。所以在每一个产出 URL 的地方统一过一遍。
  static String _cutLineSep(String url) {
    final i = url.indexOf(lineSeparator);
    return i < 0 ? url : url.substring(0, i).trim();
  }

  // ------------------------------------------------------------ 小工具

  static bool looksLikeUrl(String s) {
    final t = s.trim();
    return t.startsWith('http://') || t.startsWith('https://') || t.startsWith('//');
  }

  /// 像「一堆播放地址揉在一个字符串里」的形态。
  static bool looksLikePlayBlob(String s) {
    if (s.contains('#') && s.contains(r'$')) return true;
    if (s.contains('.m3u8') || s.contains('.mp4')) return true;
    return false;
  }

  static String? _readString(
    Map<String, dynamic> item,
    String? overridePath,
    bool Function(String key, String value) keyMatcher,
  ) {
    if (overridePath != null && overridePath.isNotEmpty) {
      final v = resolvePath(item, overridePath);
      if (v is String && v.trim().isNotEmpty) return v.trim();
      if (v != null) return v.toString();
    }
    for (final e in item.entries) {
      final v = e.value;
      if (v is String && v.trim().isNotEmpty && keyMatcher(e.key, v)) return v.trim();
    }
    return null;
  }

  static Object? _readRaw(
    Map<String, dynamic> item,
    String? overridePath,
    bool Function(String key) keyMatcher,
  ) {
    if (overridePath != null && overridePath.isNotEmpty) return resolvePath(item, overridePath);
    for (final e in item.entries) {
      if (keyMatcher(e.key)) return e.value;
    }
    return null;
  }

  static String? _firstUrlMatching(Map<String, dynamic> item, RegExp keyRe) {
    for (final e in item.entries) {
      final v = e.value;
      if (v is String && looksLikeUrl(v) && keyRe.hasMatch(e.key)) return v;
    }
    return null;
  }

  static String? _firstUrlValue(Map<String, dynamic> item) {
    for (final v in item.values) {
      if (v is String && looksLikeUrl(v)) return v;
    }
    return null;
  }
}

class _Candidate {
  const _Candidate(this.list, this.depth);
  final List<dynamic> list;
  final int depth;
}
