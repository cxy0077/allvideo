import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';

import '../models/api_source.dart';
import '../models/models.dart';

/// 源备份:把配好的源和用户数据(收藏/进度/播放历史)导出成一个 JSON 文件,
/// 重装 App 后导入它一键恢复。
///
/// 为什么需要:库(SQLite)在 App 私有目录,卸载/重装即清空,手动攒的源
/// 和看剧进度全丢;备份文件放在公共存储(下载目录)或用户自己留存的
/// 地方,是跨重装唯一可靠的携带方式。
///
/// v2:除源配置外还带「有用户数据」的条目(收藏过/有进度/播过)——
/// 没动过的条目是可再生数据(源恢复后重新导入就有),塞进备份只会
/// 把文件撑到几十 MB;收藏和进度丢了才真肉疼。
class BackupSource {
  const BackupSource({
    required this.id,
    required this.name,
    required this.kind,
    required this.location,
    required this.addedAt,
    this.configJson,
  });

  /// 源的原始 id。恢复时按它原样插回,备份里的条目才能挂回原源。
  /// v1 老备份没有这个字段(空串),恢复时现场生成新 id。
  final String id;

  final String name;

  /// SourceKind 的 name(api / m3u / folder)。folder 恢复时跳过(路径是设备相关的)。
  final String kind;
  final String location;
  final int addedAt;
  final String? configJson;

  Map<String, Object?> toJson() => {
        'id': id,
        'name': name,
        'kind': kind,
        'location': location,
        'added_at': addedAt,
        'config': configJson,
      };

  factory BackupSource.fromJson(Map m) => BackupSource(
        id: (m['id'] ?? '').toString(),
        name: (m['name'] ?? '').toString(),
        kind: (m['kind'] ?? SourceKind.api.name).toString(),
        location: (m['location'] ?? '').toString(),
        addedAt: (m['added_at'] is int) ? m['added_at'] as int : 0,
        configJson: m['config'] as String?,
      );
}

/// 一份备份文件解析出来的东西:v1 只有源,v2 还带条目。
class BackupData {
  const BackupData({required this.sources, this.items = const []});
  final List<BackupSource> sources;
  final List<MediaItem> items;
}

class SourceBackup {
  SourceBackup._();

  /// 格式标记:导入时靠它区分「AllVideo 源备份」和 TVBox 订阅。
  static const marker = 'allvideo-sources-backup';

  static String encode(List<Source> sources, List<MediaItem> items) =>
      const JsonEncoder.withIndent('  ').convert({
        'app': marker,
        'version': 2,
        'exported_at': DateTime.now().toIso8601String(),
        'sources': [
          for (final s in sources)
            BackupSource(
              id: s.id,
              name: s.name,
              kind: s.kind.name,
              location: s.location,
              addedAt: s.addedAt,
              configJson: s.configJson,
            ).toJson(),
        ],
        // 只带「有用户数据」的条目(见类注释);toMap 的字段足够原样恢复。
        'items': [
          for (final it in items)
            if (it.favorite || it.progressMs > 0 || it.lastPlayedAt != null) it.toMap(),
        ],
      });

  /// 不是本格式(比如 TVBox 订阅)返回 null,调用方转其它导入流程。
  /// v1 老备份(只有源)也认:items 为空列表。
  static BackupData? tryDecode(String text) {
    try {
      final m = jsonDecode(text);
      if (m is! Map || m['app'] != marker) return null;
      final list = m['sources'];
      if (list is! List) return null;
      final sources = [for (final e in list) if (e is Map) BackupSource.fromJson(e)];
      var items = const <MediaItem>[];
      final rawItems = m['items'];
      if (rawItems is List) {
        items = [
          for (final e in rawItems)
            if (e is Map)
              MediaItem.fromMap(e.map((k, v) => MapEntry(k.toString(), v))),
        ];
      }
      return BackupData(sources: sources, items: items);
    } catch (_) {
      return null;
    }
  }

  /// 让用户挑一个本地备份文件。
  /// Android 走 SAF,withData 直接拿字节 —— 绕过 scoped storage 下
  /// 「SAF 路径不是 POSIX 路径、File 读不了」的坑;桌面端有真实路径走 File。
  static Future<String?> pickBackupText() async {
    try {
      final r = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json', 'txt'],
        withData: true,
      );
      if (r == null || r.files.isEmpty) return null;
      final f = r.files.first;
      if (f.bytes != null) return utf8.decode(f.bytes!, allowMalformed: true);
      final p = f.path;
      if (p == null) return null;
      return await File(p).readAsString();
    } catch (_) {
      return null;
    }
  }

  /// 试着落盘:桌面端是原生保存对话框,返回路径后自己写文件;
  /// Android 是 SAF「创建文档」—— file_picker 的 saveFile 在移动端
  /// 【必须传 bytes】(否则直接抛 ArgumentError),内容由插件经
  /// contentResolver 写进用户选的位置,返回值只是展示用的伪路径
  /// (Downloads/<名字>,拿 File 写会失败,千万别当真)。
  /// iOS 的原生侧没实现 save → 异常 → 返回 null 回落剪贴板。
  /// 返回:Android=展示用路径,桌面=真实路径;用户取消/不支持返回 null。
  static Future<String?> saveToDisk(String json) async {
    try {
      final path = await FilePicker.platform.saveFile(
        fileName: 'allvideo-sources-backup.json',
        type: FileType.custom,
        allowedExtensions: const ['json'],
        bytes: utf8.encode(json),
      );
      if (path == null) return null;
      if (Platform.isAndroid) return path; // SAF 已写入,伪路径不可再写
      final out = path.toLowerCase().endsWith('.json') ? path : '$path.json';
      await File(out).writeAsString(json);
      return out;
    } catch (_) {
      return null;
    }
  }
}
