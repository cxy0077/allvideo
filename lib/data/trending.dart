/// 首页热榜数据层:豆瓣热门榜单(电视剧/电影/综艺/动漫)。
///
/// === 实测接口事实(2026-12-15 大陆企业网 curl 实测) ===
/// 主力:豆瓣 rexxar(非官方接口,数组顺序即热度序):
/// - 电视剧/综艺/动漫:
///   https://m.douban.com/rexxar/api/v2/tv/recommend?refresh=0&start=0&count=20&uncollect=false&tags=<URL编码的分类名>&sort=U
/// - 电影:
///   https://m.douban.com/rexxar/api/v2/movie/recommend?refresh=0&start=0&count=20&uncollect=false&tags=电影&sort=U
/// - 必须带请求头 Referer: https://m.douban.com/movie/ (缺失直接 400),同时带浏览器 UA;
/// - sort=U 才是「近期热度」—— 不带 sort 返回的是经典老剧排序,务必别省;
/// - 响应 items[]:title(剧名)、pic.normal/pic.large(海报,doubanio CDN)、
///   rating.value(可能为 null 或 0,都表示暂无评分)、rating.count、year、
///   card_subtitle(年份/地区/类型摘要)、type。
///
/// 兜底:豆瓣老接口(存活多年,无需 Referer;动漫 tag 已失效返回空,故不支持):
/// - https://movie.douban.com/j/search_subjects?type=tv&tag=热门&page_start=0&page_limit=20
///   (综艺换 tag=综艺;电影 type=movie&tag=热门)
/// - 响应 subjects[]:title、rate(字符串评分,可为空串)、cover(海报)、episodes_info、id。
///
/// 海报注意:doubanio.com 图片 CDN 不带 Referer 会 418 ——
/// UI 用 Image.network 时必须传 headers: TrendingClient.posterHeaders。
library;

import 'dart:convert';
import 'dart:io';

import 'repository.dart';

/// 榜单里的一条内容。字段全部可缺省(接口经常缺图/缺评分),UI 要容错展示。
class TrendingItem {
  const TrendingItem({
    required this.title,
    required this.rank,
    this.poster,
    this.rating,
    this.year,
    this.subtitle,
  });

  final String title;

  /// 海报 URL(doubanio CDN)。加载时必须带 [TrendingClient.posterHeaders],否则 418。
  final String? poster;

  /// 豆瓣评分;null = 暂无评分(UI 显示「暂无评分」而不是 0 分)。
  final double? rating;

  final String? year;

  /// 摘要(rexxar 的 card_subtitle,如「2023 / 中国大陆 / 剧情 家庭」;
  /// 老接口的 episodes_info,如「40集全」)。
  final String? subtitle;

  /// 榜单序号,从 1 开始(接口返回顺序即热度序)。
  final int rank;

  Map<String, Object?> toJson() => {
        'title': title,
        'rank': rank,
        if (poster != null) 'poster': poster,
        if (rating != null) 'rating': rating,
        if (year != null) 'year': year,
        if (subtitle != null) 'subtitle': subtitle,
      };

  /// 从缓存 JSON 还原。缺 title 的坏条目返回 null(由调用方丢弃)。
  static TrendingItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final title = (raw['title'] ?? '').toString().trim();
    if (title.isEmpty) return null;
    final rating = raw['rating'];
    final poster = raw['poster']?.toString();
    return TrendingItem(
      title: title,
      // rank 坏了就归 0,展示层拿「下标+1」兜底也不至于崩
      rank: raw['rank'] is int ? raw['rank'] as int : 0,
      poster: (poster == null || poster.isEmpty) ? null : poster,
      rating: rating is num ? rating.toDouble() : null,
      year: raw['year']?.toString(),
      subtitle: raw['subtitle']?.toString(),
    );
  }
}

/// 一个榜单分类,同时记着两套接口各自的取法。
class TrendingCategory {
  const TrendingCategory({
    required this.id,
    required this.label,
    required this.doubanType,
    required this.tag,
    this.legacyTag,
  });

  /// 缓存键(cats 里的 key),稳定不变,别拿 label 当键。
  final String id;

  /// UI 上的 tab 文案。
  final String label;

  /// 豆瓣接口类型:'tv' / 'movie'。
  final String doubanType;

  /// rexxar 接口的 tags 参数(会 URL 编码)。
  final String tag;

  /// 老接口(search_subjects)的 tag;null 表示兜底不支持该分类
  /// (动漫的 tag 已失效,只会返回空,没必要白发一次请求)。
  final String? legacyTag;

  static const List<TrendingCategory> categories = [
    TrendingCategory(id: 'tv', label: '电视剧', doubanType: 'tv', tag: '电视剧', legacyTag: '热门'),
    TrendingCategory(id: 'movie', label: '电影', doubanType: 'movie', tag: '电影', legacyTag: '热门'),
    TrendingCategory(id: 'variety', label: '综艺', doubanType: 'tv', tag: '综艺', legacyTag: '综艺'),
    TrendingCategory(id: 'anime', label: '动漫', doubanType: 'tv', tag: '动漫', legacyTag: null),
  ];
}

