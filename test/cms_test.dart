// 苹果CMS（maccms v10）provide/vod 采集协议数据层的单测。
// fixture 按 2026-12 大陆企业网对 4 个存活采集站的实测结构手写裁剪，
// 不访问任何真实站点。
//
// fixture 里故意塞的坑：
// - 顶层 page / pagecount / limit 是字符串、total 是数字（实测两种类型都出现过）；
// - 第 1 条：字段齐全 + 双线路（play_from / play_url 都用 '$$$' 分组，两组集数相同）；
// - 第 2 条：type_id_1=2，四个 hits 全 0，vod_year=0，vod_score 空串，vod_time 非法；
// - 第 3 条：vod_id 是字符串，vod_time 是 unix 秒，play_url 尾部多一个空组；
// - 第 4 条：vod_name 为空 → 应被丢弃（不占位、不进分类统计）。

import 'package:allvideo/data/cms.dart';
import 'package:allvideo/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

Source _src(String id, String location) => Source(
      id: id,
      name: '源$id',
      kind: SourceKind.api,
      location: location,
      addedAt: 0,
    );

const _kCmsBase = 'https://a.test/api.php/provide/vod/';

const _kBody = r'''
{
  "code": 1,
  "msg": "ok",
  "page": "2",
  "pagecount": "13",
  "limit": "20",
  "total": 253,
  "list": [
    {
      "vod_id": 12345,
      "vod_name": "流浪地球2",
      "type_id": 26,
      "type_id_1": 1,
      "type_name": "科幻片",
      "vod_pic": "https://img.test/1.jpg",
      "vod_remarks": "HD",
      "vod_year": "2023",
      "vod_area": "大陆",
      "vod_lang": "国语",
      "vod_hits": 8800,
      "vod_hits_day": 120,
      "vod_hits_week": 900,
      "vod_hits_month": 3000,
      "vod_up": 5,
      "vod_down": 1,
      "vod_score": "7.0",
      "vod_score_num": 42,
      "vod_douban_score": "7.9",
      "vod_time": "2026-12-14 08:30:00",
      "vod_play_from": "gsyun$$$gsm3u8",
      "vod_play_url": "第01集$https://a.test/1.m3u8#第02集$https://a.test/2.m3u8$$$第01集$https://b.test/1.m3u8#第02集$https://b.test/2.m3u8"
    },
    {
      "vod_id": 222,
      "vod_name": "庆余年",
      "type_id": 33,
      "type_id_1": 2,
      "type_name": "国产剧",
      "vod_pic": "https://img.test/2.jpg",
      "vod_remarks": "更新至第36集",
      "vod_year": 0,
      "vod_area": "",
      "vod_hits": 0,
      "vod_hits_day": 0,
      "vod_hits_week": 0,
      "vod_hits_month": 0,
      "vod_up": 0,
      "vod_down": 0,
      "vod_score": "",
      "vod_score_num": 0,
      "vod_time": "not-a-date",
      "vod_play_from": "wjm3u8",
      "vod_play_url": "第01集$https://c.test/1.m3u8#第36集$https://c.test/36.m3u8"
    },
    {
      "vod_id": "333",
      "vod_name": "脱口秀大会",
      "type_id": 44,
      "type_id_1": 3,
      "type_name": "综艺",
      "vod_pic": "https://img.test/3.jpg",
      "vod_remarks": "更新至第10期",
      "vod_year": "2024",
      "vod_area": "大陆",
      "vod_hits": 500,
      "vod_hits_day": 50,
      "vod_hits_week": 0,
      "vod_hits_month": 0,
      "vod_up": 0,
      "vod_down": 0,
      "vod_score": "0.0",
      "vod_score_num": 0,
      "vod_time": 1765700000,
      "vod_play_from": "qq",
      "vod_play_url": "第10期$https://d.test/10.m3u8#$$$"
    },
    {
      "vod_id": 444,
      "vod_name": "",
      "type_id_1": 4,
      "vod_play_url": "第01集$https://e.test/1.m3u8"
    }
  ]
}
''';

