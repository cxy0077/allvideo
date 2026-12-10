import 'dart:convert';
import 'dart:math';

enum SourceKind {
  m3u('播放列表', 'M3U / M3U8 / TXT'),
  folder('本地文件夹', '扫描目录下的视频文件'),
  api('API 源', '自定义 JSON 接口');

  const SourceKind(this.label, this.hint);
  final String label;
  final String hint;

  static SourceKind parse(String? v) =>
      SourceKind.values.firstWhere((k) => k.name == v, orElse: () => SourceKind.m3u);
}

/// 一个「源」：M3U 播放列表地址，或一个被扫描的本地文件夹。
class Source {
  const Source({
    required this.id,
    required this.name,
    required this.kind,
    required this.location,
    required this.addedAt,
    this.updatedAt,
    this.itemCount = 0,
    this.configJson,
  });

  final String id;
  final String name;
  final SourceKind kind;

  /// M3U 是 URL 或本地路径；folder 是目录绝对路径。
  final String location;
  final int addedAt;
  final int? updatedAt;
  final int itemCount;

  /// 仅 api 源使用：[ApiSourceConfig] 的 JSON。其它类型为 null。
  final String? configJson;

  Source copyWith({String? name, int? updatedAt, int? itemCount}) => Source(
        id: id,
        name: name ?? this.name,
        kind: kind,
        location: location,
        addedAt: addedAt,
        updatedAt: updatedAt ?? this.updatedAt,
        itemCount: itemCount ?? this.itemCount,
        configJson: configJson,
      );

  Map<String, Object?> toMap() => {
        'id': id,
        'name': name,
        'kind': kind.name,
        'location': location,
        'added_at': addedAt,
        'updated_at': updatedAt,
        'config': configJson,
      };

  factory Source.fromMap(Map<String, Object?> m, {int itemCount = 0}) => Source(
        id: m['id'] as String,
        name: m['name'] as String,
        kind: SourceKind.parse(m['kind'] as String?),
        location: m['location'] as String,
        addedAt: (m['added_at'] as int?) ?? 0,
        updatedAt: m['updated_at'] as int?,
        itemCount: itemCount,
        configJson: m['config'] as String?,
      );
}

/// 一条可播放的媒体。可能来自播放列表，也可能是本地扫描出来的文件。
class MediaItem {
  const MediaItem({
    required this.id,
    required this.title,
    required this.mediaUrl,
    this.sourceId,
    this.posterUrl,
    this.groupTitle,
    this.durationHint = -1,
    this.addedAt = 0,
    this.favorite = false,
    this.progressMs = 0,
    this.durationMs = 0,
    this.lastPlayedAt,
    this.playCount = 0,
    this.httpHeaders = const {},
  });

  final String id;
  final String title;

  /// 直接交给 mpv 的字符串：http(s):// 、file:// 、或本地绝对路径。
  final String mediaUrl;

  final String? sourceId;
  final String? posterUrl;
  final String? groupTitle;

  /// EXTINF 里声明的秒数，-1 表示未知。仅作参考，真实时长以解码为准。
  final int durationHint;

  final int addedAt;
  final bool favorite;
  final int progressMs;
  final int durationMs;
  final int? lastPlayedAt;
  final int playCount;

  /// 从 `#EXTVLCOPT:http-user-agent=` 之类的指令里解析出来的请求头。
  /// 很多直播源不带 UA 就直接 403，所以这个字段是必需的。
  final Map<String, String> httpHeaders;

  bool get hasProgress => progressMs > 0 && durationMs > 0;

  /// 是否已经看到接近结尾，用于「继续观看」过滤。
  bool get isFinished {
    if (!hasProgress) return false;
    return progressMs / durationMs >= 0.97;
  }

  double get progressRatio => hasProgress ? (progressMs / durationMs).clamp(0.0, 1.0) : 0.0;

  MediaItem copyWith({
    bool? favorite,
    int? progressMs,
    int? durationMs,
    int? lastPlayedAt,
    int? playCount,
  }) =>
      MediaItem(
        id: id,
        title: title,
        mediaUrl: mediaUrl,
        sourceId: sourceId,
        posterUrl: posterUrl,
        groupTitle: groupTitle,
        durationHint: durationHint,
        addedAt: addedAt,
        favorite: favorite ?? this.favorite,
        progressMs: progressMs ?? this.progressMs,
        durationMs: durationMs ?? this.durationMs,
        lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
        playCount: playCount ?? this.playCount,
        httpHeaders: httpHeaders,
      );

  Map<String, Object?> toMap() => {
        'id': id,
        'source_id': sourceId,
        'title': title,
        'media_url': mediaUrl,
        'poster_url': posterUrl,
        'group_title': groupTitle,
        'duration_hint': durationHint,
        'added_at': addedAt,
        'favorite': favorite ? 1 : 0,
        'progress_ms': progressMs,
        'duration_ms': durationMs,
        'last_played_at': lastPlayedAt,
        'play_count': playCount,
        'http_headers': httpHeaders.isEmpty ? null : jsonEncode(httpHeaders),
      };

  factory MediaItem.fromMap(Map<String, Object?> m) => MediaItem(
        id: m['id'] as String,
        sourceId: m['source_id'] as String?,
        title: (m['title'] as String?) ?? '未命名',
        mediaUrl: (m['media_url'] as String?) ?? '',
        posterUrl: m['poster_url'] as String?,
        groupTitle: m['group_title'] as String?,
        durationHint: (m['duration_hint'] as int?) ?? -1,
        addedAt: (m['added_at'] as int?) ?? 0,
        favorite: ((m['favorite'] as int?) ?? 0) == 1,
        progressMs: (m['progress_ms'] as int?) ?? 0,
        durationMs: (m['duration_ms'] as int?) ?? 0,
        lastPlayedAt: m['last_played_at'] as int?,
        playCount: (m['play_count'] as int?) ?? 0,
        httpHeaders: _decodeHeaders(m['http_headers'] as String?),
      );

  static Map<String, String> _decodeHeaders(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {
      // 存坏了就当没有，不该让整个列表读不出来
    }
    return const {};
  }
}

/// FNV-1a，用来给「同一个源里的同一个地址」算出稳定 ID，重复导入时不会翻倍。
int fnv1a(String s) {
  var h = 0x811c9dc5;
  for (final c in s.codeUnits) {
    h ^= c & 0xff;
    h = (h * 0x01000193) & 0xffffffff;
  }
  return h;
}

/// 稳定 ID：同源同址永远得到同一个值。
String stableItemId(String sourceId, String url) {
  final prefix = sourceId.length > 6 ? sourceId.substring(0, 6) : sourceId;
  return '$prefix-${fnv1a('$sourceId|$url').toRadixString(36)}';
}

String newId() {
  final now = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final rnd = Random().nextInt(0xffffff).toRadixString(36);
  return '$now$rnd';
}
