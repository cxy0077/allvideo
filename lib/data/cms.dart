/// 苹果CMS（maccms v10）`provide/vod` 采集协议的数据层。
///
/// === 实测协议事实（2026-12 在大陆企业网对 4 个存活采集站实测） ===
/// - URL：`{base}?ac=videolist[&t=分类id][&h=小时窗口][&pg=页码]`，
///   base 即用户源的 `location`（形如 `https://xxx/api.php/provide/vod/`）。
/// - 响应顶层：`code`（1 = 成功）、`msg`、`page`（**数字或字符串，两种都出现过**）、
///   `pagecount`、`limit`（`'20'` 字符串）、`total`、`list[]`。
///   → 所有数字字段解析都必须同时兼容 string / int 两种类型。
/// - `list[]` 每条约 80 个字段，这里只强类型化用得到的那些：
///   `vod_id`(int)、`vod_name`(标题)、`type_id`(子分类 id，**各站不统一**)、
///   `type_id_1`(父分类 id，**四站一致**：1 电影 / 2 电视剧或连续剧 / 3 综艺 / 4 动漫)、
///   `type_name`(分类名)、`vod_pic`(海报)、`vod_remarks`(更新至第 N 集)、
///   `vod_year`、`vod_area`、`vod_hits`/`_day`/`_week`/`_month`(int，部分站全为 0)、
///   `vod_up`/`vod_down`(int)、`vod_score`(字符串如 `'7.0'`)、`vod_score_num`(int)、
///   `vod_douban_score`、`vod_time`(`'YYYY-MM-DD HH:MM:SS'`，默认按它倒序)、
///   `vod_play_from`(线路名，`'$$$'` 分隔，如 `'gsyun$$$gsm3u8'`)、
///   `vod_play_url`(播放数据 `集名$url#集名$url`，多线路组间同样用 `'$$$'` 分隔，
///   与 `vod_play_from` 按位对应)。
/// - 空分类返回 200 + `{code:1, total:0, list:[]}` —— 这是正常结果，不是错误。
/// - 【为什么不用 `t=1..4` 查分类】`t=` 是**精确匹配、不含子分类**，而内容全挂在
///   各站自编的子分类 id 上，直接查父分类 id 1-4 几乎必然返回空。
///   正确做法：拉 `ac=videolist` 的全站最近更新流，客户端按 `type_id_1` 过滤分组
///   （[Cms.filterByCategory]）。`h=24` 是最近 24 小时窗口（实测生效），
///   适合做「今日热播」。
/// - 【为什么热度榜要客户端排】服务端**不支持排序**（没有 `orderby` 参数，传了也无效），
///   所以只能本地按 `max(vod_hits_day, vod_hits)` 降序（[Cms.sortByHot]）；
///   整批全为 0（部分站根本不做点击统计）时退化成 `vod_time` 倒序 = 最近更新。
/// - `ac=list` 返回 `class[]` 分类树 `[{type_id,type_name}]`，但它的 `list[]` 是
///   轻量模式（没有 pic / plays）—— v1 用不到，不实现。
///
/// 红线与聚合层一致：只使用用户自己配置的 [Source]，不内置任何站点、不依赖后端。
library;

import 'dart:convert';
import 'dart:math';

import '../models/api_source.dart';
import '../models/models.dart';
import 'aggregator.dart';
import 'api_client.dart';
import 'schema_sniffer.dart';

/// 一条 CMS 影片条目（`list[]` 的一个元素）。
///
/// 全部字段都是**容错解析**的：某个字段类型不对、缺失、是空串，只会让那一个
/// 字段退成默认值/null，不会炸掉整页（一个采集站返回 80 个字段，
/// 实测里 `vod_year` 给 0、`vod_score` 给空串、`vod_time` 给非法串都出现过）。
class CmsItem {
  const CmsItem({
    required this.id,
    required this.name,
    this.typeId,
    this.typeId1,
    this.typeName,
    this.pic,
    this.remarks,
    this.year,
    this.area,
    this.hits = 0,
    this.hitsDay = 0,
    this.hitsWeek = 0,
    this.hitsMonth = 0,
    this.up = 0,
    this.down = 0,
    this.score,
    this.scoreNum = 0,
    this.doubanScore,
    this.time,
    this.playFrom = '',
    this.playUrl = '',
  });

  /// `vod_id`。CMS 内部主键；桥接进 [UnifiedMedia] 时会转成字符串。
  /// 解析不出来是 0（不影响展示，只影响后续按 id 拉详情）。
  final int id;

