import 'dart:convert';
import 'dart:io';

import '../core/hls.dart';

/// 流清晰度探测:拉一小段播放列表文本,解析出最高档位,
/// 供「多源候选默认播最清晰的一路」和播放页「切换清晰度」使用。
///
/// 只做只读 GET,最多读 [kMaxProbeBytes] 就断开 —— 主播放列表一般不到 4KB,
/// 媒体播放列表(分片列表)可能很大,截断不影响「是不是主列表」的判断。
class StreamQuality {
  static const kMaxProbeBytes = 256 * 1024;
  static const kProbeTimeout = Duration(seconds: 8);

  StreamQuality._();

  static const _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  /// 拉取播放列表文本。失败(超时/非200/连不上)返回 null,不抛。
  static Future<String?> fetchPlaylistText(
    String url, {
    Map<String, String> headers = const {},
    Duration timeout = kProbeTimeout,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kUa);
      req.followRedirects = true;
      req.maxRedirects = 5;
      headers.forEach((k, v) => req.headers.set(k, v));
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) return null;

      final buf = StringBuffer();
      var bytes = 0;
      await for (final chunk in res.transform(const Utf8Decoder(allowMalformed: true)).timeout(timeout)) {
        buf.write(chunk);
        bytes += chunk.length;
        if (bytes >= kMaxProbeBytes) break;
      }
      return buf.toString();
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 探测一个地址的 HLS 信息。不是 HLS / 拉取失败都返回 null。
  static Future<HlsPlaylist?> probe(String url, {Map<String, String> headers = const {}}) async {
    final text = await fetchPlaylistText(url, headers: headers);
    if (text == null) return null;
    return parseHlsPlaylist(text, baseUrl: url);
  }
}

/// 按「探测到的清晰度」给候选排序,最清晰的排最前。
///
/// - 并行探测,单个失败不连坐:探测不出清晰度的候选保持原有相对顺序垫底
///   (原有顺序通常已经是「源配置顺序」,是合理的兜底);
/// - [maxProbe] 限制探测并发数,候选再多也不该把网络打满;
/// - [headersOf] 给每条候选带上它自己的请求头(直播源常有 UA/Referer 要求)。
Future<List<T>> rankByProbedQuality<T>(
  List<T> items,
  String Function(T) urlOf, {
  Map<String, String> Function(T)? headersOf,
  int maxProbe = 4,
}) async {
  if (items.length <= 1) return List.of(items);

  final probed = <int, HlsVariant?>{};
  final targets = items.take(maxProbe).toList();
  await Future.wait([
    for (var i = 0; i < targets.length; i++)
      StreamQuality.probe(
        urlOf(targets[i]),
        headers: headersOf?.call(targets[i]) ?? const {},
      ).then((pl) {
        probed[i] = pl?.best;
      }),
  ]);

  final indexed = <List<dynamic>>[
    for (var i = 0; i < items.length; i++) [i, items[i], probed[i]],
  ];
  indexed.sort((a, b) {
    final va = a[2] as HlsVariant?;
    final vb = b[2] as HlsVariant?;
    if (va == null && vb == null) return (a[0] as int).compareTo(b[0] as int);
    if (va == null) return 1;
    if (vb == null) return -1;
    final c = vb.sortScore.compareTo(va.sortScore);
    return c != 0 ? c : (a[0] as int).compareTo(b[0] as int);
  });
  return indexed.map((e) => e[1] as T).toList();
}