/// 榜单拉取客户端:rexxar 主力 → 老接口兜底 → 过期缓存垫底,任何异常都不向上抛。
class TrendingClient {
  TrendingClient._();

  /// doubanio 图片 CDN 的防盗链:UI 的 Image.network(headers:) 必须带上,否则 418。
  /// 海报请求头。doubanio CDN 防盗链实测（2026-12-15）两道关都要过：
  /// 1) 缺 Referer → 418；2) UA 不是浏览器（Dart/空 UA）→ 403。
  /// Flutter 的 Image.network 默认发 'Dart/x (dart:io)' UA，会被第二道关拦死，
  /// 所以这里必须显式带浏览器 UA —— 两个头缺一不可，别删。
  static const Map<String, String> posterHeaders = {
    'Referer': 'https://m.douban.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36',
  };

  /// 缓存 kv 键。带 v1 版本号:结构变了直接换键,老数据自然作废。
  static const String cacheKey = 'trending_cache_v1';

  /// 缓存 TTL。6 小时而不是几分钟:榜单本身变化很慢,低频拉取能显著降低
  /// 触发豆瓣风控(403/空响应)的概率 —— 非官方接口,省着点用。
  static const Duration kCacheTtl = Duration(hours: 6);

  static const Duration kTimeout = Duration(seconds: 15);
  static const int _kCount = 20;

  static const String _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  /// rexxar 接口的 Referer(和海报 CDN 的 posterHeaders 不同,少了会 400)。
  static const String _kRexxarReferer = 'https://m.douban.com/movie/';

  /// 拉一个分类的热榜。绝不抛异常;最坏情况返回空列表(UI 显示空态/重试)。
  ///
  /// 顺序:缓存命中(未过期,force=false)→ rexxar → 老接口(仅 legacyTag!=null)
  /// → 过期缓存(接口被风控时,过期数据也比白屏好)→ 空列表。
  /// 成功结果写回缓存(只更新当前分类,其他分类原样保留)。
  static Future<List<TrendingItem>> fetch(
    Repository repo,
    TrendingCategory cat, {
    bool force = false,
  }) async {
    try {
      // force 也要先读旧缓存:一是写回时不能把其他分类冲掉,
      // 二是手动刷新若撞上风控,还能退回过期数据。
      // 读缓存单独 catch:kv 坏了/库没开好,不该挡住走网络拉新数据。
      ({int ts, Map<String, List<TrendingItem>> cats})? cached;
      try {
        cached = decodeCache(await repo.getSetting(cacheKey));
      } catch (_) {
        cached = null;
      }
      final cats = cached?.cats ?? <String, List<TrendingItem>>{};

      if (!force && cached != null && !_expired(cached.ts)) {
        final hit = cats[cat.id];
        if (hit != null && hit.isNotEmpty) return hit;
      }

      var items = await _fetchRexxar(cat);
      if (items.isEmpty && cat.legacyTag != null) {
        items = await _fetchLegacy(cat);
      }

      if (items.isNotEmpty) {
        cats[cat.id] = items;
        try {
          await repo.setSetting(
            cacheKey,
            encodeCache(DateTime.now().millisecondsSinceEpoch, cats),
          );
        } catch (_) {
          // 写缓存失败不影响返回本次的新数据
        }
        return items;
      }

      // 全部失败:返回过期缓存,没有过期缓存才给空列表。
      return cats[cat.id] ?? const [];
    } catch (_) {
      // 数据层绝不向上抛:热榜挂了不该把整个首页带崩。
      return const [];
    }
  }

  static bool _expired(int tsMillis) =>
      DateTime.now().millisecondsSinceEpoch - tsMillis > kCacheTtl.inMilliseconds;

  // ------------------------------------------------------------------ HTTP