  /// `vod_name`，标题。空标题的条目在 [fromJson] 阶段就被丢掉。
  final String name;

  /// `type_id`，子分类 id。**各站自编，不能跨站比较**，只用于站内细分。
  final int? typeId;

  /// `type_id_1`，父分类 id。四个实测站完全一致（见 [Cms.catMovie] 等常量），
  /// 是 CMS 生态里唯一可靠的分类口径。
  final int? typeId1;

  /// `type_name`，站点给的分类名（如「科幻片」「国产剧」），展示用。
  final String? typeName;

  /// `vod_pic`，海报。多数采集站的图床不校验 Referer，可直接 Image.network。
  final String? pic;

  /// `vod_remarks`，如「更新至第36集」「HD」，卡片角标用。
  final String? remarks;

  /// `vod_year`。0 / 空 / 坏值统一存 null（部分站给 `"0"`）。
  final int? year;

  /// `vod_area`，地区（「大陆」「美国」…）。
  final String? area;

  /// `vod_hits` 总点击。**部分站四个 hits 字段全为 0**，见 [Cms.sortByHot]。
  final int hits;

  /// `vod_hits_day` 今日点击 —— 做「今日热播」最贴近的一项。
  final int hitsDay;

  final int hitsWeek;
  final int hitsMonth;

  /// `vod_up` / `vod_down`，顶 / 踩。
  final int up;
  final int down;

  /// `vod_score`，站点评分。0 / 空串在 CMS 里表示「暂无评分」，统一存 null，
  /// 免得 UI 把没人评过的片子显示成刺眼的 0.0 分。
  final double? score;

  /// `vod_score_num`，评分人数。
  final int scoreNum;

  /// `vod_douban_score`，豆瓣分（字符串给的，如 `'7.9'`）。同样 0 → null。
  final double? doubanScore;

  /// `vod_time`，站点更新时间。解析失败为 null（排序时垫底）。
  final DateTime? time;

  /// `vod_play_from` 原串：线路名，`'$$$'` 分隔。
  final String playFrom;

  /// `vod_play_url` 原串：播放数据，组间 `'$$$'` 分隔、组内 `集名$url#集名$url`。
  final String playUrl;

  /// 线路名列表（`vod_play_from` 按 `$$$` 拆）。
  ///
  /// **故意保留空串**：拆分结果要和 `vod_play_url` 的组按位对应，
  /// 中间某条线路名为空时把它剔掉会让后面的名字全部错位。
  /// 取展示名请用 [lineNameAt]，它对空名字有兜底。
  List<String> get lineNames {
    final raw = playFrom.trim();
    if (raw.isEmpty) return const [];
    return [for (final n in raw.split(SchemaSniffer.lineSeparator)) n.trim()];
  }

  /// 各条线路的选集列表（`vod_play_url` 按 `$$$` 拆组，逐组交给
  /// [SchemaSniffer.parsePlays]）。
  ///
  /// 解析不出任何有效地址的组（整组地址都坏了、或 `vod_play_url` 尾部多出来的
  /// `$$$` 造成的空组）会被丢掉 —— UI 不会看到空线路。丢掉时对应的线路名
  /// 也一起失效，所以取名请走 [lineNameAt]，它记着每组的原始下标。
  List<List<PlayEntry>> get lines => [for (final l in _splitLines()) l.plays];

  /// 第 [i] 条线路（= `lines[i]`）的展示名。
  ///
  /// `vod_play_from` 与 `vod_play_url` 的组数不齐（实测有站只给一组线路名，
  /// 也有站线路名整段为空）时兜底成「线路N」，越界也返回兜底名而不是抛。
  String lineNameAt(int i) {
    final split = _splitLines();
    if (i < 0 || i >= split.length) return '线路${i + 1}';
    final names = lineNames;
    final origin = split[i].origin;
    if (origin < names.length) {
      final n = names[origin];
      if (n.isNotEmpty) return n;
    }
    return '线路${i + 1}';
  }

  /// (原始组下标, 该组解析出的选集)。[lines] 与 [lineNameAt] 共用它，
  /// 这样丢掉空组之后线路名仍然对得上。
  List<({int origin, List<PlayEntry> plays})> _splitLines() {
    final out = <({int origin, List<PlayEntry> plays})>[];
    final raw = playUrl.trim();
    if (raw.isEmpty) return out;
    final groups = raw.split(SchemaSniffer.lineSeparator);
    for (var i = 0; i < groups.length; i++) {
      final plays = SchemaSniffer.parsePlays(groups[i]);
      // 解析不出有效地址的组直接丢掉：UI 不该看到一条点不开的「空线路」
      if (plays.isEmpty) continue;
      out.add((origin: i, plays: plays));
    }
    return out;
  }

