import 'dart:convert';

import '../models/api_source.dart';

/// 订阅配置里解析出来的一个 JSON CMS 源。
class SubSite {
  const SubSite({required this.name, required this.baseUrl, required this.config});
  final String name;
  final String baseUrl;
  final ApiSourceConfig config;
}

/// 订阅 lives 段里的一条直播播放列表（m3u / txt 纯地址）。
/// 这类地址 App 的 M3U 导入本来就支持，直接转成播放列表源。
class SubLive {
  const SubLive({required this.name, required this.url});
  final String name;
  final String url;
}

class SubscriptionParse {
  const SubscriptionParse(this.sites, this.skipped, {this.followed = 0, this.lives = const []});

  /// 可直接入库的点播源。
  final List<SubSite> sites;

  /// 可直接导入的直播播放列表。
  final List<SubLive> lives;

  /// 因类型不支持 / 不可搜索 / 地址非法 / 重复而被跳过的条数，
  /// 导入弹窗里如实展示，不静默吞。
  final int skipped;

  /// 订阅是「配置索引」（{"urls":[…]}）时，实际展开拉取的子配置数。
  final int followed;
}

/// TVBox 风格订阅配置的解析器。
///
/// 只做格式互操作：取 `sites[]` 里 `type==1`（JSON 接口）且可搜索的条目，
/// 按苹果CMS 采集接口约定生成搜索模板（`{base}?ac=videolist&wd={query}`，
/// base 自带 query string 时改用 `&` 连接）。响应里的
/// `vod_play_url`「第01集$url#第02集$url」以及多线路「组1|组2」形态由
/// [SchemaSniffer.parsePlays] 识别，这里不碰任何具体站点。
///
/// 不支持的类型（type 0 的 HTML 爬虫、type 3/4 的 jar 扩展等）计入
/// [SubscriptionParse.skipped]。
class Subscription {
  Subscription._();

  /// 单次导入上限，防止一个几万条的配置把源列表灌爆。
  static const maxSites = 40;

  /// 「配置索引」最多自动展开几个子配置。
  /// 2026-12-17 从 5 放宽到 15:社区常见的订阅索引动辄十几个条目
  /// (用户实测一份 14 条),5 会把大半悄悄丢掉。上限仍然存在 ——
  /// 展开是顺序拉取的,没有上限一份恶意索引能把导入拖死。
  /// 注意搜索是全源并行的:导入几百个源后每次搜索都会很猛,
  /// 导完去「源管理」删掉不留用的,只留几家质量好的。
  static const maxFollow = 15;

  /// 单次导入的直播列表上限。
  static const maxLives = 5;

  /// 解析订阅；如果是 `{"urls":[{"name":…,"url":…}, …]}` 这种索引形态，
  /// 自动拉取其中最多 [maxFollow] 个子配置并合并站点（跨配置按地址去重）。
  /// [fetch] 由调用方注入（生产传 ApiClient.fetchRaw，测试传假实现）。
  static Future<SubscriptionParse> resolve(
    String raw,
    Future<String?> Function(String url) fetch,
  ) async {
    Object? doc = _decode(raw);
    if (doc is String) doc = _decode(doc);

    final isIndex = doc is Map && doc['sites'] is! List && doc['urls'] is List;
    if (!isIndex) return parse(raw);

    final urls = <String>[];
    for (final e in doc['urls'] as List) {
      if (urls.length >= maxFollow) break;
      String u = '';
      if (e is Map) u = (e['url'] as String?)?.trim() ?? '';
      if (e is String) u = e.trim();
      if (u.startsWith('http://') || u.startsWith('https://')) urls.add(u);
    }

    final sites = <SubSite>[];
    final lives = <SubLive>[];
    final seen = <String>{};
    final seenLive = <String>{};
    var skipped = 0;
    var followed = 0;
    for (final u in urls) {
      final sub = await fetch(u);
      if (sub == null) {
        skipped++;
        continue;
      }
      followed++;
      final p = parse(sub);
      skipped += p.skipped;
      for (final s in p.sites) {
        if (seen.add(s.baseUrl)) {
          sites.add(s);
        } else {
          skipped++;
        }
      }
      for (final l in p.lives) {
        if (lives.length >= maxLives) break;
        if (seenLive.add(l.url)) lives.add(l);
      }
    }
    final capped = sites.length > maxSites ? sites.sublist(0, maxSites) : sites;
    return SubscriptionParse(capped, skipped, followed: followed, lives: lives);
  }

  static SubscriptionParse parse(String raw) {
    Object? doc = _decode(raw);
    // 有些订阅接口返回的是「JSON 字符串再包一层字符串」
    if (doc is String) doc = _decode(doc);
    if (doc is! Map) return const SubscriptionParse([], 0);

    final out = <SubSite>[];
    final seen = <String>{};
    var skipped = 0;

    final siteList = doc['sites'];
    if (siteList is List) {
      for (final e in siteList) {
        if (e is! Map) {
          skipped++;
          continue;
        }
        if (out.length >= maxSites) {
          skipped++;
          continue;
        }
        final m = e.map((k, v) => MapEntry(k.toString(), v));
        final type = _asInt(m['type']);
        final searchable = _asInt(m['searchable'], fallback: 1);
        final api = (m['api'] as String?)?.trim() ?? '';
        final uri = Uri.tryParse(api);
        final isHttp = uri != null && (uri.isScheme('http') || uri.isScheme('https'));
        if (type != 1 || searchable == 0 || !isHttp) {
          skipped++;
          continue;
        }
        if (!seen.add(api)) {
          skipped++;
          continue;
        }
        var name = (m['name'] as String?)?.trim() ?? '';
        if (name.isEmpty) name = uri.host;
        final sep = api.contains('?') ? '&' : '?';
        out.add(SubSite(
          name: name,
          baseUrl: api,
          config: ApiSourceConfig(searchTemplate: '{base}${sep}ac=videolist&wd={query}'),
        ));
      }
    }

    return SubscriptionParse(out, skipped, lives: _parseLives(doc['lives']));
  }

  /// lives 段里只收「纯地址」的播放列表：有 http(s) url、没有 jar、
  /// 没有 api 字段（csp_Xxx 蜘蛛 / 相对路径的都跑不了），跳过本机回环地址。
  static List<SubLive> _parseLives(Object? rawLives) {
    if (rawLives is! List) return const [];
    final out = <SubLive>[];
    final seen = <String>{};
    for (final e in rawLives) {
      if (out.length >= maxLives) break;
      if (e is! Map) continue;
      final m = e.map((k, v) => MapEntry(k.toString(), v));
      if (m.containsKey('jar')) continue;
      final api = (m['api'] as String?)?.trim() ?? '';
      if (api.isNotEmpty) continue;
      final url = (m['url'] as String?)?.trim() ?? '';
      final uri = Uri.tryParse(url);
      if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) continue;
      final host = uri.host.toLowerCase();
      if (host == '127.0.0.1' || host == 'localhost' || host.startsWith('192.168.')) continue;
      if (!seen.add(url)) continue;
      var name = (m['name'] as String?)?.trim() ?? '';
      if (name.isEmpty) name = host;
      out.add(SubLive(name: name, url: url));
    }
    return out;
  }

  static Object? _decode(String s) {
    try {
      return jsonDecode(s);
    } catch (_) {
      return null;
    }
  }

  static int _asInt(Object? v, {int fallback = 0}) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim()) ?? fallback;
    return fallback;
  }
}
