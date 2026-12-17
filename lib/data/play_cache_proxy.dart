import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/aes128.dart';
import '../core/hls.dart' show HlsPlaylist, parseHlsPlaylist;
import '../models/models.dart' show fnv1a;

/// 边看边缓存的本地代理(「网络时好时坏」的解法)。
///
/// 原理:mpv 不再直连网络,播放 `http://127.0.0.1:<port>/pl?u=<上游地址>`;
/// 代理把播放列表里的分片地址改写成走自己,分片「先落盘、再回给 mpv」。
/// 盘上已有的分片直接本地回 —— **断网也能继续播已缓存的部分**;
/// 上游拉取走我们选定的请求头(UA/Referer 档位),不受 mpv 默认头影响。
///
/// 效果对齐用户原话:「我看到 1:35,断网也能看到 3:00,等下次联网继续缓存」:
/// - mpv 正常往前播 → 拉过的分片全在盘上;
/// - 媒体列表第一次被请求时,后台顺序把整集分片提前拉完
///   (单飞去重,和 mpv 自己的请求合并,不会双下载;单分片失败重试
///   3 次再放弃,网络恢复后下次进播放页自动续);
/// - 断网时 mpv 请求未缓存分片 → 上游拉取失败 → 回 503,mpv 按
///   既有重连配置等待;网络恢复即自动续上,磁盘缓存无缝接续。
///
/// 覆盖范围与边界:
/// - 只对 HLS(m3u8/m3u 地址)启用;主列表→改写各档位地址,档位列表→
///   改写分片,清晰度切换照常工作;
/// - AES-128 加密流:KEY 标签在改写时剥掉,代理解密后回**明文**分片
///   (磁盘存的也是明文)—— mpv 全程无感,离线重播不需要密钥;
///   没显式给 IV 的按 HLS 规范用分片序号(MEDIA-SEQUENCE + 出现序);
/// - 直播流(无 ENDLIST)/ BYTERANGE / SAMPLE-AES:「只转发不落盘」
///   的兜底模式(KEY 地址仍改写走代理带请求头),不会播不了;
/// - #EXT-X-MAP(fMP4 初始化段)当作小分片一起缓存;
/// - 缓存落 `<support>/downloads/prefetch/`,「存储占用/清离线缓存」
///   一起管;文件名 = 上游分片 URL 哈希,重看同一集零重复下载。
class PlayCacheProxy {
  PlayCacheProxy._(this._server, this._upstreamHeaders, this.entryUpstream,
      this.capBytes);

  final HttpServer _server;
  final Map<String, String> _upstreamHeaders;

  /// 入口上游播放列表地址(构造 localUrl 用)。
  final String entryUpstream;

  /// 预缓存体积上限(字节,null=不限)。只约束后台预取 —— mpv 播放
  /// 需要的分片照常拉,超限顶多不提前囤。
  final int? capBytes;

  /// 上游最近一次分片拉取是否失败(断网/源挂)。播放页看门狗用它
  /// 区分「缓存播到头了,等网络」和「源挂了,该换源」。
  bool _upstreamFailing = false;
  bool get upstreamFailing => _upstreamFailing;

  /// 本地分片表:/seg/<id> → 上游信息。id 单调递增、只增不清
  /// (mpv 重拉列表后用新 id,旧 id 成孤儿,无人引用)。
  final Map<int, _SegSpec> _segs = {};
  var _nextSegId = 1;

  /// 单飞表:同一分片的「mpv 请求」和「后台预取」合并成一次上游拉取。
  final Map<String, Future<Uint8List>> _inflight = {};

  /// 密钥缓存(内存):keyUrl → 解密器。
  final Map<String, Aes128> _keys = {};

  /// 后台预取停止位。
  bool _stopped = false;

  /// 后台预取已为哪份媒体列表跑过(用 分片数+首地址 指纹,避免
  /// 直播式列表刷新时反复全量扫盘)。
  String? _prefetchedFor;

  /// 本代理会话的起点。「只缓存正在播的这一集」驱逐策略的时间基准:
  /// 会话开始之前的缓存文件(= 上一集/上一次的)视为别人家的,清。
  final DateTime _sessionStart = DateTime.now();

