/// HLS 播放列表解析:区分「主播放列表(多清晰度)」和「媒体播放列表(分片)」,
/// 并把主列表里的各档清晰度抽成 [HlsVariant]。
///
/// 用途:
/// - 多源候选里挑「清晰度最高」的一路播放(浏览/分类页);
/// - 播放中切换清晰度(播放页列出各档,重开对应档位地址)。
///
/// 纯字符串解析,不发网络请求 —— 网络部分在 data/quality.dart。
library;

class HlsVariant {
  const HlsVariant({
    required this.url,
    this.bandwidth,
    this.averageBandwidth,
    this.width,
    this.height,
    this.codecs,
  });

  /// 已按主列表地址解析成绝对地址(主列表里的 URI 允许是相对路径)。
  final String url;

  /// BANDWIDTH(峰值 bit/s)与 AVERAGE-BANDWIDTH,可能缺席。
  final int? bandwidth;
  final int? averageBandwidth;

  /// RESOLUTION=WxH,可能缺席(纯音频档就没有)。
  final int? width;
  final int? height;

  final String? codecs;

  /// 排序权重:先比高度,再比带宽。缺分辨率的档永远排在有的后面。
  int get sortScore => (height ?? 0) * 10000000 + (bandwidth ?? 0) ~/ 1000;

  /// 人话清晰度:优先按分辨率,没有分辨率按带宽估算。
  String get qualityLabel {
    final h = height;
    if (h != null && h > 0) {
      if (h >= 2000) return '4K';
      if (h >= 1400) return '2K';
      if (h >= 1000) return '1080P';
      if (h >= 700) return '720P';
      if (h >= 500) return '576P';
      if (h >= 350) return '480P';
      return '${h}P';
    }
    final b = bandwidth ?? 0;
    if (b >= 8000000) return '4K';
    if (b >= 4000000) return '1080P';
    if (b >= 1800000) return '720P';
    if (b > 0) return '标清';
    return '未知';
  }
}

class HlsPlaylist {
  const HlsPlaylist({required this.isMaster, this.variants = const []});

  /// true = 主播放列表(#EXT-X-STREAM-INF,多清晰度入口);
  /// false = 媒体播放列表(#EXTINF 分片,单清晰度,不可再切)。
  final bool isMaster;
  final List<HlsVariant> variants;

  /// 多清晰度才有切换的意义。
  bool get canSwitchQuality => isMaster && variants.length > 1;

  HlsVariant? get best => variants.isEmpty
      ? null
      : variants.reduce((a, b) => a.sortScore >= b.sortScore ? a : b);
}

/// 解析 m3u8 文本。不是 HLS(没有 #EXTM3U 头)返回 null。
/// [baseUrl] 是这份播放列表自己的地址,用来把相对 URI 解析成绝对地址;
/// 拿不到就原样返回(绝对 URI 不受影响)。
HlsPlaylist? parseHlsPlaylist(String text, {String? baseUrl}) {
  final t = text.trim();
  if (!t.startsWith('#EXTM3U')) return null;

  final lines = t.split(RegExp(r'\r?\n'));
  final variants = <HlsVariant>[];
  var isMaster = false;

  String? pendingAttrs;
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;

    if (line.startsWith('#EXT-X-STREAM-INF')) {
      isMaster = true;
      pendingAttrs = line;
      continue;
    }
    if (line.startsWith('#')) continue;

    // 非注释行 = 上一个 STREAM-INF 的档位地址(主列表),
    // 或分片地址(媒体列表,这里不收集)。
    if (pendingAttrs != null) {
      final v = _parseStreamInf(pendingAttrs, line, baseUrl);
      if (v != null) variants.add(v);
      pendingAttrs = null;
    }
  }

  return HlsPlaylist(isMaster: isMaster, variants: variants);
}

HlsVariant? _parseStreamInf(String attrLine, String uri, String? baseUrl) {
  if (uri.isEmpty) return null;
  final resolved = _resolveUri(uri, baseUrl);

  // 属性段是 `#EXT-X-STREAM-INF:K=V,K2="V2"...`,引号里可能含逗号(CODECS)。
  final attrs = _splitAttributes(attrLine.substring(attrLine.indexOf(':') + 1));

  return HlsVariant(
    url: resolved,
    bandwidth: int.tryParse(attrs['BANDWIDTH'] ?? ''),
    averageBandwidth: int.tryParse(attrs['AVERAGE-BANDWIDTH'] ?? ''),
    width: _resolutionPart(attrs['RESOLUTION'], 0),
    height: _resolutionPart(attrs['RESOLUTION'], 1),
    codecs: attrs['CODECS'],
  );
}

