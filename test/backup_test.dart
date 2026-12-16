import 'package:flutter_test/flutter_test.dart';

import 'package:allvideo/data/backup.dart';
import 'package:allvideo/models/models.dart';

/// 备份 encode → tryDecode 的回环:字段一个不丢;v1 老格式兼容;
/// 不是本格式(TVBox 订阅)返回 null。
/// 纯字符串层面,不碰数据库/文件选择器。
void main() {
  test('回环:源(含原始 id/config)+ 条目 + kv 全部还原', () {
    final sources = [
      Source(
        id: 'src1',
        name: '测试源',
        kind: SourceKind.api,
        location: 'https://example.com/api.php',
        addedAt: 1700000000000,
        configJson: '{"search":"{base}?wd={query}","detail":null}',
      ),
      Source(
        id: 'src2',
        name: '播放列表',
        kind: SourceKind.m3u,
        location: 'https://example.com/list.m3u',
        addedAt: 1700000000001,
      ),
    ];
    final items = [
      MediaItem(
        id: 'src1-abc',
        title: '庆余年 · 第3集',
        mediaUrl: 'https://cdn.example.com/e3.m3u8',
        sourceId: 'src1',
        favorite: true,
        progressMs: 123456,
        durationMs: 2700000,
        lastPlayedAt: 1700000000002,
        playCount: 3,
        httpHeaders: const {'User-Agent': 'test'},
      ),
      // 没收藏没进度没播过:不该进备份(可再生)
      MediaItem(id: 'src1-xyz', title: '冷条目', mediaUrl: 'https://x/1.mp4'),
    ];
    const kv = {
      'subtitles_enabled': '1',
      'assrt_token': 'tok123',
      'llm_endpoint': 'https://llm.example/v1',
    };

    final text = SourceBackup.encode(sources, items, kv);
    final data = SourceBackup.tryDecode(text);
    expect(data, isNotNull);

    expect(data!.sources.length, 2);
    expect(data.sources[0].id, 'src1');
    expect(data.sources[0].configJson, sources[0].configJson);
    expect(data.sources[1].kind, SourceKind.m3u.name);

    expect(data.items.length, 1, reason: '无用户数据的条目不进备份');
    final it = data.items.single;
    expect(it.id, 'src1-abc');
    expect(it.favorite, isTrue);
    expect(it.progressMs, 123456);
    expect(it.durationMs, 2700000);
    expect(it.playCount, 3);
    expect(it.httpHeaders['User-Agent'], 'test');
    expect(it.sourceId, 'src1');

    expect(data.kv['assrt_token'], 'tok123');
    expect(data.kv.length, 3);
  });

  test('v1 老备份(只有源)兼容', () {
    const v1 = '{"app":"allvideo-sources-backup","version":1,'
        '"sources":[{"name":"老源","kind":"api","location":"https://old.example","config":null}]}';
    final data = SourceBackup.tryDecode(v1);
    expect(data, isNotNull);
    expect(data!.sources.single.location, 'https://old.example');
    expect(data.sources.single.id, '', reason: 'v1 没有 id 字段');
    expect(data.items, isEmpty);
    expect(data.kv, isEmpty);
  });

  test('非本格式(TVBox 订阅)返回 null', () {
    expect(SourceBackup.tryDecode('{"urls":[{"name":"x","url":"https://y"}]}'), isNull);
    expect(SourceBackup.tryDecode('不是 json'), isNull);
  });
}