  static const _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  /// 起一个代理。失败返回 null(调用方回落直连 —— 代理挂了绝不能
  /// 连带播不了)。
  static Future<PlayCacheProxy?> start(
    String upstreamUrl,
    Map<String, String> headers, {
    int? capBytes,
  }) async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final proxy =
          PlayCacheProxy._(server, headers, upstreamUrl, capBytes);
      unawaited(proxy._serve());
      return proxy;
    } catch (_) {
      return null;
    }
  }

  /// mpv 要播的本地地址。
  String get localUrl =>
      'http://127.0.0.1:${_server.port}/pl?u=${Uri.encodeComponent(entryUpstream)}';

  Future<void> _serve() async {
    try {
      await for (final req in _server) {
        // 每个请求独立兜错:一个分片炸了不能拖死整个代理
        unawaited(_handle(req));
      }
    } catch (_) {
      // server 关闭时到这里,正常
    }
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (path == '/pl') {
        final u = req.uri.queryParameters['u'];
        if (u == null || u.isEmpty) {
          _text(req, 400, 'missing u');
          return;
        }
        await _handlePlaylist(req, u);
        return;
      }
      if (path.startsWith('/seg/')) {
        final id = int.tryParse(path.substring(5));
        final spec = id == null ? null : _segs[id];
        if (spec == null) {
          _text(req, 404, 'unknown segment');
          return;
        }
        final bytes = await _ensureSegment(spec);
        req.response.statusCode = 200;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
        req.response.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
        return;
      }
      _text(req, 404, 'not found: $path');
    } catch (_) {
      // 上游拉不到(断网)/超时:回 503,mpv 按重连配置等待重试
      try {
        _text(req, 503, 'upstream unavailable');
      } catch (_) {}
    }
  }

  // ------------------------------------------------------------ 播放列表

  Future<void> _handlePlaylist(HttpRequest req, String upstreamUrl) async {
    final text = await _fetchText(upstreamUrl);
    if (!text.startsWith('#EXTM3U')) {
      // 不是 HLS:原样转发(理论上走不到,调用方已按扩展名过滤)
      _text(req, 200, text, mime: 'application/vnd.apple.mpegurl');
      return;
    }

    final lines = text.split(RegExp(r'\r?\n'));
    if (lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'))) {
      _rewriteMaster(req, upstreamUrl, lines);
      return;
    }
    final out = _rewriteMediaLines(upstreamUrl, lines);
    _text(req, 200, '${out.join('\n')}\n',
        mime: 'application/vnd.apple.mpegurl');
  }

  /// 主列表:把每个档位的地址换成代理地址(相对地址先解析成绝对),
  /// 其它行原样保留。
  void _rewriteMaster(HttpRequest req, String baseUrl, List<String> lines) {
    final out = <String>[];
    var pendingStreamInf = false;
    for (final raw in lines) {
      final line = raw.trim();
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        pendingStreamInf = true;
        out.add(raw);
        continue;
      }
      if (line.isEmpty || line.startsWith('#')) {
        out.add(raw);
        continue;
      }
      if (pendingStreamInf) {
        final abs = _resolve(baseUrl, line);
        out.add('/pl?u=${Uri.encodeComponent(abs)}');
        pendingStreamInf = false;
      } else {
        out.add(raw);
      }
    }
    _text(req, 200, '${out.join('\n')}\n',
        mime: 'application/vnd.apple.mpegurl');
  }

  /// 媒体列表:分片换成 /seg/<id>;模式判定:
  /// - decrypt 模式(cache && AES-128):剥掉 KEY 行,分片解密后回明文;
  /// - 其它(KEY 非 AES-128 / 直播 / BYTERANGE):保留 KEY 行,但把
  ///   KEY 的 URI 改写走代理(带我们的请求头),分片只转发不落盘;
  /// 其余行(EXTINF/ENDLIST/MEDIA-SEQUENCE…)原样保留 —— 直播的
  /// 周期刷新语义不受影响。
  ///
  /// 纯注册+改写、返回改写后的行(不碰 HTTP,[warmUp] 也复用);
  /// 注册完触发「驱逐别的集」+「整集后台预取」。
  List<String> _rewriteMediaLines(String baseUrl, List<String> lines) {
    final relayOnly = lines.any((l) => l.startsWith('#EXT-X-BYTERANGE'));
    final live = !lines.any((l) => l.trim().startsWith('#EXT-X-ENDLIST'));
    final cacheable = !relayOnly && !live;

    // 当前生效的 KEY 属性(对后续分片生效,直到下一条 KEY)
    _KeyAttr? key;
    var mediaSeq = 0;
    final out = <String>[];
    final specs = <_SegSpec>[];

    for (final raw in lines) {
      final line = raw.trim();
      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE')) {
        mediaSeq = int.tryParse(line.substring(line.indexOf(':') + 1).trim()) ?? 0;
        out.add(raw);
        continue;
      }
      if (line.startsWith('#EXT-X-KEY')) {
        final m = _parseKeyLine(line);
        if (m != null) {
          // 密钥地址同样可能是相对路径,捕获时就解析成绝对
          key = _KeyAttr(m.method,
              m.uri == null ? null : _resolve(baseUrl, m.uri!), m.iv);
        }
        if (m != null && m.method == 'AES-128' && cacheable) {
          // 我们解密:整行剥掉,分片以明文回
          continue;
        }
        // 保留行,但密钥地址换走代理(16 字节的小分片,顺便落盘)
        if (m?.uri != null) {
          final abs = _resolve(baseUrl, m!.uri!);
          final id = _nextSegId++;
          final spec = _SegSpec(
            upstreamUrl: abs,
            cache: cacheable,
            mediaSequence: 0,
          );
          _segs[id] = spec;
          specs.add(spec);
          out.add(line.replaceFirst('URI="${m.uri}"', 'URI="/seg/$id"'));
        } else {
          out.add(raw);
        }
        continue;
      }
      if (line.startsWith('#EXT-X-MAP')) {
        // fMP4 的初始化段:当作小分片一起缓存,其它属性原样
        final m = RegExp('URI="([^"]+)"').firstMatch(line);
        if (m != null) {
          final abs = _resolve(baseUrl, m.group(1)!);
          final id = _nextSegId++;
          final spec = _SegSpec(
            upstreamUrl: abs,
            cache: cacheable,
            keyMethod: key?.method,
            keyUrl: key?.uri,
            keyIv: key?.iv,
            mediaSequence: mediaSeq,
          );
          _segs[id] = spec;
          specs.add(spec);
          out.add(line.replaceFirst(m.group(0)!, 'URI="/seg/$id"'));
        } else {
          out.add(raw);
        }
        continue;
      }
      if (line.isEmpty || line.startsWith('#')) {
        out.add(raw);
        continue;
      }
      // 裸 URI 行 = 分片(相对地址先解析成绝对;序号跟 MEDIA-SEQUENCE 递增)
      final id = _nextSegId++;
      final spec = _SegSpec(
        upstreamUrl: _resolve(baseUrl, line),
        cache: cacheable,
        keyMethod: key?.method,
        keyUrl: key?.uri,
        keyIv: key?.iv,
        mediaSequence: mediaSeq++,
      );
      _segs[id] = spec;
      specs.add(spec);
      out.add('/seg/$id');
    }

    // 点播:第一次见到这份媒体列表 → ① 驱逐别的集的旧缓存
    // (用户口径:只缓存正在播的这一集),② 启动整集后台预取
    if (cacheable && specs.isNotEmpty) {
      final firstPlaylist = _prefetchedFor == null;
      final fp = _fingerprint(specs);
      if (_prefetchedFor != fp) {
        _prefetchedFor = fp;
        if (firstPlaylist) unawaited(_evictOthers(specs));
        unawaited(_prefetch(specs));
      }
    }
    return out;
  }

  /// 预热(不播放):拉入口列表(主列表选最高档,和 mpv 默认一致),
  /// 把媒体列表的分片注册进本代理并触发后台预取。给播放页的
  /// 「下一集预热」用 —— 本集尾声调用,切到下一集时第一批分片
  /// 已在盘上,起播和断网衔接都顺。失败静默:预热是锦上添花。
  Future<void> warmUp() async {
    try {
      var text = await _fetchText(entryUpstream);
      if (!text.startsWith('#EXTM3U')) return;
      var lines = text.split(RegExp(r'\r?\n'));
      if (lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'))) {
        final pl = parseHlsPlaylist(text, baseUrl: entryUpstream);
        final best = pl?.best;
        if (best == null) return;
        text = await _fetchText(best.url);
        if (!text.startsWith('#EXTM3U')) return;
        lines = text.split(RegExp(r'\r?\n'));
      }
      _rewriteMediaLines(entryUpstream, lines);
    } catch (_) {
      // 预热失败不影响任何主流程
    }
  }

  /// 「只保留这一集」:清掉预缓存目录里不属于当前分片集合、且早于本
  /// 会话的文件。时间条件兜底切档位的场景 —— 本会话刚拉的其它档位
  /// 分片留着,切回去不用重下;上一集/上次的旧缓存全清。
  Future<void> _evictOthers(List<_SegSpec> specs) async {
    try {
      final dir = await _prefetchDir();
      if (!await dir.exists()) return;
      final keep = <String>{};
      for (final s in specs) {
        keep.add((await _segFile(s.upstreamUrl)).path);
      }
      await for (final e in dir.list()) {
        if (e is! File) continue;
        if (keep.contains(e.path)) continue;
        try {
          final mtime = await e.lastModified();
          if (mtime.isAfter(_sessionStart)) continue;
          await e.delete();
        } catch (_) {}
      }
    } catch (_) {
      // 驱逐失败不影响播放
    }
  }

  // -------------------------------------------------------------- 分片

  /// 拿到分片字节:盘上命中直接回;没有就上游拉(单飞去重),
  /// 加密流解密后**以明文**落盘+返回。
  Future<Uint8List> _ensureSegment(_SegSpec spec) async {
    if (!spec.cache) {
      return _fetchBytes(spec.upstreamUrl);
    }
    final f = await _segFile(spec.upstreamUrl);
    if (await f.exists() && await f.length() > 0) {
      return f.readAsBytes();
    }
    final running = _inflight[spec.upstreamUrl];
    if (running != null) return running;
    final fut = _downloadSegment(spec);
    _inflight[spec.upstreamUrl] = fut;
    try {
      return await fut;
    } finally {
      _inflight.remove(spec.upstreamUrl);
    }
  }

  Future<Uint8List> _downloadSegment(_SegSpec spec) async {
    Uint8List raw;
    try {
      raw = await _fetchBytes(spec.upstreamUrl); // 失败向上抛 → 503
      _upstreamFailing = false;
    } catch (e) {
      _upstreamFailing = true;
      rethrow;
    }
    var out = raw;
    if (spec.keyMethod == 'AES-128') {
      final keyUrl = spec.keyUrl;
      if (keyUrl != null) {
        final aes = await _keyFor(keyUrl);
        if (aes != null) {
          try {
            out = aes.decryptCbc(raw, _ivOf(spec));
          } catch (_) {
            out = raw; // 解不动(长度不对/密钥换过):原样给,别把整集播死
          }
        }
      }
    }
    // 明文落盘
    try {
      final f = await _segFile(spec.upstreamUrl);
      await f.writeAsBytes(out, flush: true);
    } catch (_) {}
    return out;
  }

  Future<Aes128?> _keyFor(String keyUrl) async {
    final hit = _keys[keyUrl];
    if (hit != null) return hit;
    try {
      final bytes = await _fetchBytes(keyUrl);
      if (bytes.length != 16) return null;
      final aes = Aes128(bytes);
      _keys[keyUrl] = aes;
      return aes;
    } catch (_) {
      return null;
    }
  }

  /// 分片 IV:KEY 给了 IV 属性用之;没给按 HLS 规范用分片序号
  /// (MEDIA-SEQUENCE 起始 + 出现序)的 16 字节大端。
  List<int> _ivOf(_SegSpec spec) {
    final raw = spec.keyIv;
    if (raw != null && raw.length > 2) {
      final hex =
          raw.startsWith('0x') || raw.startsWith('0X') ? raw.substring(2) : raw;
      if (hex.length == 32) {
        final iv = <int>[];
        for (var i = 0; i < 16; i++) {
          final b = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
          if (b == null) return _seqIv(spec.mediaSequence);
          iv.add(b);
        }
        return iv;
      }
    }
    return _seqIv(spec.mediaSequence);
  }

  static List<int> _seqIv(int seq) {
    final iv = List<int>.filled(16, 0);
    var v = seq;
    for (var i = 15; i >= 0; i--) {
      iv[i] = v & 0xff;
      v >>= 8;
    }
    return iv;
  }

  // -------------------------------------------------------------- 预取

  /// 后台把整集分片顺序拉完(跳过已在盘上的)。和 mpv 的即时请求走
  /// 同一个单飞,不会双下载;单分片失败间隔 5 秒重试 3 次,还失败
  /// 就收队(网络恢复后,下次进播放页会自动续 —— 已缓存的都在盘上)。
  /// [capBytes] 体积上限只管这里:超了就停止提前囤,播放不受影响。
  Future<void> _prefetch(List<_SegSpec> specs) async {
    var processed = 0;
    for (final spec in specs) {
      if (_stopped) return;
      if (!spec.cache) continue;
      try {
        final f = await _segFile(spec.upstreamUrl);
        if (await f.exists() && await f.length() > 0) continue;
        await _ensureSegment(spec);
      } catch (_) {
        var ok = false;
        for (var attempt = 0; attempt < 3 && !ok && !_stopped; attempt++) {
          await Future<void>.delayed(const Duration(seconds: 5));
          try {
            await _ensureSegment(spec);
            ok = true;
          } catch (_) {}
        }
        if (!ok) return;
      }
      processed++;
      // 每 10 片查一次体积:超限收队(每片都查太浪费)
      if (capBytes != null && processed % 10 == 0) {
        try {
          if (await _dirSize() >= capBytes!) return;
        } catch (_) {}
      }
    }
  }

  Future<int> _dirSize() async {
    var n = 0;
    final dir = await _prefetchDir();
    if (!await dir.exists()) return 0;
    await for (final e in dir.list()) {
      if (e is File) n += await e.length();
    }
    return n;
  }

  // -------------------------------------------------------------- 上游拉取

  Future<String> _fetchText(String url) async {
    return utf8.decode(await _fetchBytes(url), allowMalformed: true);
  }

  Future<Uint8List> _fetchBytes(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kUa);
      _upstreamHeaders.forEach((k, v) => req.headers.set(k, v));
      req.followRedirects = true;
      req.maxRedirects = 5;
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final c in res) {
        bytes.add(c);
        if (bytes.length > 32 * 1024 * 1024) {
          throw const HttpException('响应体过大');
        }
      }
      return bytes.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  // -------------------------------------------------------------- 杂项

  Future<File> _segFile(String upstreamUrl) async {
    final dir = await _prefetchDir();
    return File(p.join(
        dir.path, '${fnv1a(upstreamUrl).toRadixString(36)}_${upstreamUrl.length}.ts'));
  }

  static Future<Directory> _prefetchDir() async {
    final dir = Directory(p.join(
        (await getApplicationSupportDirectory()).path, 'downloads', 'prefetch'));
    await dir.create(recursive: true);
    return dir;
  }

  static String _resolve(String base, String uri) {
    if (uri.startsWith('http://') || uri.startsWith('https://')) return uri;
    try {
      return Uri.parse(base).resolve(uri).toString();
    } catch (_) {
      return uri;
    }
  }

  static String _fingerprint(List<_SegSpec> specs) =>
      specs.isEmpty ? '' : '${specs.length}:${specs.first.upstreamUrl}';

  static void _text(HttpRequest req, int status, String body, {String? mime}) {
    req.response.statusCode = status;
    req.response.headers.set(
        HttpHeaders.contentTypeHeader, mime ?? 'text/plain; charset=utf-8');
    req.response.add(utf8.encode(body));
    unawaited(req.response.close());
  }

  Future<void> stop() async {
    _stopped = true;
    try {
      await _server.close(force: true);
    } catch (_) {}
  }
}

