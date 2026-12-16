import 'package:flutter_test/flutter_test.dart';

import 'package:allvideo/core/episode.dart';

/// 归一键的繁→简折叠:同一个键 = 聚合搜索能并成一张卡、
/// 换源能反查到同一部剧。同时守住「不能错并」的红线。
void main() {
  test('繁简标题归到同一个键', () {
    expect(normalizeSeriesKey('慶餘年 第3集'), normalizeSeriesKey('庆余年 第3集'));
    expect(normalizeSeriesKey('慶餘年'), normalizeSeriesKey('庆余年'));
  });

  test('常见繁体剧名模式', () {
    expect(normalizeSeriesKey('還珠格格'), normalizeSeriesKey('还珠格格'));
    expect(normalizeSeriesKey('風雲變幻'), normalizeSeriesKey('风云变幻'));
    expect(normalizeSeriesKey('無雙'), normalizeSeriesKey('无双'));
    expect(normalizeSeriesKey('後來的我們'), normalizeSeriesKey('后来的我们'));
    expect(normalizeSeriesKey('臺灣偶像劇'), normalizeSeriesKey('台湾偶像剧'));
    expect(normalizeSeriesKey('殺神歐洲篇'), normalizeSeriesKey('杀神欧洲篇'));
  });

  test('全简体标题走快路径,行为不变', () {
    expect(normalizeSeriesKey('流浪地球 第03集 1080p'), normalizeSeriesKey('流浪地球'));
    expect(normalizeSeriesKey('庆余年 · 第3集'), normalizeSeriesKey('庆余年'));
  });

  test('红线:不同剧名绝不因折叠变成同一个键', () {
    expect(normalizeSeriesKey('流浪地球') == normalizeSeriesKey('流浪地球2'), isFalse);
    expect(normalizeSeriesKey('慶餘年') == normalizeSeriesKey('慶餘年2'), isFalse);
    expect(normalizeSeriesKey('庆余年') == normalizeSeriesKey('将夜'), isFalse);
  });

  test('折叠是单向的(繁→简),不引入简体拆分', () {
    // 同一个繁体字无论出现在标题哪里都折成同一个简体字
    final k1 = normalizeSeriesKey('風起');
    final k2 = normalizeSeriesKey('風');
    expect(k2, isNotEmpty);
    expect(k1, contains(k2));
  });
}