  /// 从一个 `list[]` 元素构造。不是 Map、或连标题都没有（UI 无法展示）
  /// 时返回 null，由 [Cms.parsePage] 丢弃。
  static CmsItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = _asStr(raw['vod_name']);
    if (name == null) return null;
    return CmsItem(
      id: _asInt(raw['vod_id']) ?? 0,
      name: name,
      typeId: _asInt(raw['type_id']),
      typeId1: _asInt(raw['type_id_1']),
      typeName: _asStr(raw['type_name']),
      pic: _asStr(raw['vod_pic']),
      remarks: _asStr(raw['vod_remarks']),
      year: _asYear(raw['vod_year']),
      area: _asStr(raw['vod_area']),
      hits: _asInt(raw['vod_hits']) ?? 0,
      hitsDay: _asInt(raw['vod_hits_day']) ?? 0,
      hitsWeek: _asInt(raw['vod_hits_week']) ?? 0,
      hitsMonth: _asInt(raw['vod_hits_month']) ?? 0,
      up: _asInt(raw['vod_up']) ?? 0,
      down: _asInt(raw['vod_down']) ?? 0,
      score: _asRating(raw['vod_score']),
      scoreNum: _asInt(raw['vod_score_num']) ?? 0,
      doubanScore: _asRating(raw['vod_douban_score']),
      time: _asTime(raw['vod_time']),
      playFrom: _asStr(raw['vod_play_from']) ?? '',
      playUrl: _asStr(raw['vod_play_url']) ?? '',
    );
  }
}

/// 一页 `ac=videolist` 响应。
class CmsPage {
  const CmsPage({
    required this.page,
    required this.pageCount,
    required this.total,
    required this.list,
  });

  /// 当前页码（从 1 开始）。顶层给字符串也照常解析。
  final int page;

  /// 总页数。
  final int pageCount;

  /// 总条目数。
  final int total;

  final List<CmsItem> list;

  bool get isEmpty => list.isEmpty;

  /// 还有没有下一页。`pageCount` 解析失败退成 0 时这里恒为 false，
  /// UI 就停在「没有更多」，不会无限翻页。
  bool get hasMore => page < pageCount;
}

/// 采集协议的入口：分类常量 + URL 拼装 + 解析 + 客户端排序/过滤。
///
/// 全部是纯函数（除 [fetch]），不发网络的逻辑都能直接单测。
class Cms {
  Cms._();

  // ------------------------------------------------------------------ 分类

  /// 父分类 id（`type_id_1`）。四个实测站在这四个值上完全一致 ——
  /// 这是 CMS 生态里唯一跨站可靠的分类口径；子分类 `type_id` 各站自编，
  /// 同一个数字在不同站代表完全不同的内容，不能拿来跨站过滤。
  static const int catMovie = 1;
  static const int catTv = 2;
  static const int catVariety = 3;
  static const int catAnime = 4;

  /// 分类 id → 中文名。注意站点的 `type_name` 可能是「连续剧」「番剧」等别名，
  /// 展示时优先用 [CmsItem.typeName]，这里只作为 tab 文案。
  static const Map<int, String> categoryName = {
    catMovie: '电影',
    catTv: '电视剧',
    catVariety: '综艺',
    catAnime: '动漫',
  };

  /// UI 上的分类展示顺序（单独定死，不依赖 Map 的键序）。
  static const List<int> categoryOrder = [catMovie, catTv, catVariety, catAnime];

  /// 采集接口的路径特征。
  static const String _kPathMark = 'provide/vod';

  /// 这个源是不是苹果CMS 采集源。
  ///
  /// 订阅导入的源 `location` 就是 api 地址（`.../api.php/provide/vod/`），
  /// 但用户手填的源也可能把地址写在 `configJson` 的模板里，所以两处都看。
  /// 大小写无关（实测有站把路径写成 `Provide/Vod`）。
  static bool isCmsSource(Source s) {
    if (s.location.toLowerCase().contains(_kPathMark)) return true;
    final cfg = s.configJson;
    return cfg != null && cfg.toLowerCase().contains(_kPathMark);
  }

  // -------------------------------------------------------------------- URL