  /// 带自定义请求头的小封装(ApiClient.fetchRaw 不支持 header,rexxar 没 Referer 直接 400)。
  /// 非 200 / 超时 / 连不上都抛,由调用方各自 catch 成空结果。
  static Future<String> _get(String url, {Map<String, String> headers = const {}}) async {
    final client = HttpClient()..connectionTimeout = kTimeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kUa);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
      headers.forEach((k, v) => req.headers.set(k, v));
      req.followRedirects = true;
      req.maxRedirects = 5;
      final res = await req.close().timeout(kTimeout);
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}: $url');
      }
      return await res
          .transform(const Utf8Decoder(allowMalformed: true))
          .timeout(kTimeout)
          .join();
    } finally {
      client.close(force: true);
    }
  }

  /// 主力:rexxar 推荐接口。失败/空返回空列表,不抛。
  static Future<List<TrendingItem>> _fetchRexxar(TrendingCategory cat) async {
    try {
      // sort=U 必须是「近期热度」;不带 sort 会返回经典老剧排序(实测踩过坑)。
      final path = cat.doubanType == 'movie' ? 'movie/recommend' : 'tv/recommend';
      final url = 'https://m.douban.com/rexxar/api/v2/$path'
          '?refresh=0&start=0&count=$_kCount&uncollect=false'
          '&tags=${Uri.encodeComponent(cat.tag)}&sort=U';
      final body = await _get(url, headers: const {'Referer': _kRexxarReferer});
      return parseRexxar(body);
    } catch (_) {
      return const [];
    }
  }

  /// 兜底:老 search_subjects 接口(无需 Referer,存活多年)。
  /// legacyTag==null 的分类(动漫)直接跳过 —— 它的老接口 tag 已失效,只会返回空。
  static Future<List<TrendingItem>> _fetchLegacy(TrendingCategory cat) async {
    final tag = cat.legacyTag;
    if (tag == null) return const [];
    try {
      final url = 'https://movie.douban.com/j/search_subjects'
          '?type=${cat.doubanType}&tag=${Uri.encodeComponent(tag)}'
          '&page_start=0&page_limit=$_kCount';
      final body = await _get(url);
      return parseLegacy(body);
    } catch (_) {
      return const [];
    }
  }

  // ------------------------------------------------------------------ 解析

  /// 解析 rexxar 响应(纯函数,方便单测)。坏 JSON / 缺字段 / null rating 全容错,
  /// 解析不出任何条目返回空列表。rank = 有效条目的下标 + 1。
  static List<TrendingItem> parseRexxar(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return const [];
      final items = decoded['items'];
      if (items is! List) return const [];

      final out = <TrendingItem>[];
      for (final raw in items) {
        if (raw is! Map) continue;
        final title = (raw['title'] ?? '').toString().trim();
        if (title.isEmpty) continue;

        // rating.value 可能缺失 / null / 0(暂无评分),统一存 null,
        // 免得 UI 把「没人评过」显示成刺眼的 0.0 分。
        double? rating;
        final rv = raw['rating'];
        if (rv is Map) {
          final v = rv['value'];
          if (v is num && v > 0) rating = v.toDouble();
        }

        String? poster;
        final pic = raw['pic'];
        if (pic is Map) {
          // large 比 normal 清晰;缺 large 退回 normal。
          final p = (pic['large'] ?? pic['normal'])?.toString();
          if (p != null && p.isNotEmpty) poster = p;
        }

        final year = raw['year']?.toString();
        final subtitle = raw['card_subtitle']?.toString();
        out.add(TrendingItem(
          title: title,
          poster: poster,
          rating: rating,
          year: (year == null || year.isEmpty) ? null : year,
          subtitle: (subtitle == null || subtitle.isEmpty) ? null : subtitle,
          rank: out.length + 1,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 解析老 search_subjects 响应(纯函数)。rate 是字符串且可为空串,
  /// 解析失败/为空/为 0 都当暂无评分存 null。
  static List<TrendingItem> parseLegacy(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return const [];
      final subjects = decoded['subjects'];
      if (subjects is! List) return const [];

      final out = <TrendingItem>[];
      for (final raw in subjects) {
        if (raw is! Map) continue;
        final title = (raw['title'] ?? '').toString().trim();
        if (title.isEmpty) continue;

        final rate = double.tryParse((raw['rate'] ?? '').toString().trim());
        final cover = raw['cover']?.toString();
        final episodes = raw['episodes_info']?.toString();
        out.add(TrendingItem(
          title: title,
          poster: (cover == null || cover.isEmpty) ? null : cover,
          rating: (rate != null && rate > 0) ? rate : null,
          // 老接口没有年份字段,year 留 null,别拿 episodes_info 硬凑。
          subtitle: (episodes == null || episodes.isEmpty) ? null : episodes,
          rank: out.length + 1,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  // ------------------------------------------------------------------ 缓存

  /// 缓存 JSON: {ts: 毫秒, cats: {categoryId: [item json]}}。
  /// ts 是「最近一次成功拉取」的时间戳:写回时只更新对应分类的条目,
  /// ts 全局刷新 —— 各分类的时效性会有轻微串扰,换来的是结构简单、一次 kv 读写。
  static String encodeCache(int tsMillis, Map<String, List<TrendingItem>> cats) => jsonEncode({
        'ts': tsMillis,
        'cats': cats.map((k, v) => MapEntry(k, v.map((e) => e.toJson()).toList())),
      });

  /// 反序列化缓存。raw 为空 / 坏 JSON / 结构不对都返回 null
  /// (缓存坏了顶多多拉一次网络,不该挡路)。
  static ({int ts, Map<String, List<TrendingItem>> cats})? decodeCache(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final catsRaw = decoded['cats'];
      if (catsRaw is! Map) return null;

      final cats = <String, List<TrendingItem>>{};
      catsRaw.forEach((k, v) {
        if (v is! List) return;
        final items = <TrendingItem>[];
        for (final e in v) {
          final item = TrendingItem.fromJson(e);
          if (item != null) items.add(item);
        }
        if (items.isNotEmpty) cats[k.toString()] = items;
      });

      final ts = decoded['ts'];
      return (ts: ts is int ? ts : 0, cats: cats);
    } catch (_) {
      return null;
    }
  }
}
