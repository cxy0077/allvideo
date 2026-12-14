import 'dart:convert';

import '../models/api_source.dart';

/// 订阅配置里解析出来的一个 JSON CMS 源。
class SubSite {
  const SubSite({required this.name, required this.baseUrl, required this.config});
  final String name;
  final String baseUrl;
  final ApiSourceConfig config;
}

class SubscriptionParse {
  const SubscriptionParse(this.sites, this.skipped);

  /// 可直接入库的源。
  final List<SubSite> sites;

  /// 因类型不支持 / 不可搜索 / 地址非法 / 重复而被跳过的条数，
  /// 导入弹窗里如实展示，不静默吞。
  final int skipped;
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

  static SubscriptionParse parse(String raw) {
    Object? doc = _decode(raw);
    // 有些订阅接口返回的是「JSON 字符串再包一层字符串」
    if (doc is String) doc = _decode(doc);
    final sites = doc is Map ? doc['sites'] : null;
    if (sites is! List) return const SubscriptionParse([], 0);

    final out = <SubSite>[];
    final seen = <String>{};
    var skipped = 0;

    for (final e in sites) {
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
      if (name.isEmpty) name = uri!.host;
      final sep = api.contains('?') ? '&' : '?';
      out.add(SubSite(
        name: name,
        baseUrl: api,
        config: ApiSourceConfig(searchTemplate: '{base}${sep}ac=videolist&wd={query}'),
      ));
    }
    return SubscriptionParse(out, skipped);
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