  /// 拼 `ac=videolist` 列表地址。`location` 为空返回 null（调用方当「源不可用」）。
  ///
  /// - [t] 子分类 id。**不要传 1-4**：`t=` 是精确匹配且不含子分类，
  ///   查父分类几乎必空（见文件顶部注释）。
  /// - [h] 小时窗口，`h=24` = 最近 24 小时更新，适合「今日热播」。
  /// - [pg] 页码，从 1 开始；第 1 页不拼参数（服务端默认就返回第 1 页）。
  static String? buildVideolistUrl(Source s, {int? t, int? h, int pg = 1}) {
    var base = s.location.trim();
    if (base.isEmpty) return null;
    // 尾部多余的 '?' / '&' 先吃掉，否则会拼出 '...vod/??ac=videolist'
    while (base.endsWith('?') || base.endsWith('&')) {
      base = base.substring(0, base.length - 1);
    }
    // base 已经带 query 的站（如 'api.php?s=/provide/vod&x=1'）要用 '&' 续接
    final sep = base.contains('?') ? '&' : '?';
    final q = StringBuffer('ac=videolist');
    if (t != null) q.write('&t=$t');
    if (h != null) q.write('&h=$h');
    if (pg > 1) q.write('&pg=$pg');
    return '$base$sep$q';
  }

  // ------------------------------------------------------------------- 解析

  /// 解析一页响应文本。坏 JSON / `code != 1` / 缺 `list` 都返回 null；
  /// `total=0, list=[]` 的空分类是**正常结果**，返回一个空的 [CmsPage]。
  ///
  /// 顶层数字字段一律走 [_asInt]：实测 `page` 有站给数字、有站给字符串，
  /// `limit` 恒为 `'20'` 字符串。
  static CmsPage? parsePage(String text) {
    Object? decoded;
    try {
      decoded = jsonDecode(_normalize(text));
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    // code=1 才是成功；站点出错时会给 code=0 + msg
    if (_asInt(decoded['code']) != 1) return null;
    final rawList = decoded['list'];
    if (rawList is! List) return null;

    final list = <CmsItem>[];
    for (final e in rawList) {
      // 单条兜底 try：某个字段的值把解析搞出了非预期异常（实测有站把
      // vod_time 写成 '0000-00-00 00:00:00'），也只丢这一条，不影响整页。
      try {
        final item = CmsItem.fromJson(e);
        if (item != null) list.add(item);
      } catch (_) {
        // 坏条目丢掉，UI 少一张卡片好过整页白屏
      }
    }
    return CmsPage(
      page: _asInt(decoded['page']) ?? 1,
      pageCount: _asInt(decoded['pagecount']) ?? 0,
      total: _asInt(decoded['total']) ?? list.length,
      list: list,
    );
  }

  /// 去掉 BOM / 首尾空白。有些采集站（尤其是套了 CDN 的）会在 JSON 前面
  /// 塞一个 UTF-8 BOM，直接 jsonDecode 必挂。
  static String _normalize(String raw) {
    var t = raw.trim();
    // U+FEFF（BOM）用码点判断而不是字面量：不可见字符写在源码里容易被
    // 编辑器/格式化工具吃掉，看起来「明明一样」却匹配不上。
    if (t.isNotEmpty && t.codeUnitAt(0) == 0xFEFF) t = t.substring(1).trim();
    return t;
  }

  // ------------------------------------------------------------ 排序 / 过滤

  /// 热度分：今日点击与总点击取大。
  ///
  /// 为什么不只看 `vod_hits_day`：有的站只统计总量、日点击恒为 0，
  /// 有的站反过来。取大值能让两种站都排得出一个有意义的序。
  static int hotScore(CmsItem item) => max(item.hitsDay, item.hits);

  /// 就地按热度降序排。
  ///
  /// **服务端不支持任何排序参数**（没有 `orderby`，实测传了也被忽略），
  /// 热度榜只能在客户端排。整批 `hotScore` 全为 0 时（部分站不做点击统计）
  /// 退化成 `vod_time` 倒序 —— 那就是一份「最近更新」榜单，总比乱序强；
  /// 没有时间戳的条目垫底。
  static void sortByHot(List<CmsItem> list) {
    final anyHot = list.any((e) => hotScore(e) > 0);
    if (anyHot) {
      list.sort((a, b) {
        final c = hotScore(b).compareTo(hotScore(a));
        return c != 0 ? c : _byTimeDesc(a, b);
      });
    } else {
      list.sort(_byTimeDesc);
    }
  }

  /// 时间倒序，null 垫底。
  static int _byTimeDesc(CmsItem a, CmsItem b) {
    final ta = a.time;
    final tb = b.time;
    if (ta == null && tb == null) return 0;
    if (ta == null) return 1;
    if (tb == null) return -1;
    return tb.compareTo(ta);
  }

  /// 按父分类 id（`type_id_1`，见 [catMovie] 等常量）过滤。
  ///
  /// 这就是「不用 `t=1..4` 查询」的替代方案：拉全站最近更新流，
  /// 在本地按四站一致的父分类切分。
  static List<CmsItem> filterByCategory(List<CmsItem> list, int typeId1) =>
      list.where((e) => e.typeId1 == typeId1).toList();

  // ------------------------------------------------------------------- 拉取

  /// 拉一页列表。HTTP 走 [ApiClient.fetchRaw]（不重复造轮子：UA、超时、
  /// 重定向、接口调试日志都在那层）；请求失败或响应解析不出来都返回 null，
  /// **不抛异常** —— 一个采集站挂了不该把整个分类页带崩。
  static Future<CmsPage?> fetch(Source s, {int? t, int? h, int pg = 1}) async {
    final url = buildVideolistUrl(s, t: t, h: h, pg: pg);
    if (url == null) return null;
    final text = await ApiClient.fetchRaw(url);
    if (text == null) return null;
    return parsePage(text);
  }

  // ------------------------------------------------------------------- 桥接

  /// 把 CMS 条目桥接成聚合层的 [SourcedMedia]，让它能直接进
  /// [Aggregator.groupBySeries] / 播放页那套现成流程。
  ///
  /// `plays` 默认取**第一条线路**（站点的主线路，实测地址最稳）；
  /// 其余线路保留在 [CmsItem.lines] 里，留给将来的多线路切换 UI。
  /// 单向依赖：这里 import aggregator.dart，aggregator 不 import 本文件。
  static SourcedMedia toSourcedMedia(CmsItem item, Source source) {
    final lines = item.lines;
    return SourcedMedia(
      source: source,
      media: UnifiedMedia(
        id: item.id.toString(),
        title: item.name,
        poster: item.pic,
        group: item.typeName,
        plays: lines.isEmpty ? const [] : lines.first,
      ),
    );
  }
}

// ------------------------------------------------------------ 容错解析小工具
//
// 采集站的字段类型毫无纪律：同一个字段在 A 站是 int、B 站是字符串、
// C 站干脆给空串或 null。全部收敛到这几个函数，坏值一律退成 null，
// 绝不让单个字段把整页解析带崩。

/// int / num / 数字字符串 → int，其余（含空串、非法串）→ null。
int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

double? _asDouble(Object? v) {
  if (v is double) return v;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim());
  return null;
}

