import 'package:allvideo/data/subtitles.dart';
import 'package:flutter_test/flutter_test.dart';

/// OS 旧 REST 搜索响应的实测形状：JSON 数组、字段全是字符串。
/// 覆盖：正常条目 / SubBad='1' / 非中文语言 / SubDownloadsCnt 坏值。
const _osBody = '''
[
  {
    "IDSubtitleFile": "19512345",
    "SubFileName": "The.Wandering.Earth.2019.CHINESE.srt",
    "SubFormat": "srt",
    "SubLanguageID": "chi",
    "SubDownloadsCnt": "1500",
    "SubRating": "7.5",
    "MovieName": "The Wandering Earth",
    "MovieYear": "2019",
    "MovieReleaseName": "BluRay.1080p",
    "SubBad": "0"
  },
  {
    "IDSubtitleFile": "19599999",
    "SubFileName": "bad.one.srt",
    "SubFormat": "srt",
    "SubLanguageID": "chi",
    "SubDownloadsCnt": "99999",
    "SubRating": "9.9",
    "SubBad": "1"
  },
  {
    "IDSubtitleFile": "19554321",
    "SubFileName": "english.only.srt",
    "SubFormat": "srt",
    "SubLanguageID": "eng",
    "SubDownloadsCnt": "8000",
    "SubBad": "0"
  },
  {
    "IDSubtitleFile": "19511111",
    "SubFileName": "zho-variant.ass",
    "SubFormat": "ass",
    "SubLanguageID": "zho",
    "SubDownloadsCnt": "abc",
    "SubRating": "",
    "MovieYear": "",
    "MovieReleaseName": "",
    "SubBad": "0"
  }
]
''';

/// assrt 搜索响应：status 200 + sub.subs[]。
/// 覆盖：简体双语（字幕组+videoname）/ 纯英文（应被过滤）/ 繁体 ssa（票最高）。
/// langlist 故意用 map 形状（语言码做键）—— 实测 assrt 返回的就是 map。
const _assrtBody = '''
{
  "status": 200,
  "sub": {
    "subs": [
      {
        "id": 123456,
        "native_name": "流浪地球",
        "videoname": "The Wandering Earth",
        "subtype": "Subrip(srt)",
        "lang": {"desc": "简体中文、双语", "langlist": {"chi": "简体中文"}},
        "upload_time": "2019-02-10 12:00:00",
        "vote_score": 12,
        "release_site": "字幕组A"
      },
      {
        "id": 234567,
        "native_name": "The Wandering Earth English",
        "subtype": "Subrip(srt)",
        "lang": {"desc": "英语", "langlist": {"eng": "英语"}},
        "vote_score": 99,
        "release_site": "others"
      },
      {
        "id": 345678,
        "native_name": "流浪地球 繁中",
        "subtype": "Advanced Sub Station Alpha(ssa)",
        "lang": {"desc": "繁体中文", "langlist": ["chi"]},
        "vote_score": 30
      }
    ]
  }
}
''';

/// assrt 详情：filelist 第一个是 rar（应跳过），第二个是 srt 单文件直链。
const _assrtDetailBody = '''
{
  "status": 200,
  "sub": {
    "subs": [
      {
        "id": 123456,
        "filelist": [
          {"f": "movie.rar", "s": "102400", "url": "https://assrt.example/movie.rar"},
          {"f": "movie.chs.srt", "s": "20480", "url": "https://assrt.example/fly/1.srt"}
        ]
      }
    ]
  }
}
''';

const _assrtDetailEmptyFilelist =
    '{"status": 200, "sub": {"subs": [{"id": 1, "filelist": []}]}}';

const _assrtDetailOnlyRar =
    '{"status": 200, "sub": {"subs": [{"id": 1, "filelist": [{"f": "a.rar", "s": "1", "url": "https://x/a.rar"}]}]}}';

