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

  group('episodeUnion', () {
    SeriesHit hitOf(List<SourcedMedia> entries) =>
        SeriesHit(key: 'k', title: '某剧', entries: entries);

    test('双源同集并成一行，行内候选按源名排序', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('b', '源B'), media: um('2', '庆余年', const ['第01集', '第02集'])),
        SourcedMedia(source: src('a', '源A'), media: um('1', '庆余年', const ['第01集', '第02集'])),
      ]));
      expect(rows, hasLength(2));
      expect(rows[0].epNum, 1);
      expect(rows[0].label, '第01集');
      expect(rows[0].candidates, hasLength(2));
      expect(rows[0].sourceCount, 2);
      // 源A 排在源B 前面（输入顺序是反的）
      expect(rows[0].candidates.first.entry.source.name, '源A');
      expect(rows[0].candidates.first.label, '第01集');
      expect(rows[0].candidates.first.url, 'https://v.test/1/0');
      expect(rows[0].candidates.last.url, 'https://v.test/2/0');
      expect(rows[1].epNum, 2);
      expect(rows[1].candidates.last.url, 'https://v.test/2/1');
    });

    test("'第3集' 与 '03' 认出是同一集，行 label 取最短的", () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('a', '源A'), media: um('1', '某剧', const ['第3集'])),
        SourcedMedia(source: src('b', '源B'), media: um('2', '某剧', const ['03'])),
      ]));
      expect(rows, hasLength(1));
      expect(rows.single.epNum, 3);
      expect(rows.single.candidates, hasLength(2));
      expect(rows.single.label, '03');
    });

    test('乱序输入按 epNum 升序，没集数的按首次出现顺序垫底', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(
            source: src('a', '源A'),
            media: um('1', '某剧', const ['第10集', '正片', '第2集', '预告'])),
      ]));
      expect(rows.map((e) => e.label).toList(), ['第2集', '第10集', '正片', '预告']);
      expect(rows[0].epNum, 2);
      expect(rows[1].epNum, 10);
      expect(rows[2].epNum, isNull);
      expect(rows[3].epNum, isNull);
    });

    test('电影：单 play 无集数，两边写法一致 → 一行两候选', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('a', '源A'), media: um('1', '流浪地球', const ['正片'])),
        SourcedMedia(source: src('b', '源B'), media: um('2', '流浪地球', const ['正片'])),
      ]));
      expect(rows, hasLength(1));
      expect(rows.single.epNum, isNull);
      expect(rows.single.label, '正片');
      expect(rows.single.candidates, hasLength(2));
      expect(rows.single.sourceCount, 2);
    });

    test('电影：单 play 写法不同（正片 / HD）→ 各自成行，不硬凑', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('a', '源A'), media: um('1', '流浪地球', const ['正片'])),
        SourcedMedia(source: src('b', '源B'), media: um('2', '流浪地球', const ['HD'])),
      ]));
      expect(rows, hasLength(2));
      expect(rows.map((e) => e.label).toList(), ['正片', 'HD']);
    });

    test('对不上键的各自成行，一条都不丢', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('a', '源A'), media: um('1', '某片', const ['正片'])),
        SourcedMedia(source: src('b', '源B'), media: um('2', '某片', const ['HD国语', 'HD粤语'])),
      ]));
      expect(rows, hasLength(3));
      expect(
        rows.expand((r) => r.candidates.map((c) => c.url)).toSet(),
        {'https://v.test/1/0', 'https://v.test/2/0', 'https://v.test/2/1'},
      );
    });

    test('只差空白/大小写的名字仍算同一行', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('a', '源A'), media: um('1', '某片', const ['HD 国语'])),
        SourcedMedia(source: src('b', '源B'), media: um('2', '某片', const ['hd国语'])),
      ]));
      expect(rows, hasLength(1));
      expect(rows.single.label, 'hd国语');
      expect(rows.single.candidates, hasLength(2));
    });

    test('plays 还没拉齐的条目不产出行（本函数不发网络）', () {
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: src('a', '源A'), media: um('1', '某剧')),
        SourcedMedia(source: src('b', '源B'), media: um('2', '某剧', const ['第01集'])),
      ]));
      expect(rows, hasLength(1));
      expect(rows.single.candidates.single.entry.source.id, 'b');
      expect(rows.single.candidates.single.playIndex, 0);
    });

    test('同源两条条目命中同一集时 sourceCount 只算 1', () {
      final s = src('a', '源A');
      final rows = Aggregator.episodeUnion(hitOf([
        SourcedMedia(source: s, media: um('1', '某剧', const ['第01集'])),
        SourcedMedia(source: s, media: um('2', '某剧 第01集', const ['第1集'])),
      ]));
      expect(rows, hasLength(1));
      expect(rows.single.candidates, hasLength(2));
      expect(rows.single.sourceCount, 1);
      expect(rows.single.label, '第1集');
    });

    test('空 entries 返回空列表', () {
      expect(
        Aggregator.episodeUnion(SeriesHit(key: 'k', title: 't', entries: const [])),
        isEmpty,
      );
    });
  });

  group('normPlayLabel', () {
    test('与聚合层内部同一口径：小写 + 抹掉空白与装饰符', () {
      expect(Aggregator.normPlayLabel('第 01 集'), Aggregator.normPlayLabel('第01集'));
      expect(Aggregator.normPlayLabel('HD 国语'), 'hd国语');
      expect(Aggregator.normPlayLabel('  正片·上  '), '正片上');
    });
  });
}
