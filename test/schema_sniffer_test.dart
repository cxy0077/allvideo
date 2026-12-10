// SchemaSniffer 是「不同接口返回不同结构」这件事的唯一收敛点，
// 启发式一改就容易顾此失彼，所以用几族合成响应把它钉住。
// 全部是手写的假数据，不访问任何真实站点。

import 'dart:convert';

import 'package:allvideo/core/json_path.dart';
import 'package:allvideo/data/schema_sniffer.dart';
import 'package:allvideo/models/api_source.dart';
import 'package:flutter_test/flutter_test.dart';

Object? _j(String s) => jsonDecode(s);

void main() {
  group('resolvePath', () {
    final doc = _j('{"a":{"b":[{"c":1},{"c":2}]},"t":"x"}');

    test('点路径和数组下标', () {
      expect(resolvePath(doc, 'a.b[1].c'), 2);
      expect(resolvePath(doc, 't'), 'x');
      expect(resolvePath(doc, ''), doc);
    });

    test('越界 / 走错类型 / 残缺语法都返回 null 而不是抛', () {
      expect(resolvePath(doc, 'a.b[5].c'), isNull);
      expect(resolvePath(doc, 't.x'), isNull);
      expect(resolvePath(doc, 'a.b['), isNull);
    });
  });

  group('findItems + toUnified', () {
    test('包了多层 wrapper 的列表也能挖出来', () {
      final doc = _j('''
        {"code":1,"msg":"ok","data":{"total":1,"list":[
          {"vid":"1","name":"流浪地球","pic":"https://x/1.jpg","type":"科幻",
           "play":"第01集\$http://a/1.m3u8#第02集\$http://a/2.m3u8"}
        ]}}
      ''');
      final items = SchemaSniffer.findItems(doc);
      expect(items, hasLength(1));

      final u = SchemaSniffer.toUnified(items.first);
      expect(u, isNotNull);
      expect(u!.title, '流浪地球');
      expect(u.poster, 'https://x/1.jpg');
      expect(u.group, '科幻');
      expect(u.plays, hasLength(2));
      expect(u.plays[0].label, '第01集');
      expect(u.plays[0].url, 'http://a/1.m3u8');
      expect(u.plays[1].label, '第02集');
    });

    test('type_name 这类分组键不会抢走标题', () {
      final doc = _j('''
        [{"type_name":"科幻","vod_name":"流浪地球","vod_id":"7"}]
      ''');
      final u = SchemaSniffer.toUnified(SchemaSniffer.findItems(doc).first);
      expect(u!.title, '流浪地球');
      expect(u.group, '科幻');
    });

    test('根节点就是数组、字段名完全不同的一套也能认', () {
      final doc = _j('''
        [{"id":3,"title":"Big Buck Bunny","cover":"https://x/b.jpg","url":"https://x/b.mp4"}]
      ''');
      final u = SchemaSniffer.toUnified(SchemaSniffer.findItems(doc).first);
      expect(u!.title, 'Big Buck Bunny');
      expect(u.poster, 'https://x/b.jpg');
      expect(u.plays.single.url, 'https://x/b.mp4');
    });

    test('内层的播放地址数组不会赢过外层的条目列表', () {
      // Items 有标题、MediaSources 只有 URL。没有「必须有标题」的门槛时，
      // MediaSources 的得分反而更高，会把整次搜索搞空。
      final doc = _j('''
        {"Items":[
          {"Id":"abc","Name":"Sintel",
           "MediaSources":[{"Path":"https://x/s.mp4"}]}
        ],"TotalRecordCount":1}
      ''');
      final items = SchemaSniffer.findItems(doc);
      expect(items, hasLength(1));

      final u = SchemaSniffer.toUnified(items.first);
      expect(u!.title, 'Sintel');
      // 播放地址藏在嵌套的 MediaSources 里，靠兜底逻辑捞出来
      expect(u.plays.single.url, 'https://x/s.mp4');
    });

    test('纯 ID / 纯 URL 的数组不会被当成条目列表', () {
      final doc = _j('{"ids":[1,2,3],"urls":["https://x/a","https://x/b"]}');
      expect(SchemaSniffer.findItems(doc), isEmpty);
    });

    test('连标题都没有的对象不会被认成条目', () {
      final doc = _j('[{"id":1,"pic":"https://x/1.jpg"}]');
      expect(SchemaSniffer.findItems(doc), isEmpty);
    });
  });

  group('overrides 手动映射', () {
    const cfg = ApiSourceConfig(
      searchTemplate: '{base}?q={query}',
      overrides: {'title': 'info.cn', 'plays': 'sources'},
    );

    test('字段名完全不按套路来时，overrides 能把结构救回来', () {
      final doc = _j('''
        {"list":[{"id":9,"info":{"cn":"测试片"},"sources":[{"u":"https://x/t.mp4"}]}]}
      ''');
      final item = SchemaSniffer.findItems(doc).first;

      // 不配置时认不出标题
      expect(SchemaSniffer.toUnified(item), isNull);

      final u = SchemaSniffer.toUnified(item, config: cfg);
      expect(u!.title, '测试片');
      expect(u.plays.single.url, 'https://x/t.mp4');
    });
  });

  group('parsePlays', () {
    test('标签\$地址#标签\$地址', () {
      final p = SchemaSniffer.parsePlays('正片\$http://a/1.mp4#预告\$http://a/0.mp4');
      expect(p.map((e) => e.label).toList(), ['正片', '预告']);
      expect(p.map((e) => e.url).toList(), ['http://a/1.mp4', 'http://a/0.mp4']);
    });

    test('单个 URL', () {
      expect(SchemaSniffer.parsePlays('https://x/a.mp4').single.label, '播放');
    });

    test('URL 字符串数组自动编号', () {
      final p = SchemaSniffer.parsePlays(['https://x/1.mp4', 'https://x/2.mp4']);
      expect(p, hasLength(2));
      expect(p[1].label, '播放 2');
    });

    test('空值 / 非播放内容返回空列表', () {
      expect(SchemaSniffer.parsePlays(null), isEmpty);
      expect(SchemaSniffer.parsePlays(''), isEmpty);
      expect(SchemaSniffer.parsePlays('随便一段话'), isEmpty);
      expect(SchemaSniffer.parsePlays(42), isEmpty);
    });
  });

  group('ApiSourceConfig', () {
    test('占位符替换 + query 做 URL 编码', () {
      const cfg = ApiSourceConfig(searchTemplate: '{base}/s?wd={query}');
      expect(
        cfg.buildSearchUrl('https://x.com', '流浪 地球'),
        'https://x.com/s?wd=%E6%B5%81%E6%B5%AA%20%E5%9C%B0%E7%90%83',
      );
    });

    test('没有详情模板时 buildDetailUrl 返回 null', () {
      const cfg = ApiSourceConfig(searchTemplate: '{base}?q={query}');
      expect(cfg.buildDetailUrl('https://x.com', '1'), isNull);
    });

    test('encode/decode 往返', () {
      const cfg = ApiSourceConfig(
        searchTemplate: '{base}/a?b={query}',
        detailTemplate: '{base}/d?id={id}',
        overrides: {'title': 'x.y'},
      );
      final back = ApiSourceConfig.decode(cfg.encode());
      expect(back.searchTemplate, cfg.searchTemplate);
      expect(back.detailTemplate, cfg.detailTemplate);
      expect(back.overrides['title'], 'x.y');
    });

    test('存坏了的 config 退回默认而不是抛', () {
      final cfg = ApiSourceConfig.decode('{{{ 不是 JSON');
      expect(cfg.searchTemplate, contains('{query}'));
    });
  });

  group('UnifiedMedia.toPlayerItems', () {
    test('一集一个 MediaItem，多集时标题带集名', () {
      const m = UnifiedMedia(
        id: 'k1',
        title: '某剧',
        plays: [PlayEntry(label: '第01集', url: 'http://a/1.m3u8'), PlayEntry(label: '第02集', url: 'http://a/2.m3u8')],
      );
      final items = m.toPlayerItems(sourceKey: 'api:s1', sourceName: '源A', sourceId: 's1');
      expect(items, hasLength(2));
      expect(items[0].title, '某剧 · 第01集');
      expect(items[1].sourceId, 's1');
      // 同一个 url 两次展开得到同一个 id —— 进度才能对上
      expect(items[0].id, m.toPlayerItems(sourceKey: 'api:s1', sourceName: '源A')[0].id);
    });

    test('单集不带集名后缀', () {
      const m = UnifiedMedia(id: 'k2', title: '单片', plays: [PlayEntry(label: '播放', url: 'http://a/x.mp4')]);
      expect(m.toPlayerItems(sourceKey: 's', sourceName: 'n').single.title, '单片');
    });

    test('没有播放地址返回空列表', () {
      const m = UnifiedMedia(id: 'k3', title: '空');
      expect(m.toPlayerItems(sourceKey: 's', sourceName: 'n'), isEmpty);
    });
  });
}