void main() {
  group('Cms.parsePage', () {
    test('顶层字段字符串/数字混着给都能解析', () {
      final page = Cms.parsePage(_kBody);
      expect(page, isNotNull);
      expect(page!.page, 2); // '2' 字符串
      expect(page.pageCount, 13); // '13' 字符串
      expect(page.total, 253); // 数字
      // 第 4 条 vod_name 为空 → 丢弃
      expect(page.list, hasLength(3));
      expect(page.isEmpty, isFalse);
      expect(page.hasMore, isTrue);
    });

    test('顶层字段全是数字也能解析', () {
      final page = Cms.parsePage(
        '{"code":1,"msg":"ok","page":3,"pagecount":5,"limit":20,"total":99,"list":[]}',
      );
      expect(page, isNotNull);
      expect(page!.page, 3);
      expect(page.pageCount, 5);
      expect(page.total, 99);
      expect(page.list, isEmpty);
      expect(page.hasMore, isTrue);
    });

    test('空分类（total=0 + list=[]）是有效的一页，不是错误', () {
      final page = Cms.parsePage('{"code":1,"msg":"ok","page":1,"pagecount":0,"total":0,"list":[]}');
      expect(page, isNotNull);
      expect(page!.isEmpty, isTrue);
      expect(page.total, 0);
      expect(page.hasMore, isFalse);
    });

    test('code != 1 / 缺 list / 坏 JSON / 非对象都返回 null', () {
      expect(Cms.parsePage('{"code":0,"msg":"err","list":[]}'), isNull);
      expect(Cms.parsePage('{"code":1,"msg":"ok"}'), isNull);
      expect(Cms.parsePage('{"code":1,"msg":"ok","list":{"a":1}}'), isNull);
      expect(Cms.parsePage('<html>404 Not Found</html>'), isNull);
      expect(Cms.parsePage(''), isNull);
      expect(Cms.parsePage('[1,2,3]'), isNull);
    });

    test('code 给字符串 "1" 也认（数字字段一律兼容两种类型）', () {
      expect(Cms.parsePage('{"code":"1","msg":"ok","list":[]}'), isNotNull);
    });

    test('BOM 与首尾空白不影响解析', () {
      // 下一行字符串开头是一个字面量 BOM（U+FEFF，不可见，别当空白删掉）：
      // 采集站套了 CDN 时经常带上它，不剥掉直接 jsonDecode 必挂。
      final page = Cms.parsePage(
        '﻿{"code":1,"page":1,"pagecount":1,"total":0,"list":[]}   ',
      );
      expect(page, isNotNull);
      expect(page!.total, 0);
    });

    test('list 里混进非对象元素只丢那一条', () {
      final page = Cms.parsePage(
        '{"code":1,"page":1,"pagecount":1,"total":2,"list":["junk",null,{"vod_id":9,"vod_name":"某片"}]}',
      );
      expect(page!.list, hasLength(1));
      expect(page.list.single.name, '某片');
    });

    test('字段齐全的条目：每个字段都落到强类型上', () {
      final item = Cms.parsePage(_kBody)!.list.first;
      expect(item.id, 12345);
      expect(item.name, '流浪地球2');
      expect(item.typeId, 26);
      expect(item.typeId1, Cms.catMovie);
      expect(item.typeName, '科幻片');
      expect(item.pic, 'https://img.test/1.jpg');
      expect(item.remarks, 'HD');
      expect(item.year, 2023); // '2023' 字符串
      expect(item.area, '大陆');
      expect(item.hits, 8800);
      expect(item.hitsDay, 120);
      expect(item.hitsWeek, 900);
      expect(item.hitsMonth, 3000);
      expect(item.up, 5);
      expect(item.down, 1);
      expect(item.score, 7.0); // '7.0' 字符串
      expect(item.scoreNum, 42);
      expect(item.doubanScore, 7.9);
      expect(item.time, DateTime(2026, 12, 14, 8, 30));
    });

    test('坏字段容错：单条里的坏字段退成默认值，不炸整页', () {
      final item = Cms.parsePage(_kBody)!.list[1];
      expect(item.name, '庆余年');
      expect(item.time, isNull); // 'not-a-date'
      expect(item.year, isNull); // 0 = 没有年份
      expect(item.area, isNull); // 空串
      expect(item.score, isNull); // 空串 = 暂无评分
      expect(item.hits, 0);
      expect(Cms.hotScore(item), 0);
      // 播放数据完好，坏字段没连累它
      expect(item.lines.single, hasLength(2));
    });

    test('vod_id 给字符串、vod_time 给 unix 秒、评分 0.0 都能兜住', () {
      final item = Cms.parsePage(_kBody)!.list[2];
      expect(item.id, 333);
      expect(item.time, isNotNull);
      expect(item.time!.millisecondsSinceEpoch, 1765700000000);
      expect(item.score, isNull); // '0.0' = 暂无评分，不是 0 分
      expect(item.year, 2024);
    });
  });

  group('CmsItem.fromJson', () {
    test('类型不对的字段各自退化，其余字段照常', () {
      final item = CmsItem.fromJson({
        'vod_id': 'abc', // 坏 id → 0
        'vod_name': '  测试片  ', // 前后空白 → trim
        'type_id_1': '2', // 字符串数字 → 2
        'vod_hits': null,
        'vod_score': '很高', // 非数字 → null
        'vod_pic': {'thumb': 'https://x/1.jpg'}, // 怪类型 → null
        'vod_time': '2026-12-14 08:30:00',
      });
      expect(item, isNotNull);
      expect(item!.id, 0);
      expect(item.name, '测试片');
      expect(item.typeId1, Cms.catTv);
      expect(item.hits, 0);
      expect(item.score, isNull);
      expect(item.pic, isNull);
      expect(item.time, DateTime(2026, 12, 14, 8, 30));
    });

    test("vod_time 给 '0000-00-00 00:00:00' 也不抛（实测有站这么给）", () {
      final item = CmsItem.fromJson({
        'vod_id': 5,
        'vod_name': '坏时间',
        'vod_time': '0000-00-00 00:00:00',
      });
      expect(item, isNotNull);
      expect(item!.time, isNull);
      expect(item.name, '坏时间');
    });

    test('不是对象 / 没有标题的条目返回 null（由 parsePage 丢弃）', () {
      expect(CmsItem.fromJson(null), isNull);
      expect(CmsItem.fromJson('x'), isNull);
      expect(CmsItem.fromJson([1, 2]), isNull);
      expect(CmsItem.fromJson({'vod_id': 1}), isNull);
      expect(CmsItem.fromJson({'vod_name': '   '}), isNull);
    });
  });

  group('CmsItem.lineNames / lines', () {
    test('双线路：play_from 与 play_url 按 \$\$\$ 拆组一一对应', () {
      final item = Cms.parsePage(_kBody)!.list.first;
      expect(item.lineNames, ['gsyun', 'gsm3u8']);
      expect(item.lines, hasLength(2));
      expect(
        item.lines[0].map((e) => e.url).toList(),
        ['https://a.test/1.m3u8', 'https://a.test/2.m3u8'],
      );
      expect(item.lines[0].map((e) => e.label).toList(), ['第01集', '第02集']);
      expect(
        item.lines[1].map((e) => e.url).toList(),
        ['https://b.test/1.m3u8', 'https://b.test/2.m3u8'],
      );
      expect(item.lineNameAt(0), 'gsyun');
      expect(item.lineNameAt(1), 'gsm3u8');
      // 地址里绝不残留线路分隔符（$$$ 的老 bug）
      for (final line in item.lines) {
        for (final p in line) {
          expect(p.url.contains(r'$$$'), isFalse);
        }
      }
    });

    test('play_url 尾部的空组不产出线路', () {
      final item = Cms.parsePage(_kBody)!.list[2];
      expect(item.lineNames, ['qq']);
      expect(item.lines, hasLength(1));
      expect(item.lines.single.single.url, 'https://d.test/10.m3u8');
      expect(item.lineNameAt(0), 'qq');
    });

    test('组数与线路名不齐时用「线路N」兜底，越界也不抛', () {
      const item = CmsItem(
        id: 1,
        name: '缺线路名',
        playFrom: 'only-one',
        playUrl: r'第01集$https://a.test/1.m3u8$$$第01集$https://b.test/1.m3u8',
      );
      expect(item.lineNames, ['only-one']);
      expect(item.lines, hasLength(2));
      expect(item.lineNameAt(0), 'only-one');
      expect(item.lineNameAt(1), '线路2');
      expect(item.lineNameAt(9), '线路10');
    });

    test('前面一组全是坏地址时，线路名仍按原始组下标对齐', () {
      const item = CmsItem(
        id: 1,
        name: '坏组',
        playFrom: r'bad$$$good',
        playUrl: r'第01集$not-a-url$$$第01集$https://b.test/1.m3u8',
      );
      expect(item.lines, hasLength(1));
      expect(item.lines.single.single.url, 'https://b.test/1.m3u8');
      // 丢掉坏组之后名字不会错位成 'bad'
      expect(item.lineNameAt(0), 'good');
    });

    test('没有播放数据时 lines / lineNames 都是空', () {
      const item = CmsItem(id: 1, name: 'x');
      expect(item.lines, isEmpty);
      expect(item.lineNames, isEmpty);
      expect(item.lineNameAt(0), '线路1');
    });

    test('线路名整段为空但播放数据有两组：全部走兜底名', () {
      const item = CmsItem(
        id: 1,
        name: 'x',
        playUrl: r'第01集$https://a.test/1.m3u8$$$第01集$https://b.test/1.m3u8',
      );
      expect(item.lineNames, isEmpty);
      expect(item.lines, hasLength(2));
      expect(item.lineNameAt(0), '线路1');
      expect(item.lineNameAt(1), '线路2');
    });
  });

  group('Cms.buildVideolistUrl', () {
    test('base 没有 query 时用 ?', () {
      expect(
        Cms.buildVideolistUrl(_src('a', _kCmsBase)),
        '${_kCmsBase}?ac=videolist',
      );
    });

    test('base 已含 query 时用 &；尾部的 ? / & 不会拼出 ?? 或 &&', () {
      expect(
        Cms.buildVideolistUrl(_src('b', 'https://b.test/api.php?s=/provide/vod&x=1')),
        'https://b.test/api.php?s=/provide/vod&x=1&ac=videolist',
      );
      expect(
        Cms.buildVideolistUrl(_src('c', 'https://c.test/api.php/provide/vod/?')),
        'https://c.test/api.php/provide/vod/?ac=videolist',
      );
      expect(
        Cms.buildVideolistUrl(_src('d', 'https://d.test/api.php/provide/vod/&')),
        'https://d.test/api.php/provide/vod/?ac=videolist',
      );
    });

    test('t / h / pg 组合，第 1 页不拼 pg', () {
      final s = _src('a', _kCmsBase);
      expect(Cms.buildVideolistUrl(s, t: 6), '${_kCmsBase}?ac=videolist&t=6');
      expect(Cms.buildVideolistUrl(s, h: 24), '${_kCmsBase}?ac=videolist&h=24');
      expect(Cms.buildVideolistUrl(s, pg: 3), '${_kCmsBase}?ac=videolist&pg=3');
      expect(Cms.buildVideolistUrl(s, pg: 1), '${_kCmsBase}?ac=videolist');
      expect(
        Cms.buildVideolistUrl(s, t: 6, h: 24, pg: 2),
        '${_kCmsBase}?ac=videolist&t=6&h=24&pg=2',
      );
    });

    test('location 为空返回 null', () {
      expect(Cms.buildVideolistUrl(_src('x', '')), isNull);
      expect(Cms.buildVideolistUrl(_src('x', '   ')), isNull);
    });
  });

  group('Cms.isCmsSource', () {
    test('location 或 configJson 含 provide/vod 就算采集源（大小写无关）', () {
      expect(Cms.isCmsSource(_src('a', _kCmsBase)), isTrue);
      expect(Cms.isCmsSource(_src('b', 'https://b.test/api.php/provide/vod/?ac=videolist')), isTrue);
      expect(Cms.isCmsSource(_src('c', 'https://c.test/API.php/Provide/Vod/')), isTrue);
      expect(
        Cms.isCmsSource(Source(
          id: 'd',
          name: 'd',
          kind: SourceKind.api,
          location: 'https://d.test/x.json',
          addedAt: 0,
          configJson: '{"search":"{base}/api.php/provide/vod/?wd={query}"}',
        )),
        isTrue,
      );
    });

    test('M3U / 普通 JSON 源不算', () {
      expect(Cms.isCmsSource(_src('e', 'https://e.test/list.m3u8')), isFalse);
      expect(
        Cms.isCmsSource(Source(
          id: 'f',
          name: 'f',
          kind: SourceKind.api,
          location: 'https://f.test/api.json',
          addedAt: 0,
          configJson: '{"search":"{base}?wd={query}"}',
        )),
        isFalse,
      );
    });
  });

  group('Cms.sortByHot', () {
    test('有点击数据：按 max(hits_day, hits) 降序', () {
      final list = [
        const CmsItem(id: 1, name: 'A', hits: 100, hitsDay: 500),
        const CmsItem(id: 2, name: 'B', hits: 800, hitsDay: 10),
        const CmsItem(id: 3, name: 'C', hits: 300, hitsDay: 300),
      ];
      expect(Cms.hotScore(list[0]), 500); // 今日点击更高时取今日
      expect(Cms.hotScore(list[1]), 800); // 总点击更高时取总量
      Cms.sortByHot(list);
      expect(list.map((e) => e.name).toList(), ['B', 'A', 'C']);
    });

    test('同分按更新时间倒序', () {
      final list = [
        CmsItem(id: 1, name: 'A', hits: 10, time: DateTime(2026, 1, 1)),
        CmsItem(id: 2, name: 'B', hits: 10, time: DateTime(2026, 6, 1)),
      ];
      Cms.sortByHot(list);
      expect(list.map((e) => e.name).toList(), ['B', 'A']);
    });

    test('整批 hits 全 0：退化成 vod_time 倒序，没时间戳的垫底', () {
      final list = [
        CmsItem(id: 1, name: '旧', time: DateTime(2026, 1, 1)),
        const CmsItem(id: 2, name: '无时间'),
        CmsItem(id: 3, name: '新', time: DateTime(2026, 12, 1)),
      ];
      Cms.sortByHot(list);
      expect(list.map((e) => e.name).toList(), ['新', '旧', '无时间']);
    });

    test('实测数据（一条有热度、一条全 0）走热度模式', () {
      final list = Cms.parsePage(_kBody)!.list;
      Cms.sortByHot(list);
      expect(list.map((e) => e.name).toList(), ['流浪地球2', '脱口秀大会', '庆余年']);
    });

    test('空列表不抛', () {
      final list = <CmsItem>[];
      Cms.sortByHot(list);
      expect(list, isEmpty);
    });
  });

  group('Cms.filterByCategory', () {
    test('按 type_id_1 过滤（不是用 t= 查父分类，那样几乎必空）', () {
      final list = Cms.parsePage(_kBody)!.list;
      expect(
        Cms.filterByCategory(list, Cms.catMovie).map((e) => e.name).toList(),
        ['流浪地球2'],
      );
      expect(
        Cms.filterByCategory(list, Cms.catTv).map((e) => e.name).toList(),
        ['庆余年'],
      );
      expect(
        Cms.filterByCategory(list, Cms.catVariety).map((e) => e.name).toList(),
        ['脱口秀大会'],
      );
      // 动漫那条因为 vod_name 为空在解析阶段就被丢了
      expect(Cms.filterByCategory(list, Cms.catAnime), isEmpty);
    });

    test('分类常量与文案', () {
      expect(Cms.categoryOrder, [Cms.catMovie, Cms.catTv, Cms.catVariety, Cms.catAnime]);
      expect(Cms.categoryOrder, [1, 2, 3, 4]);
      expect(Cms.categoryName[Cms.catMovie], '电影');
      expect(Cms.categoryName[Cms.catTv], '电视剧');
      expect(Cms.categoryName[Cms.catVariety], '综艺');
      expect(Cms.categoryName[Cms.catAnime], '动漫');
      expect(Cms.categoryName[99], isNull);
    });
  });

  group('Cms.toSourcedMedia', () {
    test('桥接进 UnifiedMedia：id 转字符串，plays 取第一条线路', () {
      final item = Cms.parsePage(_kBody)!.list.first;
      final sm = Cms.toSourcedMedia(item, _src('s1', _kCmsBase));
      expect(sm.source.id, 's1');
      expect(sm.openKey, 's1:12345');
      expect(sm.media.id, '12345');
      expect(sm.media.title, '流浪地球2');
      expect(sm.media.poster, 'https://img.test/1.jpg');
      expect(sm.media.group, '科幻片');
      expect(sm.media.hasPlays, isTrue);
      expect(sm.media.plays, hasLength(2));
      expect(sm.media.plays.first.label, '第01集');
      expect(sm.media.plays.first.url, 'https://a.test/1.m3u8');
    });

    test('同剧两条条目能直接进 groupBySeries / episodeUnion 那套流程', () {
      final item = Cms.parsePage(_kBody)!.list[1];
      final sm = Cms.toSourcedMedia(item, _src('s2', _kCmsBase));
      expect(sm.media.title, '庆余年');
      expect(sm.media.plays.map((e) => e.label).toList(), ['第01集', '第36集']);
      // 播放器展开：一集一个 MediaItem
      final items = sm.media.toPlayerItems(sourceKey: 'api:s2', sourceName: '源s2', sourceId: 's2');
      expect(items, hasLength(2));
      expect(items.first.title, '庆余年 · 第01集');
      expect(items.first.sourceId, 's2');
    });

    test('没有播放数据的条目桥接出空 plays（UI 走「无资源」态）', () {
      const item = CmsItem(id: 7, name: '无资源片', typeName: '电影');
      final sm = Cms.toSourcedMedia(item, _src('s3', _kCmsBase));
      expect(sm.media.plays, isEmpty);
      expect(sm.media.hasPlays, isFalse);
      expect(sm.media.poster, isNull);
      expect(sm.media.group, '电影');
      expect(sm.media.id, '7');
    });
  });
}
