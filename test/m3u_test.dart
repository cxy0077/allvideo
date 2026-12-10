// M3U 解析和 ID 稳定性是这个 App 最容易出错、又最不依赖设备的两块逻辑，
// 所以给它们配上纯 Dart 单测 —— `flutter test` 在 CI 里不需要设备就能跑。

import 'package:allvideo/core/format.dart';
import 'package:allvideo/data/m3u.dart';
import 'package:allvideo/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseM3u', () {
    test('解析标准 EXTINF + 属性', () {
      const src = '''
#EXTM3U
#EXTINF:-1 tvg-id="cctv1" tvg-logo="https://x/logo.png" group-title="央视",CCTV-1 综合
https://x.com/cctv1.m3u8
#EXTINF:-1 tvg-logo="https://x/hn.png" group-title="卫视",湖南卫视
https://x.com/hn.m3u8
''';
      final r = parseM3u(src);
      expect(r.entries, hasLength(2));
      expect(r.skipped, 0);

      final first = r.entries[0];
      expect(first.url, 'https://x.com/cctv1.m3u8');
      expect(first.title, 'CCTV-1 综合');
      expect(first.logo, 'https://x/logo.png');
      expect(first.group, '央视');
      expect(first.durationHint, -1);

      expect(r.entries[1].title, '湖南卫视');
      expect(r.entries[1].group, '卫视');
    });

    test('标题里带逗号也不会被截断（只切第一个引号外的逗号）', () {
      const src = '#EXTINF:-1 group-title="A",第一季, 第二集\nhttp://x/a.mp4\n';
      final r = parseM3u(src);
      expect(r.entries.single.title, '第一季, 第二集');
      expect(r.entries.single.group, 'A');
    });

    test('属性值里带逗号也不会把标题切碎', () {
      const src = '#EXTINF:-1 group-title="央视,卫视",CCTV-1\nhttp://x/a.mp4\n';
      final r = parseM3u(src);
      expect(r.entries.single.group, '央视,卫视');
      expect(r.entries.single.title, 'CCTV-1');
    });

    test('引号不闭合时优雅退化，标题从 URL 推', () {
      const src = '#EXTINF:-1 group-title="没闭合,乱七八糟\nhttp://x/fallback.name.mp4\n';
      final r = parseM3u(src);
      expect(r.entries, hasLength(1));
      expect(r.entries.single.title, 'fallback name');
    });

    test('EXTVLCOPT 请求头被归一化成 mpv 认的写法', () {
      const src = '''
#EXTINF:-1,需要 UA 的源
#EXTVLCOPT:http-user-agent=Mozilla/5.0
#EXTVLCOPT:http-referrer=https://x.com
http://x/a.m3u8
''';
      final h = parseM3u(src).entries.single.headers;
      expect(h['user-agent'], 'Mozilla/5.0');
      expect(h['referrer'], 'https://x.com');
    });

    test('请求头不会串到下一条', () {
      const src = '''
#EXTINF:-1,A
#EXTVLCOPT:http-user-agent=UA-A
http://x/a.m3u8
#EXTINF:-1,B
http://x/b.m3u8
''';
      final r = parseM3u(src);
      expect(r.entries[0].headers['user-agent'], 'UA-A');
      expect(r.entries[1].headers, isEmpty);
    });

    test('裸 URL 列表（没有 EXTINF）也能解析，标题从文件名推', () {
      const src = 'http://x/movie.2024.mp4\nhttp://x/show_E01.mkv\n';
      final r = parseM3u(src);
      expect(r.entries, hasLength(2));
      expect(r.entries[0].title, 'movie 2024');
      expect(r.entries[1].title, 'show E01');
    });

    test('CRLF 和裸 CR 换行都能吃', () {
      const src = '#EXTINF:-1,A\r\nhttp://x/a.mp4\r\n#EXTINF:-1,B\rhttp://x/b.mp4\r';
      expect(parseM3u(src).entries, hasLength(2));
    });

    test('注释、EXTM3U、EXT-X-* 全部忽略，垃圾行计入 skipped', () {
      const src = '''
#EXTM3U
# 这是一行注释
#EXT-X-VERSION:3
随便一段说明文字
http://x/a.mp4
''';
      final r = parseM3u(src);
      expect(r.entries, hasLength(1));
      expect(r.skipped, 1);
    });

    test('EXTINF 声明的时长被记下来', () {
      const src = '#EXTINF:5432 tvg-name="长片",长片\nhttp://x/a.mp4\n';
      expect(parseM3u(src).entries.single.durationHint, 5432);
    });

    test('完全没有可用地址时返回空列表', () {
      expect(parseM3u('#EXTM3U\n').entries, isEmpty);
      expect(parseM3u('').entries, isEmpty);
    });

    test('Windows 盘符路径和本地绝对路径也算合法地址', () {
      const src = 'D:\\videos\\a.mp4\n/videos/b.mkv\n';
      final r = parseM3u(src);
      expect(r.entries, hasLength(2));
      expect(r.entries[0].url, 'D:\\videos\\a.mp4');
    });
  });

  group('stableItemId', () {
    test('同源同址永远得到同一个 ID —— 这是「重复导入不翻倍」的前提', () {
      final a = stableItemId('src1', 'http://x/a.m3u8');
      final b = stableItemId('src1', 'http://x/a.m3u8');
      expect(a, b);
    });

    test('不同地址、不同源都得到不同 ID', () {
      final ids = <String>{
        stableItemId('src1', 'http://x/a.m3u8'),
        stableItemId('src1', 'http://x/b.m3u8'),
        stableItemId('src2', 'http://x/a.m3u8'),
      };
      expect(ids, hasLength(3));
    });
  });

  group('MediaItem', () {
    final base = MediaItem(
      id: 'a',
      title: '第一集',
      mediaUrl: 'http://x/a.mp4',
      addedAt: 1000,
    );

    test('isFinished：看到 97% 以上算看完', () {
      expect(base.copyWith(progressMs: 980, durationMs: 1000).isFinished, isTrue);
      expect(base.copyWith(progressMs: 500, durationMs: 1000).isFinished, isFalse);
      expect(base.isFinished, isFalse); // 没有进度信息
    });

    test('toMap / fromMap 往返一致，包括请求头', () {
      final item = MediaItem(
        id: 'b',
        title: '带 UA 的源',
        mediaUrl: 'http://x/b.m3u8',
        sourceId: 's1',
        posterUrl: 'http://x/p.png',
        groupTitle: 'G',
        durationHint: 120,
        addedAt: 5,
        favorite: true,
        progressMs: 3000,
        durationMs: 9000,
        lastPlayedAt: 7,
        playCount: 2,
        httpHeaders: const {'user-agent': 'UA'},
      );
      final back = MediaItem.fromMap(item.toMap());

      expect(back.id, item.id);
      expect(back.title, item.title);
      expect(back.sourceId, item.sourceId);
      expect(back.favorite, isTrue);
      expect(back.progressMs, 3000);
      expect(back.durationMs, 9000);
      expect(back.playCount, 2);
      expect(back.httpHeaders['user-agent'], 'UA');
    });

    test('请求头字段存坏了不会让整行读不出来', () {
      final m = base.toMap()..['http_headers'] = '{{{ 不是合法 JSON';
      expect(MediaItem.fromMap(m).httpHeaders, isEmpty);
    });

    test('progressRatio 被夹在 0~1', () {
      expect(base.copyWith(progressMs: 2000, durationMs: 1000).progressRatio, 1.0);
      expect(base.progressRatio, 0.0);
    });
  });

  group('formatDuration', () {
    test('不到一小时用 MM:SS', () {
      expect(formatDuration(const Duration(minutes: 3, seconds: 5)), '03:05');
    });

    test('超过一小时用 H:MM:SS', () {
      expect(formatDuration(const Duration(hours: 1, minutes: 2, seconds: 3)), '1:02:03');
    });

    test('时长未知显示占位符', () {
      expect(formatDuration(Duration.zero), '--:--');
      expect(formatDuration(const Duration(seconds: -5)), '--:--');
    });
  });

  group('formatProgress', () {
    test('边界情况', () {
      expect(formatProgress(0, 0), '未看完');
      expect(formatProgress(0, 1000), '未开始');
      expect(formatProgress(990, 1000), '已看完');
      expect(formatProgress(450, 1000), '看到 45%');
    });
  });

  group('prettyTitle', () {
    test('去掉路径和扩展名，分隔符换成空格', () {
      expect(prettyTitle('/videos/my.movie.2024.mp4'), 'my movie 2024');
      expect(prettyTitle('D:\\videos\\show_E01.mkv'), 'show E01');
    });

    test('带多级目录 + 多个点的路径不会崩（回归：曾经 RangeError）', () {
      expect(prettyTitle('/a/b/c/d.e.f.g.mp4'), 'd e f g');
      expect(prettyTitle('C:\\x\\y.z.w\\movie.1080p.mkv'), 'movie 1080p');
    });

    test('没有扩展名 / 没有路径也不崩', () {
      expect(prettyTitle('no_extension'), 'no extension');
      // 开头的点也会被分隔符正则吃掉，这是预期的：'.hidden' 不是有意义的标题
      expect(prettyTitle('.hidden'), 'hidden');
      expect(prettyTitle(''), '');
    });
  });

  group('indexOfUnquotedComma', () {
    test('跳过引号里的逗号', () {
      expect(indexOfUnquotedComma('a,b'), 1);
      expect(indexOfUnquotedComma('"a,b",c'), 5);
      expect(indexOfUnquotedComma('no comma'), -1);
      expect(indexOfUnquotedComma(''), -1);
    });
  });
}
