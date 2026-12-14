import '../core/episode.dart';
import '../models/api_source.dart';
import '../models/models.dart';
import 'api_client.dart';

/// 多源聚合层：并行搜索 + 按剧分组 + 跨源同集匹配。
///
/// 红线：只接收调用方传入的 [Source] 列表（用户自己配置的 API 源），
/// 全部匹配/分组是纯本地字符串计算 —— 不内置任何站点、不依赖后端。
///
/// [UnifiedMedia] 不加源字段 —— 它是 SchemaSniffer/ApiClient 的产出模型，
/// 归属关系由这里的包装层（[SourcedMedia]）承担，那两者零改动。

/// 一条带源归属的搜索结果。
class SourcedMedia {
  const SourcedMedia({required this.source, required this.media});
  final Source source;
  final UnifiedMedia media;

  String get openKey => '${source.id}:${media.id}';
}

/// 单个源在一次聚合搜索里的结局。错误被降级成值而不是抛出 ——
/// 裸 Future.wait 的缺省语义是「任一 future 出错整体报错」，
/// 一个源挂了会吞掉其它源的全部成功结果，所以必须在最内层就兜住。
class SourceOutcome {
  const SourceOutcome({required this.source, required this.result, required this.elapsed});
  final Source source;
  final ApiResult result;
  final Duration elapsed;
  bool get ok => result.ok;
}

/// 按「同一部剧」聚合后的一组候选。浏览页一张卡片 = 一个 SeriesHit。
class SeriesHit {
  SeriesHit({required this.key, required this.title, required this.entries});

  final String key;

  /// 展示名：取组内最短的标题 —— 剧集级条目（「庆余年」）通常比
  /// 分集条目（「庆余年 第01集」）短，更适合当卡片标题。
  String title;

  /// 组内首个非空封面。
  String? poster;

  final List<SourcedMedia> entries;

  int get sourceCount => entries.length;
}

/// 集数匹配置信度。none = 拿不准，此时绝不自动猜，
/// 由 UI 弹选集让用户自己点。
enum MatchConfidence { high, medium, none }

class PlayMatch {
  const PlayMatch(this.index, this.confidence);

  /// 命中候选 plays 里的下标。toPlayerItems 按 plays 1:1 展开，
  /// 所以这也是切换后播放列表里的下标。
  final int index;
  final MatchConfidence confidence;
}

class Aggregator {
  Aggregator._();

  /// 单源搜索超时。ApiClient._fetch 自带 15s「连接」超时，但慢响应体
  /// 不在它管辖内，必须靠这层 Future.timeout 兜底。
  static const searchTimeout = Duration(seconds: 12);

  /// 换源时补拉详情的单源超时。
  static const detailTimeout = Duration(seconds: 10);

  /// 播放页换源一次最多询问多少个其它源，防止详情风暴把等待拖到几十秒。
  static const maxSwitchSources = 6;

  /// 并行搜索所有源。每源独立超时、异常降级成 [ApiResult.error]，互不拖累。
  /// [onSourceDone] 在「每个源」完成时立刻回调（含失败），供 UI 增量渲染。
  static Future<List<SourceOutcome>> searchAll(
    List<Source> sources,
    String query, {
    void Function(SourceOutcome outcome)? onSourceDone,
  }) {
    return Future.wait([
      for (final s in sources)
        _searchOne(s, query).then((o) {
          if (onSourceDone != null) onSourceDone(o);
          return o;
        }),
    ]);
  }

  static Future<SourceOutcome> _searchOne(Source s, String query) async {
    final sw = Stopwatch()..start();
    ApiResult r;
    try {
      r = await ApiClient
          .search(ApiSourceConfig.decode(s.configJson), s.location, query, sourceName: s.name)
          .timeout(searchTimeout, onTimeout: () => const ApiResult([], error: '请求超时'));
    } catch (e) {
      // ApiClient.search 内部已把网络异常转成 ApiResult.error；这里是双保险
      // （decode 意外、timeout 之外的任何抛出），保证 wait 永远不会收到异常。
      r = ApiResult(const [], error: '$e');
    }
    sw.stop();
    return SourceOutcome(source: s, result: r, elapsed: sw.elapsed);
  }

  /// 按 [normalizeSeriesKey] 分组。同 (source.id, media.id) 去重；
  /// 组内按源名排序，组间按「源数多在前、再按标题」排序。
  static List<SeriesHit> groupBySeries(List<SourcedMedia> items) {
    final map = <String, SeriesHit>{};
    for (final sm in items) {
      final key = normalizeSeriesKey(sm.media.title);
      var hit = map[key];
      if (hit == null) {
        hit = SeriesHit(key: key, title: sm.media.title, entries: []);
        map[key] = hit;
      } else if (sm.media.title.length < hit.title.length) {
        hit.title = sm.media.title;
      }
      if (hit.entries.any((e) => e.source.id == sm.source.id && e.media.id == sm.media.id)) {
        continue;
      }
      hit.entries.add(sm);
      final p = sm.media.poster;
      if (hit.poster == null && p != null && p.isNotEmpty) hit.poster = p;
    }

    final list = map.values.toList();
    for (final h in list) {
      h.entries.sort((a, b) {
        final c = a.source.name.compareTo(b.source.name);
        return c != 0 ? c : a.media.title.compareTo(b.media.title);
      });
    }
    list.sort((a, b) {
      final c = b.entries.length.compareTo(a.entries.length);
      return c != 0 ? c : a.title.compareTo(b.title);
    });
    return list;
  }

