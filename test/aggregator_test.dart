import 'package:allvideo/core/episode.dart';
import 'package:allvideo/data/aggregator.dart';
import 'package:allvideo/data/api_client.dart';
import 'package:allvideo/models/api_source.dart';
import 'package:allvideo/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

Source src(String id, String name) => Source(
      id: id,
      name: name,
      kind: SourceKind.api,
      location: 'https://$id.test',
      addedAt: 0,
    );

UnifiedMedia um(String id, String title, [List<String> labels = const []]) => UnifiedMedia(
      id: id,
      title: title,
      plays: [
        for (var i = 0; i < labels.length; i++)
          PlayEntry(label: labels[i], url: 'https://v.test/$id/$i'),
      ],
    );

void main() {
  group('normalizeSeriesKey', () {
    test('同一部剧的不同写法归一到同一个键', () {
      expect(normalizeSeriesKey('流浪地球 第03集 1080p'), normalizeSeriesKey('流浪地球'));
      expect(normalizeSeriesKey('[字幕组] 庆余年 第1集'), normalizeSeriesKey('庆余年'));
      expect(normalizeSeriesKey('庆余年 第二季 第03集'), normalizeSeriesKey('庆余年'));
      expect(normalizeSeriesKey('庆余年 · 第3集'), normalizeSeriesKey('庆余年'));
    });

    test('英文剧名：大小写无关，S01E05 剥掉季集', () {
      expect(normalizeSeriesKey('The Wandering Earth S01E05'), 'thewanderingearth');
      expect(normalizeSeriesKey('Friends S01E05'), normalizeSeriesKey('friends'));
    });

    test('不同的剧键不同', () {
      expect(normalizeSeriesKey('流浪地球') == normalizeSeriesKey('流浪地球2'), isFalse);
    });

    test('全是标签时退回原标题，不产出空键', () {
      expect(normalizeSeriesKey('1080p'), isNotEmpty);
    });
  });

  group('groupBySeries', () {
    test('三源同剧聚成一组', () {
      final hits = Aggregator.groupBySeries([
        SourcedMedia(source: src('a', '源A'), media: um('1', '庆余年')),
        SourcedMedia(source: src('b', '源B'), media: um('2', '庆余年 第01集')),
        SourcedMedia(source: src('c', '源C'), media: um('3', '庆余年')),
      ]);
      expect(hits.length, 1);
      expect(hits.first.entries.length, 3);
    });

    test('不同剧各自成组，源多的组排前面', () {
      final hits = Aggregator.groupBySeries([
        SourcedMedia(source: src('a', '源A'), media: um('1', '甄嬛传')),
        SourcedMedia(source: src('a', '源A'), media: um('2', '庆余年')),
        SourcedMedia(source: src('b', '源B'), media: um('3', '庆余年')),
      ]);
      expect(hits.length, 2);
      expect(hits.first.title, contains('庆余年'));
      expect(hits.first.entries.length, 2);
    });

    test('同源同条目去重', () {
      final s = src('a', '源A');
      final hits = Aggregator.groupBySeries([
        SourcedMedia(source: s, media: um('1', '庆余年')),
        SourcedMedia(source: s, media: um('1', '庆余年')),
      ]);
      expect(hits.first.entries.length, 1);
    });

    test('展示名取组内最短标题，封面取首个非空', () {
      final hits = Aggregator.groupBySeries([
        SourcedMedia(
            source: src('a', '源A'), media: um('1', '庆余年 第01集', const [])),
        SourcedMedia(
            source: src('b', '源B'),
            media: UnifiedMedia(id: '2', title: '庆余年', poster: 'https://p/2.jpg')),
      ]);
      expect(hits.first.title, '庆余年');
      expect(hits.first.poster, 'https://p/2.jpg');
    });
  });

  group('matchEpisode', () {
    test('① 集数精确匹配 -> high', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '庆余年 · 第3集',
        currentIndex: 2,
        currentListLen: 3,
        candidate: um('x', '庆余年', const ['第01集', '第02集', '第03集']),
      );
      expect(m.confidence, MatchConfidence.high);
      expect(m.index, 2);
    });

    test('① 分集条目（plays 只有一条、标题自带集数）也能对上', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '庆余年 · 第3集',
        currentIndex: 2,
        currentListLen: 20,
        candidate: um('x', '庆余年 第03集', const ['正片']),
      );
      expect(m.confidence, MatchConfidence.high);
      expect(m.index, 0);
    });

    test('① 季号明确冲突 -> none，不落入启发式', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '庆余年 第二季 · 第3集',
        currentIndex: 0,
        currentListLen: 5,
        candidate: um('x', '庆余年 第一季 第03集', const ['正片']),
      );
      expect(m.confidence, MatchConfidence.none);
    });

    test('② 线路 label 互含 -> medium', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '某剧 · hd国语',
        currentIndex: 0,
        currentListLen: 2,
        candidate: um('x', '某剧', const ['HD国语', 'HD粤语']),
      );
      expect(m.confidence, MatchConfidence.medium);
      expect(m.index, 0);
    });

    test('③ 集数相同按下标对齐 -> medium', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '某剧 中',
        currentIndex: 1,
        currentListLen: 3,
        candidate: um('x', '某剧', const ['上', '中', '下']),
      );
      expect(m.confidence, MatchConfidence.medium);
      expect(m.index, 1);
    });

    test('④ 电影：剧名键相等 -> high', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '流浪地球',
        currentIndex: 0,
        currentListLen: 1,
        candidate: um('x', '流浪地球', const ['正片']),
      );
      expect(m.confidence, MatchConfidence.high);
      expect(m.index, 0);
    });

    test('④ 电影名不同 -> none，绝不瞎猜', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '三体',
        currentIndex: 0,
        currentListLen: 1,
        candidate: um('x', '流浪地球', const ['正片']),
      );
      expect(m.confidence, MatchConfidence.none);
    });

    test('候选没有 plays -> none', () {
      final m = Aggregator.matchEpisode(
        currentTitle: '庆余年 · 第3集',
        currentIndex: 0,
        currentListLen: 1,
        candidate: um('x', '庆余年'),
      );
      expect(m.confidence, MatchConfidence.none);
    });
  });

  group('sameSeries', () {
    test('只留同剧候选，失败源跳过', () {
      final outcomes = [
        SourceOutcome(
          source: src('a', '源A'),
          result: ApiResult([um('1', '庆余年'), um('2', '甄嬛传')]),
          elapsed: Duration.zero,
        ),
        SourceOutcome(
          source: src('b', '源B'),
          result: const ApiResult([], error: '请求超时'),
          elapsed: Duration.zero,
        ),
      ];
      final hits = Aggregator.sameSeries(outcomes, '庆余年 第03集');
      expect(hits.length, 1);
      expect(hits.first.media.id, '1');
      expect(hits.first.source.id, 'a');
    });
  });
}