class _SegSpec {
  const _SegSpec({
    required this.upstreamUrl,
    required this.cache,
    this.keyMethod,
    this.keyUrl,
    this.keyIv,
    this.mediaSequence = 0,
  });

  /// 上游分片地址。媒体列表里可能是相对路径 —— 改写前统一解析成绝对。
  final String upstreamUrl;

  /// 是否落盘(点播=true;直播/BYTERANGE 只转发)。
  final bool cache;

  final String? keyMethod;
  final String? keyUrl;
  final String? keyIv;

  /// 分片序号(默认 IV 用)。
  final int mediaSequence;
}

class _KeyAttr {
  const _KeyAttr(this.method, this.uri, this.iv);
  final String method;
  final String? uri;
  final String? iv;
}

/// 解析 #EXT-X-KEY 行的三个我们关心的属性。属性顺序/引号都可能变,
/// 逐属性正则比一刀切稳。
_KeyAttr? _parseKeyLine(String line) {
  final m = RegExp(r'METHOD=([A-Za-z0-9-]+)').firstMatch(line);
  if (m == null) return null;
  final method = m.group(1)!;
  String? uri;
  final um = RegExp(r'URI="([^"]+)"').firstMatch(line);
  if (um != null) uri = um.group(1);
  String? iv;
  final im = RegExp(r'IV=0[xX]([0-9a-fA-F]+)').firstMatch(line);
  if (im != null) iv = '0x${im.group(1)}';
  return _KeyAttr(method, uri, iv);
}
