import 'package:allvideo/core/search_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('mergeSearchHistory', () {
    test('空查询原样返回历史', () {
      expect(mergeSearchHistory(['a'], '   '), ['a']);
    });

    test('新词插到最前', () {
      expect(mergeSearchHistory(['旧A', '旧B'], '新词'), ['新词', '旧A', '旧B']);
    });

    test('重复词(忽略大小写/空白)挪到最前,保留旧记录原文', () {
      final out = mergeSearchHistory(['Kepler', '三体'], '  kepler ');
      expect(out, ['Kepler', '三体']);
    });

    test('超过上限从尾部截断', () {
      final existing = List.generate(20, (i) => 'q$i');
      final out = mergeSearchHistory(existing, 'fresh', cap: 20);
      expect(out, hasLength(20));
      expect(out.first, 'fresh');
      expect(out.last, 'q18'); // q19 被挤掉
    });
  });

  group('removeSearchHistoryEntry', () {
    test('按原文精确删除', () {
      expect(removeSearchHistoryEntry(['a', 'b', 'c'], 'b'), ['a', 'c']);
    });

    test('删不存在的词不影响列表', () {
      expect(removeSearchHistoryEntry(['a'], 'x'), ['a']);
    });
  });
}
