import 'package:flutter_test/flutter_test.dart';

import 'package:allvideo/core/hls.dart';

/// parseMediaPlaylist(媒体播放列表解析)的关键行为:
/// 相对地址解析、ENDLIST/直播判定、KEY 属性继承与解析、
/// MEDIA-SEQUENCE 默认 IV 所需的序号。
void main() {
  test('基本:EXTINF + 相对地址 + ENDLIST', () {
    const text = '#EXTM3U\n'
        '#EXT-X-MEDIA-SEQUENCE:5\n'
        '#EXTINF:4.0,\n'
        'seg5.ts\n'
        '#EXTINF:6.5,\n'
        'seg6.ts\n'
        '#EXT-X-ENDLIST\n';
    final m = parseMediaPlaylist(text, 'https://cdn.example.com/v/index.m3u8');
    expect(m, isNotNull);
    expect(m!.live, isFalse);
    expect(m.segments.length, 2);
    expect(m.segments[0].url, 'https://cdn.example.com/v/seg5.ts');
    expect(m.segments[0].durationSec, 4.0);
    expect(m.segments[1].durationSec, 6.5);
    // 序号:MEDIA-SEQUENCE 起始 5,逐片 +1
    expect(m.segments[0].mediaSequence, 5);
    expect(m.segments[1].mediaSequence, 6);
    expect(m.encrypted, isFalse);
  });

  test('没有 ENDLIST = 直播', () {
    const text = '#EXTM3U\n#EXTINF:4.0,\nseg.ts\n';
    final m = parseMediaPlaylist(text, 'https://x/a.m3u8');
    expect(m, isNotNull);
    expect(m!.live, isTrue);
  });

  test('绝对地址原样保留', () {
    const text = '#EXTM3U\n#EXTINF:4.0,\nhttps://other.cdn/seg.ts\n#EXT-X-ENDLIST\n';
    final m = parseMediaPlaylist(text, 'https://x/a.m3u8');
    expect(m!.segments.single.url, 'https://other.cdn/seg.ts');
  });

  test('AES-128 KEY:属性继承到后续分片,URI/IV 原样带出', () {
    const text = '#EXTM3U\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x000102030405060708090a0b0c0d0e0f\n'
        '#EXTINF:4.0,\n'
        'seg1.ts\n'
        '#EXTINF:4.0,\n'
        'seg2.ts\n'
        '#EXT-X-ENDLIST\n';
    final m = parseMediaPlaylist(text, 'https://x/a/index.m3u8');
    expect(m!.encrypted, isTrue);
    for (final s in m.segments) {
      expect(s.keyMethod, 'AES-128');
      expect(s.keyUrl, 'https://x/a/key.bin');
      expect(s.keyIv, '0x000102030405060708090a0b0c0d0e0f');
    }
  });

  test('METHOD=NONE 不算加密', () {
    const text = '#EXTM3U\n'
        '#EXT-X-KEY:METHOD=NONE\n'
        '#EXTINF:4.0,\n'
        'seg.ts\n'
        '#EXT-X-ENDLIST\n';
    final m = parseMediaPlaylist(text, 'https://x/a.m3u8');
    expect(m!.encrypted, isFalse);
    expect(m.segments.single.keyMethod, 'NONE');
  });

  test('主播放列表/非 HLS 返回 null', () {
    expect(parseMediaPlaylist('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n', 'https://x/'), isNull);
    expect(parseMediaPlaylist('<html>not hls</html>', 'https://x/'), isNull);
  });
}
