import 'dart:convert';

import 'models.dart';

/// 一个「自定义 API 源」的配置。
///
/// 引擎本身不内置任何站点的 schema：搜索/详情走哪条 URL 由模板决定，
/// 响应长什么样由 [SchemaSniffer] 现场猜。这里只留两件事：
/// URL 怎么拼，以及猜错时怎么用 [overrides] 手动纠正。
class ApiSourceConfig {
  const ApiSourceConfig({
    required this.searchTemplate,
    this.detailTemplate,
    this.overrides = const {},
  });

  /// 搜索接口模板。支持两个占位符：
  /// `{query}` -> URL 编码后的搜索词，`{base}` -> 源的基础地址。
  /// 例：`{base}/search?wd={query}`
  final String searchTemplate;

  /// 详情接口模板，可选。支持 `{id}` -> 条目的 id。
  /// 搜索结果里没带播放地址时，点开会用这个再取一次。
  final String? detailTemplate;

  /// 手动字段映射，role -> 条目内的 JSON 路径（`a.b[0].c`）。
  /// 键取 `title` / `id` / `poster` / `group` / `plays`。
  /// 只有自动猜测不对时才需要填。
  final Map<String, String> overrides;

  String buildSearchUrl(String baseUrl, String query) => _fill(searchTemplate, baseUrl, {
        '{query}': Uri.encodeComponent(query),
      });

  String? buildDetailUrl(String baseUrl, String id) {
    final t = detailTemplate;
    if (t == null || t.trim().isEmpty) return null;
    return _fill(t, baseUrl, {'{id}': Uri.encodeComponent(id)});
  }

  static String _fill(String template, String base, Map<String, String> extra) {
    var s = template.replaceAll('{base}', base);
    extra.forEach((k, v) => s = s.replaceAll(k, v));
    return s;
  }

  Map<String, Object?> toJson() => {
        'search': searchTemplate,
        'detail': detailTemplate,
        'overrides': overrides.isEmpty ? null : overrides,
      };

  String encode() => jsonEncode(toJson());

  static ApiSourceConfig decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return const ApiSourceConfig(searchTemplate: '{base}?wd={query}');
    }
    try {
      final m = jsonDecode(raw);
      if (m is Map) {
        final ov = m['overrides'];
        return ApiSourceConfig(
          searchTemplate: (m['search'] as String?) ?? '{base}?wd={query}',
          detailTemplate: m['detail'] as String?,
          overrides: ov is Map
              ? ov.map((k, v) => MapEntry(k.toString(), v.toString()))
              : const {},
        );
      }
    } catch (_) {
      // 配置存坏了就退回默认，不该让整个源列表读不出来
    }
    return const ApiSourceConfig(searchTemplate: '{base}?wd={query}');
  }
}

/// 一条播放地址。一个条目可能有多个（分集 / 多线路）。
class PlayEntry {
  const PlayEntry({required this.label, required this.url});
  final String label;
  final String url;
}

/// 各源映射完之后的统一媒体模型。播放器只认 [MediaItem]，
/// 所以在进播放页前会把 [plays] 展开成一串 [MediaItem]。
class UnifiedMedia {
  const UnifiedMedia({
    required this.id,
    required this.title,
    this.poster,
    this.group,
    this.plays = const [],
  });

  final String id;
  final String title;
  final String? poster;
  final String? group;
  final List<PlayEntry> plays;

  bool get hasPlays => plays.isNotEmpty;

  UnifiedMedia copyWith({List<PlayEntry>? plays, String? poster, String? group}) => UnifiedMedia(
        id: id,
        title: title,
        poster: poster ?? this.poster,
        group: group ?? this.group,
        plays: plays ?? this.plays,
      );

  /// 展开成播放器要的列表：一集一个 MediaItem，进度/收藏都能正常记。
  List<MediaItem> toPlayerItems({
    required String sourceKey,
    required String sourceName,
    String? sourceId,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (plays.isEmpty) return const [];
    return [
      for (var i = 0; i < plays.length; i++)
        MediaItem(
          id: stableItemId(sourceKey, plays[i].url),
          title: plays.length == 1 ? title : '$title · ${plays[i].label}',
          mediaUrl: plays[i].url,
          sourceId: sourceId,
          posterUrl: poster,
          groupTitle: group ?? sourceName,
          addedAt: now,
        ),
    ];
  }
}