/// 评分字段：`'0.0'` / 空串 / 坏值都表示「暂无评分」→ null。
double? _asRating(Object? v) {
  final d = _asDouble(v);
  return (d != null && d > 0) ? d : null;
}

/// 年份字段：0 / 空串 / 坏值 → null（部分站 `vod_year` 给 `"0"` 或 `""`）。
int? _asYear(Object? v) {
  final y = _asInt(v);
  return (y != null && y > 0) ? y : null;
}

/// 非空字符串 → trim 后的值；空串 / null / Map / List 之类的怪值 → null。
String? _asStr(Object? v) {
  if (v == null) return null;
  if (v is String) {
    final s = v.trim();
    return s.isEmpty ? null : s;
  }
  if (v is num || v is bool) return v.toString();
  return null;
}

/// `vod_time`。标准形态是 `'YYYY-MM-DD HH:MM:SS'`（空格分隔、无时区）；
/// Dart 的 `DateTime.parse` 认空格分隔，但为了不受实现细节影响，
/// 统一换成 `'T'` 再解析。
///
/// 少数模板直接给 unix 时间戳（int），一并兜住：11 位以下按秒、以上按毫秒。
///
/// 解析不出来一律 null（排序时垫底）。这里包 try 是因为「格式对但值非法」的串
/// （实测有站给 `'0000-00-00 00:00:00'`）在不同 SDK 版本上行为不一致：
/// 有的返回 null，有的抛 FormatException/RangeError，而 [DateTime.tryParse]
/// 只兜 FormatException。时间字段坏了不该把整条记录带崩。
DateTime? _asTime(Object? v) {
  try {
    if (v is String) {
      final s = v.trim();
      if (s.isEmpty) return null;
      return DateTime.tryParse(s.replaceFirst(' ', 'T'));
    }
    if (v is int && v > 0) {
      return DateTime.fromMillisecondsSinceEpoch(v < 100000000000 ? v * 1000 : v);
    }
  } catch (_) {
    // 见上面的说明：任何解析异常都当「没有时间」
  }
  return null;
}
