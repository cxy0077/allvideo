import 'package:allvideo/data/schema_sniffer.dart';
import 'package:allvideo/data/subscription.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Subscription.parse', () {
    test('标准 TVBox 配置：只收 type=1 且可搜索的 JSON 站点', () {
      const raw = '''
{"sites":[
 {"key":"a","name":"源A","type":1,"api":"https://a.test/api.php/provide/vod/","searchable":1},
 {"key":"b","name":"源B","type":0,"api":"https://b.test/x","searchable":1},
 {"key":"c","name":"源C","type":1,"api":"https://c.test/api.php/provide/vod/","searchable":0},
 {"key":"d","name":"","type":"1","api":"https://d.test/api.php/provide/vod/?ext=1"}
]}''';
      final p = Subscription.parse(raw);
      expect(p.sites.length, 2);
      expect(p.skipped, 2);
      expect(p.sites[0].name, '源A');
      expect(p.sites[0].config.searchTemplate, '{base}?ac=videolist&wd={query}');
      // 名字为空退回 host；type 是字符串 "1" 也认；api 自带 query 时用 & 连接
      expect(p.sites[1].name, 'd.test');
      expect(p.sites[1].config.searchTemplate, '{base}&ac=videolist&wd={query}');
    });

    test('同地址去重', () {
      const raw = '''
{"sites":[
 {"name":"A","type":1,"api":"https://a.test/api.php/provide/vod/","searchable":1},
 {"name":"A2","type":1,"api":"https://a.test/api.php/provide/vod/","searchable":1}
]}''';
      final p = Subscription.parse(raw);
      expect(p.sites.length, 1);
      expect(p.skipped, 1);
    });

    test('垃圾输入不炸，返回空', () {
      expect(Subscription.parse('not json').sites, isEmpty);
      expect(Subscription.parse('{"foo":1}').sites, isEmpty);
      expect(Subscription.parse('').sites, isEmpty);
    });

    test('双层字符串包裹也能解', () {
      final inner = '{"sites":[{"name":"A","type":1,"api":"https://a.test/vod/","searchable":1}]}';
      final wrapped = '"${inner.replaceAll('"', r'\"')}"';
      expect(Subscription.parse(wrapped).sites.length, 1);
    });
  });

  group('parsePlays 苹果CMS 形态', () {
    test('单线路 第01集\$url#第02集\$url', () {
      final plays = SchemaSniffer.parsePlays(r'第01集$https://a/1.m3u8#第02集$https://a/2.m3u8');
      expect(plays.length, 2);
      expect(plays[0].label, '第01集');
      expect(plays[1].url, 'https://a/2.m3u8');
    });

    test('多线路 组1|组2：取有效地址最多的组，URL 不粘 |', () {
      final plays = SchemaSniffer.parsePlays(
          r'第01集$https://a/1.m3u8#第02集$https://a/2.m3u8|第01集$https://b/1.mp4');
      expect(plays.length, 2);
      expect(plays.every((p) => !p.url.contains('|')), isTrue);
      expect(plays[0].url, 'https://a/1.m3u8');
    });

    test('多线路并列时取靠前组', () {
      final plays = SchemaSniffer.parsePlays(r'正片$https://a/1.mp4|正片$https://b/1.mp4');
      expect(plays.single.url, 'https://a/1.mp4');
    });
  });

  group('toUnified 苹果CMS 搜索响应', () {
    test('vod_play_from 在前也不影响 plays 取到 vod_play_url', () {
      // 键顺序仿真实 CMS 响应：play_from 先于 play_url，
      // _readRaw 按插入序先命中 from（解析不出 plays），
      // 必须靠兜底扫描拿到 play_url —— 这条测试锁住这个行为。
      final item = <String, dynamic>{
        'vod_id': 42,
        'vod_name': '测试剧',
        'vod_pic': 'https://p.test/1.jpg',
        'vod_play_from': 'wjm3u8',
        'vod_play_url': r'第01集$https://v/1.m3u8#第02集$https://v/2.m3u8',
      };
      final u = SchemaSniffer.toUnified(item);
      expect(u, isNotNull);
      expect(u!.title, '测试剧');
      // vod_id 是数字，_readString 只认字符串 → id 退回标题（现有约定）
      expect(u.id, '测试剧');
      expect(u.poster, 'https://p.test/1.jpg');
      // plays 必须来自 vod_play_url，绝不能是 vod_pic
      expect(u.plays.length, 2);
      expect(u.plays[1].label, '第02集');
      expect(u.plays.every((p) => p.url.contains('/v/')), isTrue);
    });
  });
}