void main() {
  group('parseOsSearch', () {
    test('正常多条：过滤 SubBad 与非中文，按 downloads 降序', () {
      final items = parseOsSearch(_osBody);
      expect(items, hasLength(2));

      final top = items[0];
      expect(top.provider, 'os');
      expect(top.id, '19512345');
      expect(top.fileName, 'The.Wandering.Earth.2019.CHINESE.srt');
      expect(top.format, 'srt');
      expect(top.language, 'chi');
      expect(top.downloads, 1500);
      expect(top.rating, 7.5);
      expect(top.year, '2019');
      expect(top.extra, 'BluRay.1080p');

      // SubDownloadsCnt 坏值（'abc'）当 0：沉底但不丢条目
      final second = items[1];
      expect(second.id, '19511111');
      expect(second.downloads, 0);
      expect(second.format, 'ass');
      expect(second.rating, isNull);
      expect(second.year, isNull);
      expect(second.extra, isNull);
    });

    test('SubBad=1 的坏字幕即使下载量最高也被过滤', () {
      expect(parseOsSearch(_osBody).any((e) => e.id == '19599999'), isFalse);
    });

    test('非中文语言（eng）被过滤，zho 前缀保留', () {
      final items = parseOsSearch(_osBody);
      expect(items.any((e) => e.id == '19554321'), isFalse);
      expect(items.any((e) => e.id == '19511111'), isTrue);
    });

    test('坏 JSON / 非数组形状返回空列表', () {
      expect(parseOsSearch('not json at all'), isEmpty);
      expect(parseOsSearch('{"IDSubtitleFile":"1"}'), isEmpty);
      expect(parseOsSearch(''), isEmpty);
    });
  });

  group('parseAssrtSearch', () {
    test('正常：非中文被过滤，按 vote_score 降序，字段齐全', () {
      final res = parseAssrtSearch(_assrtBody);
      expect(res.error, isNull);
      expect(res.items, hasLength(2));

      // vote 30 的繁中排第一
      final top = res.items[0];
      expect(top.id, '345678');
      expect(top.provider, 'assrt');
      expect(top.format, 'ssa');
      expect(top.language, '繁体中文');
      expect(top.rating, 30);

      final second = res.items[1];
      expect(second.id, '123456');
      expect(second.format, 'srt');
      expect(second.rating, 12);
      expect(second.extra, '字幕组A · The Wandering Earth');
      expect(second.downloads, 0); // assrt 没有下载次数字段
    });

    test('纯英文（lang 不含 简/中/繁/双语、langlist 无 chi/zh）被过滤', () {
      expect(parseAssrtSearch(_assrtBody).items.any((e) => e.id == '234567'), isFalse);
    });

    test('status 20001 识别为 token 未配置/无效', () {
      final res = parseAssrtSearch('{"status": 20001}');
      expect(res.items, isEmpty);
      expect(res.error, contains('token'));
    });

    test('status 30900 识别为频率限制', () {
      final res = parseAssrtSearch('{"status": 30900}');
      expect(res.items, isEmpty);
      expect(res.error, contains('频繁'));
    });

    test('坏 JSON / 非对象形状返回空结果并带错误信息', () {
      final res = parseAssrtSearch('<html>502 Bad Gateway</html>');
      expect(res.items, isEmpty);
      expect(res.error, isNotNull);
      expect(parseAssrtSearch('[]').items, isEmpty);
    });
  });

  group('parseAssrtDetail', () {
    test('跳过 rar，取第一个 srt/ass 单文件直链', () {
      final f = parseAssrtDetail(_assrtDetailBody);
      expect(f, isNotNull);
      expect(f!.url, 'https://assrt.example/fly/1.srt');
      expect(f.fileName, 'movie.chs.srt');
    });

    test('filelist 为空返回 null', () {
      expect(parseAssrtDetail(_assrtDetailEmptyFilelist), isNull);
    });

    test('只有 rar 没有可用单文件返回 null', () {
      expect(parseAssrtDetail(_assrtDetailOnlyRar), isNull);
    });

    test('坏 JSON / 错误 status 返回 null', () {
      expect(parseAssrtDetail('oops'), isNull);
      expect(parseAssrtDetail('{"status": 20001}'), isNull);
    });
  });

  group('sanitizeFileName', () {
    test('Windows 非法字符全部替换掉', () {
      final s = sanitizeFileName(r'a\b/c:d*e?f"g<h>i|j');
      for (final c in r'\/:*?"<>|'.split('')) {
        expect(s.contains(c), isFalse, reason: '不应包含 $c');
      }
      expect(s, 'a b c d e f g h i j');
    });

    test('控制字符被清掉', () {
      final s = sanitizeFileName('a\u0000b\u001fc');
      expect(s.codeUnits.any((u) => u < 32), isFalse);
      expect(s, 'a b c');
    });

    test('超长截断到上限以内', () {
      final s = sanitizeFileName('x' * 500);
      expect(s.length, lessThanOrEqualTo(kMaxSubtitleFileNameLength));
      expect(s, isNotEmpty);
    });

    test('空串 / 全非法字符兜底为 subtitle', () {
      expect(sanitizeFileName(''), 'subtitle');
      expect(sanitizeFileName(':::**??'), 'subtitle');
    });

    test('结尾的点和空格被去掉（Windows 不允许）', () {
      expect(sanitizeFileName('name...'), 'name');
      expect(sanitizeFileName('name   '), 'name');
      expect(sanitizeFileName('保持中文片名 第一季'), '保持中文片名 第一季');
    });
  });
}
