import 'package:allvideo/core/hls.dart';
import 'package:flutter_test/flutter_test.dart';

const _master = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1280000,AVERAGE-BANDWIDTH=1100000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2"
http://cdn.example.com/720/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2560000,RESOLUTION=1920x1080
relative/1080.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=640000,RESOLUTION=640x360
360.m3u8
''';

const _media = '''
#EXTM3U
#EXT-X-TARGETDURATION:10
#EXTINF:10.0,
seg0.ts
#EXTINF:9.5,
seg1.ts
#EXT-X-ENDLIST
''';

void main() {
  group('parseHlsPlaylist', () {
    test('不是 HLS 返回 null', () {
      expect(parseHlsPlaylist('{"code":1}'), isNull);
      expect(parseHlsPlaylist(''), isNull);
    });

    test('主播放列表:解析出全部档位和属性', () {
      final pl = parseHlsPlaylist(_master, baseUrl: 'http://base.com/a/index.m3u8');
      expect(pl, isNotNull);
      expect(pl!.isMaster, isTrue);
      expect(pl.canSwitchQuality, isTrue);
      expect(pl.variants, hasLength(3));

      final v720 = pl.variants[0];
      expect(v720.url, 'http://cdn.example.com/720/index.m3u8');
      expect(v720.bandwidth, 1280000);
      expect(v720.averageBandwidth, 1100000);
      expect(v720.width, 1280);
      expect(v720.height, 720);
      // CODECS 里有逗号,必须按引号感知切分
      expect(v720.codecs, 'avc1.64001f,mp4a.40.2');
      expect(v720.qualityLabel, '720P');
    });

    test('相对 URI 按主列表地址解析成绝对地址', () {
      final pl = parseHlsPlaylist(_master, baseUrl: 'http://base.com/a/index.m3u8')!;
      expect(pl.variants[1].url, 'http://base.com/a/relative/1080.m3u8');
      expect(pl.variants[2].url, 'http://base.com/a/360.m3u8');
    });

    test('没有 baseUrl 时相对 URI 原样保留', () {
      final pl = parseHlsPlaylist(_master)!;
      expect(pl.variants[2].url, '360.m3u8');
    });

    test('媒体播放列表:isMaster=false,不可切清晰度', () {
      final pl = parseHlsPlaylist(_media, baseUrl: 'http://b/x.m3u8')!;
      expect(pl.isMaster, isFalse);
      expect(pl.canSwitchQuality, isFalse);
      expect(pl.variants, isEmpty);
    });

    test('best 取分辨率最高的一档', () {
      final pl = parseHlsPlaylist(_master)!;
      expect(pl.best!.height, 1080);
      expect(pl.best!.qualityLabel, '1080P');
    });
  });

  group('qualityLabel', () {
    HlsVariant v({int? h, int? b}) =>
        HlsVariant(url: 'u', height: h, bandwidth: b);

    test('按分辨率分档', () {
      expect(v(h: 2160).qualityLabel, '4K');
      expect(v(h: 1440).qualityLabel, '2K');
      expect(v(h: 1080).qualityLabel, '1080P');
      expect(v(h: 720).qualityLabel, '720P');
      expect(v(h: 576).qualityLabel, '576P');
      expect(v(h: 480).qualityLabel, '480P');
      expect(v(h: 240).qualityLabel, '240P');
    });

    test('没有分辨率时按带宽估算', () {
      expect(v(b: 9000000).qualityLabel, '4K');
      expect(v(b: 4500000).qualityLabel, '1080P');
      expect(v(b: 2000000).qualityLabel, '720P');
      expect(v(b: 500000).qualityLabel, '标清');
      expect(v().qualityLabel, '未知');
    });
  });
}