/// 按「引号外逗号」切属性串,返回大写键 -> 去引号值。
Map<String, String> _splitAttributes(String s) {
  final out = <String, String>{};
  final buf = StringBuffer();
  var inQuotes = false;
  final parts = <String>[];
  for (final c in s.split('')) {
    if (c == '"') {
      inQuotes = !inQuotes;
      buf.write(c);
    } else if (c == ',' && !inQuotes) {
      parts.add(buf.toString());
      buf.clear();
    } else {
      buf.write(c);
    }
  }
  if (buf.isNotEmpty) parts.add(buf.toString());

  for (final p in parts) {
    final eq = p.indexOf('=');
    if (eq <= 0) continue;
    final k = p.substring(0, eq).trim().toUpperCase();
    var v = p.substring(eq + 1).trim();
    if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
      v = v.substring(1, v.length - 1);
    }
    out[k] = v;
  }
  return out;
}

int? _resolutionPart(String? res, int index) {
  if (res == null) return null;
  final parts = res.split('x');
  if (parts.length != 2) return null;
  return int.tryParse(parts[index].trim());
}

// ------------------------------------------------------------ 媒体播放列表

/// 媒体播放列表里的一个分片。key 三件套(method/url/iv)继承自它前面
/// 最近的 #EXT-X-KEY;mediaSequence 是这一片的序号(默认 IV 要用)。
class HlsSegment {
  const HlsSegment({
    required this.url,
    required this.mediaSequence,
    this.durationSec,
    this.keyMethod,
    this.keyUrl,
    this.keyIv,
  });

  /// 已解析成绝对地址。
  final String url;

  /// #EXT-X-MEDIA-SEQUENCE 起始值 + 分片出现序。HLS 规定:KEY 没给 IV 时,
  /// 默认 IV = 这个序号的 16 字节大端表示。
  final int mediaSequence;

  final double? durationSec;

  /// 'AES-128' / 'NONE' / null(沿用之前的 KEY 或从头没有)。
  final String? keyMethod;
  final String? keyUrl;

  /// IV 属性原文(`0x...`),没给就是 null(用 mediaSequence 默认 IV)。
  final String? keyIv;
}

/// [parseMediaPlaylist] 的产物。
class HlsMedia {
  const HlsMedia({required this.segments, required this.live});
  final List<HlsSegment> segments;

  /// 没有 #EXT-X-ENDLIST = 直播。
  final bool live;

  /// 有没有加密分片(SAMPLE-AES 之外都可以离线解)。
  bool get encrypted =>
      segments.any((s) => s.keyMethod != null && s.keyMethod != 'NONE');
}

/// 解析媒体播放列表(分片清单)。不是 HLS(没有 #EXTM3U 头)或不是
/// 媒体列表(没有任何 #EXTINF)返回 null。纯本地字符串计算。
HlsMedia? parseMediaPlaylist(String text, String baseUrl) {
  final t = text.trim();
  if (!t.startsWith('#EXTM3U')) return null;

  final lines = t.split(RegExp(r'\r?\n'));
  final segs = <HlsSegment>[];
  var live = true;
  var sawExtInf = false;
  var mediaSeq = 0;
  var seqOffset = 0;
  double? pendingDur;

  // 当前生效的 KEY(对后续所有分片生效,直到下一条 KEY 标签)
  String? keyMethod;
  String? keyUrl;
  String? keyIv;

  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;

    if (line.startsWith('#EXTINF')) {
      sawExtInf = true;
      final v = line.substring(line.indexOf(':') + 1).split(',').first.trim();
      pendingDur = double.tryParse(v);
      continue;
    }
    if (line.startsWith('#EXT-X-ENDLIST')) {
      live = false;
      continue;
    }
    if (line.startsWith('#EXT-X-MEDIA-SEQUENCE')) {
      mediaSeq = int.tryParse(line.substring(line.indexOf(':') + 1).trim()) ?? 0;
      continue;
    }
    if (line.startsWith('#EXT-X-KEY')) {
      final attrs = _splitAttributes(line.substring(line.indexOf(':') + 1));
      keyMethod = attrs['METHOD'];
      final uri = attrs['URI'];
      keyUrl = uri == null || uri.isEmpty ? null : _resolveUri(uri, baseUrl);
      keyIv = attrs['IV'];
      continue;
    }
    if (line.startsWith('#')) continue;

    // 非注释行 = 分片地址(绝对或相对,统一解析成绝对)
    segs.add(HlsSegment(
      url: _resolveUri(line, baseUrl),
      mediaSequence: mediaSeq + seqOffset,
      durationSec: pendingDur,
      keyMethod: keyMethod,
      keyUrl: keyUrl,
      keyIv: keyIv,
    ));
    seqOffset++;
    pendingDur = null;
  }

  if (!sawExtInf) return null;
  return HlsMedia(segments: segs, live: live);
}

String _resolveUri(String uri, String? baseUrl) {
  if (baseUrl == null || baseUrl.isEmpty) return uri;
  if (uri.startsWith('http://') || uri.startsWith('https://')) return uri;
  try {
    return Uri.parse(baseUrl).resolve(uri).toString();
  } catch (_) {
    return uri;
  }
}
