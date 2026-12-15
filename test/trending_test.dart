import 'package:allvideo/data/trending.dart';
import 'package:flutter_test/flutter_test.dart';

/// rexxar 真实响应结构的小 fixture:
/// - 第 1 条:字段齐全(rating.value 有分、pic 有 normal/large);
/// - 第 2 条:rating.value 为 null(暂无评分),pic 只有 normal;
/// - 第 3 条:没有 pic,rating.value 为 0(同样算暂无评分),有 year;
/// - 第 4 条:title 为空串,应被丢弃(不进结果、不占 rank)。
const _kRexxarBody = '''
{
  "total": 200,
  "items": [
    {
      "id": "35267224",
      "title": "漫长的季节",
      "type": "tv",
      "year": "2023",
      "card_subtitle": "2023 / 中国大陆 / 剧情 家庭",
      "rating": {"value": 9.4, "count": 987654},
      "pic": {
        "normal": "https://img1.doubanio.com/view/photo/s_ratio_poster/public/p2887098867.jpg",
        "large": "https://img1.doubanio.com/view/photo/l_ratio_poster/public/p2887098867.jpg"
      }
    },
    {
      "id": "37100000",
      "title": "某未评分新剧",
      "type": "tv",
      "card_subtitle": "2025 / 中国大陆 / 悬疑",
      "rating": {"value": null, "count": 0},
      "pic": {"normal": "https://img2.doubanio.com/view/photo/s_ratio_poster/public/p000.jpg"}
    },
    {
      "id": "37200000",
      "title": "无海报条目",
      "type": "tv",
      "year": "2024",
      "rating": {"value": 0, "count": 12}
    },
    {
      "id": "37300000",
      "title": "",
      "type": "tv"
    }
  ]
}
''';

/// 老 search_subjects 真实响应结构的小 fixture:
/// rate 是字符串;第 2 条 rate 为空串 + cover 为空串(都应容错成 null)。
const _kLegacyBody = '''
{
  "subjects": [
    {
      "rate": "8.9",
      "cover_x": 1080,
      "title": "三体",
      "cover": "https://img1.doubanio.com/view/photo/s_ratio_poster/public/p123.jpg",
      "id": "26647087",
      "episodes_info": "30集全",
      "rate_count": 145000
    },
    {
      "rate": "",
      "title": "新综艺",
      "cover": "",
      "id": "36000000",
      "episodes_info": ""
    },
    {"rate": "7.2", "title": "   ", "cover": "https://x/y.jpg"}
  ]
}
''';