  /// 从聚合结果里筛出与 [currentTitle] 同一部剧的候选（按键精确相等）。
  /// 播放页换源用它反查其它源里的同一部剧。
  static List<SourcedMedia> sameSeries(List<SourceOutcome> outcomes, String currentTitle) {
    final key = normalizeSeriesKey(currentTitle);
    final out = <SourcedMedia>[];
    final seen = <String>{};
    for (final o in outcomes) {
      if (!o.ok) continue;
      for (final m in o.result.items) {
        if (normalizeSeriesKey(m.title) != key) continue;
        final k = '${o.source.id}:${m.id}';
        if (!seen.add(k)) continue;
        out.add(SourcedMedia(source: o.source, media: m));
      }
    }
    return out;
  }

  /// 在候选 [candidate] 里定位与「当前播放条目」相同的一集。四级策略：
  ///
  /// ① 双方都能解析出集数且相等（季号双方都有值时必须也相等；
  ///    一方缺季号视为匹配）→ high。若集数相等但季号明确冲突，
  ///    直接判 none —— 季都不同了，后面的启发式只会错得更自信。
  /// ② 当前标题的「 · xx」线路后缀与某个 play label 归一化后相等/互含
  ///    → medium。
  /// ③ 两侧集数相同（都 >1）→ 按当前下标对齐 → medium。
  /// ④ 电影：当前解析不出集数、候选只有单条、剧名键相等 → high。
  /// 全落空 → none（调用方弹 UI 让用户手选，绝不自动猜）。
  static PlayMatch matchEpisode({
    required String currentTitle,
    required int currentIndex,
    required int currentListLen,
    required UnifiedMedia candidate,
  }) {
    final plays = candidate.plays;
    if (plays.isEmpty) return const PlayMatch(0, MatchConfidence.none);

    final cur = parseEpisode(currentTitle);
    final curEp = cur?.episode;
    final curSeason = cur?.season;

    // ① 集数（+季号）精确匹配
    if (curEp != null) {
      var sawSeasonConflict = false;
      for (var i = 0; i < plays.length; i++) {
        final t = plays.length == 1 ? candidate.title : '${candidate.title} · ${plays[i].label}';
        final info = parseEpisode(t);
        if (info?.episode == null || info!.episode != curEp) continue;
        final s1 = curSeason;
        final s2 = info.season;
        if (s1 != null && s2 != null && s1 != s2) {
          sawSeasonConflict = true;
          continue;
        }
        return PlayMatch(i, MatchConfidence.high);
      }
      if (sawSeasonConflict) return const PlayMatch(0, MatchConfidence.none);
    }

    // ② 线路 label 互含（「庆余年 · 第3集」的「第3集」对上 play label）
    final curLabel = _labelPart(currentTitle);
    if (curLabel != null && plays.length > 1) {
      final nCur = _normLabel(curLabel);
      if (nCur.isNotEmpty) {
        for (var i = 0; i < plays.length; i++) {
          final n = _normLabel(plays[i].label);
          if (n.isEmpty) continue;
          if (n == nCur || n.contains(nCur) || nCur.contains(n)) {
            return PlayMatch(i, MatchConfidence.medium);
          }
        }
      }
    }

    // ③ 集数相同按下标对齐。单条列表不参与 —— 两条互不相干的电影
    //    长度也都是 1，按下标对齐等于瞎猜。
    if (currentListLen > 1 &&
        plays.length == currentListLen &&
        currentIndex >= 0 &&
        currentIndex < plays.length) {
      return PlayMatch(currentIndex, MatchConfidence.medium);
    }

    // ④ 电影：单条候选 + 剧名键相等
    if (curEp == null &&
        plays.length == 1 &&
        normalizeSeriesKey(currentTitle) == normalizeSeriesKey(candidate.title)) {
      return const PlayMatch(0, MatchConfidence.high);
    }

    return const PlayMatch(0, MatchConfidence.none);
  }

  /// toPlayerItems 用 '$title · $label' 拼多集条目的标题（api_source.dart），
  /// 这里取「 · 」后面那段作为当前线路 label。
  static String? _labelPart(String title) {
    final i = title.lastIndexOf(' · ');
    return i >= 0 ? title.substring(i + 3) : null;
  }

  static final _labelJunk = RegExp(r'''[\s._\-·:：,，()（）\[\]【】'"“”]+''');

  static String _normLabel(String s) => s.toLowerCase().replaceAll(_labelJunk, '');
}
