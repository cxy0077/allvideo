import 'package:allvideo/core/episode.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseEpisode', () {
    test('中文集数', () {
      final e = parseEpisode('流浪地球 第03集');
      expect(e!.seriesName, '流浪地球');
      expect(e.episode, 3);
    });

    test('中文数字：十 / 二十 / 一百零三', () {
      expect(parseEpisode('某剧 第十集')!.episode, 10);
      expect(parseEpisode('某剧 第十二集')!.episode, 12);
      expect(parseEpisode('某剧 第二十集')!.episode, 20);
      expect(parseEpisode('某剧 第一百零三集')!.episode, 103);
    });

    test('全角数字', () {
      expect(parseEpisode('某剧 第３集')!.episode, 3);
    });

    test('S01E05 带季号，剧名只取集数 token 前面那段', () {
      final e = parseEpisode('Show Name S01E05 1080p');
      expect(e!.season, 1);
      expect(e.episode, 5);
      expect(e.seriesName, 'Show Name');
    });

    test('画质标签不撕裂分组', () {
      final a = parseEpisode('庆余年 第1集 1080p')!;
      final b = parseEpisode('庆余年 第2集 720p')!;
      expect(a.seriesName, '庆余年');
      expect(b.seriesName, '庆余年');
      expect(a.episode, 1);
      expect(b.episode, 2);
    });

    test('字幕组前缀被剥掉', () {
      expect(parseEpisode('[字幕组] 某剧 第4集')!.seriesName, '某剧');
    });

    test('中文季号 / 第N季 / SxxEyy 归到同一个剧名和季', () {
      final a = parseEpisode('庆余年 第二季第3集')!;
      final b = parseEpisode('庆余年 S02E03')!;
      final c = parseEpisode('庆余年 第2季第3集')!;
      for (final e in [a, b, c]) {
        expect(e.seriesName, '庆余年');
        expect(e.season, 2);
        expect(e.episode, 3);
      }
    });

    test('SxxEyy 前后没有边界就不解析', () {
      expect(parseEpisode('XS01E05X'), isNull);
    });

    test('E12 / EP12', () {
      expect(parseEpisode('某剧 E12')!.episode, 12);
      expect(parseEpisode('某剧.EP12.720p')!.episode, 12);
    });

    test('话 / 期 也认', () {
      expect(parseEpisode('番剧 第5话')!.episode, 5);
      expect(parseEpisode('节目 第2期')!.episode, 2);
    });

    test('集数 token 在开头也能拆出剧名', () {
      final e = parseEpisode('第1集 开头剧情');
      expect(e!.episode, 1);
      expect(e.seriesName, '开头剧情');
    });

    test('解析不出来返回 null，调用方拿原标题平铺，不丢条目', () {
      expect(parseEpisode('流浪地球'), isNull);
      expect(parseEpisode(''), isNull);
      expect(parseEpisode('第集'), isNull);
      expect(parseEpisode('E'), isNull);
    });
  });
}