void main() {
  group('TrendingClient.parseRexxar', () {
    test('正常解析:标题/评分/年份/摘要/海报/rank 全对', () {
      final items = TrendingClient.parseRexxar(_kRexxarBody);
      // 第 4 条没 title 被丢弃,只剩 3 条,rank 按有效条目连续编号
      expect(items, hasLength(3));
      final first = items.first;
      expect(first.title, '漫长的季节');
      expect(first.rating, 9.4);
      expect(first.year, '2023');
      expect(first.subtitle, '2023 / 中国大陆 / 剧情 家庭');
      // pic.large 优先于 normal(更清晰)
      expect(first.poster, contains('l_ratio_poster'));
      expect(items.map((e) => e.rank), [1, 2, 3]);
    });

    test('rating.value 为 null 或 0 都存 null(暂无评分)', () {
      final items = TrendingClient.parseRexxar(_kRexxarBody);
      expect(items[1].rating, isNull); // value: null
      expect(items[2].rating, isNull); // value: 0
    });

    test('缺 pic 时 poster 为 null;只有 normal 时用 normal', () {
      final items = TrendingClient.parseRexxar(_kRexxarBody);
      expect(items[2].poster, isNull);
      expect(items[1].poster, contains('s_ratio_poster'));
      // 缺 year 也应为 null 而不是 "null" 字符串
      expect(items[1].year, isNull);
    });

    test('坏 JSON / 缺 items / items 不是数组都返回空列表且不抛', () {
      expect(TrendingClient.parseRexxar('not json at all'), isEmpty);
      expect(TrendingClient.parseRexxar('{"total": 0}'), isEmpty);
      expect(TrendingClient.parseRexxar('{"items": {}}'), isEmpty);
      expect(TrendingClient.parseRexxar('[]'), isEmpty);
      expect(TrendingClient.parseRexxar(''), isEmpty);
    });
  });

  group('TrendingClient.parseLegacy', () {
    test('正常解析:字符串 rate 转 double,episodes_info 进 subtitle', () {
      final items = TrendingClient.parseLegacy(_kLegacyBody);
      // 第 3 条 title 只有空白,应被丢弃
      expect(items, hasLength(2));
      expect(items[0].title, '三体');
      expect(items[0].rating, 8.9);
      expect(items[0].poster, contains('p123.jpg'));
      expect(items[0].subtitle, '30集全');
      expect(items[0].rank, 1);
      expect(items[1].rank, 2);
    });

    test('rate 空串 / cover 空串 / episodes_info 空串都容错成 null', () {
      final items = TrendingClient.parseLegacy(_kLegacyBody);
      final second = items[1];
      expect(second.title, '新综艺');
      expect(second.rating, isNull);
      expect(second.poster, isNull);
      expect(second.subtitle, isNull);
    });

    test('坏 JSON / 缺 subjects 返回空列表且不抛', () {
      expect(TrendingClient.parseLegacy('<html>403</html>'), isEmpty);
      expect(TrendingClient.parseLegacy('{"subjects": []}'), isEmpty);
      expect(TrendingClient.parseLegacy('{"subjects": "x"}'), isEmpty);
    });
  });

  group('缓存 JSON 编解码往返', () {
    test('encodeCache → decodeCache 字段无损', () {
      final items = TrendingClient.parseRexxar(_kRexxarBody);
      final encoded = TrendingClient.encodeCache(1765795200000, {'tv': items});
      final decoded = TrendingClient.decodeCache(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.ts, 1765795200000);
      expect(decoded.cats.keys, ['tv']);
      final back = decoded.cats['tv']!;
      expect(back, hasLength(items.length));
      for (var i = 0; i < items.length; i++) {
        expect(back[i].title, items[i].title);
        expect(back[i].rank, items[i].rank);
        expect(back[i].rating, items[i].rating);
        expect(back[i].year, items[i].year);
        expect(back[i].subtitle, items[i].subtitle);
        expect(back[i].poster, items[i].poster);
      }
    });

    test('rating 为 null 的条目往返后仍是 null(不会变成 0)', () {
      final items = TrendingClient.parseRexxar(_kRexxarBody);
      final decoded =
          TrendingClient.decodeCache(TrendingClient.encodeCache(1, {'tv': items}))!;
      expect(decoded.cats['tv']![1].rating, isNull);
      expect(decoded.cats['tv']![2].rating, isNull);
    });

    test('多分类互不干扰', () {
      final tv = TrendingClient.parseLegacy(_kLegacyBody);
      final mv = TrendingClient.parseRexxar(_kRexxarBody);
      final decoded = TrendingClient.decodeCache(
        TrendingClient.encodeCache(2, {'tv': tv, 'movie': mv}),
      )!;
      expect(decoded.cats['tv']!.first.title, '三体');
      expect(decoded.cats['movie']!.first.title, '漫长的季节');
    });

    test('坏缓存返回 null,不抛', () {
      expect(TrendingClient.decodeCache(null), isNull);
      expect(TrendingClient.decodeCache(''), isNull);
      expect(TrendingClient.decodeCache('broken{'), isNull);
      expect(TrendingClient.decodeCache('{"ts": 1}'), isNull); // 缺 cats
      expect(TrendingClient.decodeCache('{"ts": 1, "cats": []}'), isNull);
    });

    test('缺 ts / 分类里混坏条目也能读(ts 归 0,坏条目丢弃)', () {
      final decoded = TrendingClient.decodeCache(
        '{"cats": {"tv": [{"title": "好条目", "rank": 1}, {"noTitle": 1}, "junk"]}}',
      )!;
      expect(decoded.ts, 0);
      expect(decoded.cats['tv']!, hasLength(1));
      expect(decoded.cats['tv']!.first.title, '好条目');
    });
  });

  group('TrendingCategory 分类映射', () {
    test('四个分类,顺序与 id 稳定(缓存键依赖 id)', () {
      expect(TrendingCategory.categories.map((c) => c.id),
          ['tv', 'movie', 'variety', 'anime']);
      expect(TrendingCategory.categories.map((c) => c.label),
          ['电视剧', '电影', '综艺', '动漫']);
    });

    test('动漫 legacyTag 为 null(老接口 tag 已失效,不走兜底)', () {
      final anime = TrendingCategory.categories.firstWhere((c) => c.id == 'anime');
      expect(anime.legacyTag, isNull);
      expect(anime.doubanType, 'tv');
      expect(anime.tag, '动漫');
    });

    test('其余分类的兜底 tag 与豆瓣类型', () {
      final byId = {for (final c in TrendingCategory.categories) c.id: c};
      expect(byId['tv']!.legacyTag, '热门');
      expect(byId['tv']!.doubanType, 'tv');
      expect(byId['movie']!.legacyTag, '热门');
      expect(byId['movie']!.doubanType, 'movie');
      expect(byId['variety']!.legacyTag, '综艺');
      expect(byId['variety']!.doubanType, 'tv');
    });
  });

  test('posterHeaders 带 Referer 和浏览器 UA(doubanio CDN 两道防盗链关)', () {
    expect(TrendingClient.posterHeaders['Referer'], 'https://m.douban.com/');
    // 缺 Referer → 418;UA 是 Dart/空 → 403;两个头缺一不可
    expect(TrendingClient.posterHeaders['User-Agent'], contains('Mozilla/5.0'));
  });
}
