import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/aes128.dart';
import '../core/hls.dart' show parseHlsPlaylist;
import '../models/models.dart' show fnv1a;

/// 边看边缓存的本地代理(「网络时好时坏」的解法)。
///
/// 原理:mpv 不再直连网络,播放 `http://127.0.0.1:<port>/pl?u=<上游地址>`;
/// 代理把播放列表里的分片地址改写成走自己,分片「先落盘、再回给 mpv」。
/// 盘上已有的分片直接本地回 —— **断网也能继续播已缓存的部分**;
/// 上游拉取走我们选定的请求头(UA/Referer 档位),不受 mpv 默认头影响。
///
/// **架构(2026-12-17 重写):所有工作跑在后台 isolate。** 第一版跑在 UI
/// 线程上,每段视频的 HTTP 拉取/AES 解密/磁盘读写都抢 UI 时间片,
/// 表现就是「画面一卡一卡」——这是那次回归的根因。现在 UI 侧只握一个
/// 轻量句柄([PlayCacheProxy]),真正的服务器、拉取、解密、预取全在
/// 子 isolate 里,UI 线程零负担。
///
/// 另两个同场修掉的问题:
/// - 每段一个新连接(每次 TCP+TLS 握手)→ 改成共享 HttpClient,
///   keep-alive 连接复用;
/// - 后台预取和 mpv 的播放拉取抢带宽 → 预取让路(有播放请求在途就
///   等),段间再留 400ms 步进,慢网下不会把播放饿着。
///
/// 覆盖范围与边界:
/// - 只对 HLS(m3u8/m3u)启用;主列表→改写各档位地址,档位列表→
///   改写分片,清晰度切换照常工作;
/// - AES-128 加密流:KEY 标签在改写时剥掉,代理解密后回**明文**分片
///   (磁盘存的也是明文;解密在子 isolate,纯 Dart 实现不再卡 UI);
/// - 直播流(无 ENDLIST)/ BYTERANGE / SAMPLE-AES:「只转发不落盘」
///   的兜底模式(KEY 地址仍改写走代理带请求头),不会播不了;
/// - #EXT-X-MAP(fMP4 初始化段)当作小分片一起缓存;
/// - 缓存落 `<support>/downloads/prefetch/`,「存储占用/清离线缓存」
///   一起管;文件名 = 上游分片 URL 哈希,重看同一集零重复下载。
///   path_provider 在子 isolate 可用(平台通道跨 isolate 转发)。
class PlayCacheProxy {
  PlayCacheProxy._(this.entryUpstream, this._iso, this._port, this._cmd,
      this._events) {
    // isolate → UI 的状态消息:上游失败/恢复(看门狗用来区分
    // 「缓存播到头等网络」和「源挂了该换源」)、isolate 死亡。
    _events.listen((m) {
      if (m is List && m.isNotEmpty) {
        if (m[0] == 'net') {
          _upstreamFailing = m[1] == true;
        } else if (m[0] == 'dead') {
          _dead = true;
        }
      }
    }, onDone: () => _dead = true);
  }

  /// 入口上游播放列表地址(构造 localUrl 用)。
  final String entryUpstream;

  final Isolate _iso;
  final int _port;
  final SendPort _cmd;
  final ReceivePort _events;

  bool _upstreamFailing = false;
  bool _dead = false;

  bool get upstreamFailing => _upstreamFailing;

  /// mpv 要播的本地地址。
  String get localUrl =>
      'http://127.0.0.1:$_port/pl?u=${Uri.encodeComponent(entryUpstream)}';

  /// 起一个代理(整个跑在后台 isolate)。失败返回 null(调用方回落
  /// 直连 —— 代理挂了绝不能连带播不了)。
  ///
  /// 注意:缓存目录路径在【UI 侧】先算好传进去 —— path_provider 走
  /// 平台通道,子 isolate 里没有 messenger,调不了;dart:io 本身
  /// (HttpServer/HttpClient/File)在子 isolate 完全可用。
  static Future<PlayCacheProxy?> start(
    String upstreamUrl,
    Map<String, String> headers, {
    int? capBytes,
  }) async {
    Isolate? iso;
    try {
      String? dirPath;
      try {
        dirPath = p.join((await getApplicationSupportDirectory()).path,
            'downloads', 'prefetch');
        await Directory(dirPath).create(recursive: true);
      } catch (_) {
        return null; // 拿不到缓存目录:不开代理,回落直连
      }
      final ready = ReceivePort();
      final events = ReceivePort();
      iso = await Isolate.spawn(
        _isolateEntry,
        _Init(ready.sendPort, events.sendPort, upstreamUrl, headers,
            capBytes ?? -1, dirPath),
        errorsAreFatal: false,
      );
      final first = await ready.first
          .timeout(const Duration(seconds: 6), onTimeout: () => null);
      if (first is! List || first.isEmpty || first[0] is! int) {
        iso.kill(priority: Isolate.immediate);
        return null;
      }
      ready.close();
      return PlayCacheProxy._(upstreamUrl, iso, first[0] as int,
          first[1] as SendPort, events);
    } catch (_) {
      iso?.kill(priority: Isolate.immediate);
      return null;
    }
  }

  /// 预热(不播放):让 isolate 拉入口列表、选最高档、注册分片并
  /// 触发后台预取。给「下一集预热」用。
  Future<void> warmUp() async {
    if (!_dead) _cmd.send(['warm']);
  }

  Future<void> stop() async {
    try {
      if (!_dead) _cmd.send(['stop']);
    } catch (_) {}
    _events.close();
    _iso.kill(priority: Isolate.immediate);
  }
}

// ---------------------------------------------------------------- isolate 侧

/// 传给子 isolate 的启动参数(全是可以跨 isolate 拷贝的纯数据)。
class _Init {
  const _Init(this.ready, this.events, this.url, this.headers, this.capBytes,
      this.dirPath);
  final SendPort ready;
  final SendPort events;
  final String url;
  final Map<String, String> headers;
  final int capBytes; // -1 = 不限
  final String dirPath; // 缓存目录(UI 侧算好,path_provider 进不了子 isolate)
}

/// 子 isolate 入口:创建服务器,回传 [port, 命令通道],然后听命令到死。
void _isolateEntry(_Init init) {
  final cmd = ReceivePort();
  _ProxyCore? core;
  try {
    core = _ProxyCore(init.url, init.headers,
        capBytes: init.capBytes < 0 ? null : init.capBytes,
        events: init.events,
        dirPath: init.dirPath);
    core.start().then((port) {
      init.ready.send([port, cmd.sendPort]);
      cmd.listen((m) {
        if (m is List && m.isNotEmpty) {
          final op = m[0];
          if (op == 'stop') {
            core?.stop();
          } else if (op == 'warm') {
            core?.warmUp();
          }
        }
      });
    }).catchError((_) {
      init.ready.send(['error']);
      init.events.send(['dead']);
    });
  } catch (_) {
    init.ready.send(['error']);
    init.events.send(['dead']);
  }
}

/// 真正的代理服务器(只在子 isolate 里存在)。
class _ProxyCore {
  _ProxyCore(this.entryUpstream, this._upstreamHeaders,
      {this.capBytes, required SendPort events, required String dirPath})
      : _events = events,
        _dirPath = dirPath;

  final String entryUpstream;
  final Map<String, String> _upstreamHeaders;
  final int? capBytes;
  final SendPort _events;
  final String _dirPath;

  HttpServer? _server;

  /// 共享 HttpClient:keep-alive 连接复用,不再每段一个新握手
  /// (第一版每段 new+forceClose,高 RTT 网络上就是「一卡一卡」)。
  HttpClient? _client;

  /// /seg/<id> → 上游信息。id 单调递增、只增不清。
  final Map<int, _SegSpec> _segs = {};
  var _nextSegId = 1;

  /// 单飞表:同一分片的「mpv 请求」和「后台预取」合并成一次上游拉取。
  final Map<String, Future<Uint8List>> _inflight = {};

  /// 密钥缓存:keyUrl → 解密器。
  final Map<String, Aes128> _keys = {};

  bool _stopped = false;

  /// 正在服务中的 mpv 请求数:后台预取见到它在途就让路,
  /// 不跟播放抢带宽。
  int _activeRequests = 0;

  /// 上游最近一次拉取是否失败。
  bool _upstreamFailing = false;

  String? _prefetchedFor;
  final DateTime _sessionStart = DateTime.now();

  static const _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  Future<int> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    unawaited(_serve());
    return server.port;
  }

  void stop() {
    _stopped = true;
    try {
      _server?.close(force: true);
    } catch (_) {}
    try {
      _client?.close(force: true);
    } catch (_) {}
  }

  Future<void> _serve() async {
    try {
      await for (final req in _server!) {
        // 每个请求独立兜错:一个分片炸了不能拖死整个代理
        unawaited(_handle(req));
      }
    } catch (_) {
      // server 关闭时到这里,正常
    }
  }

  Future<void> _handle(HttpRequest req) async {
    _activeRequests++;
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
    } finally {
      _activeRequests--;
    }
  }

  // ------------------------------------------------------------ 播放列表

  Future<void> _handlePlaylist(HttpRequest req, String upstreamUrl) async {
    final text = await _fetchText(upstreamUrl);
    if (!text.startsWith('#EXTM3U')) {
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

  /// 主列表:把每个档位的地址换成代理地址(相对地址先解析成绝对)。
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
  /// - 其它:保留 KEY 行,但 KEY 的 URI 改写走代理,分片只转发不落盘;
  /// 其余行原样保留。注册完触发「驱逐别的集」+「整集后台预取」。
  List<String> _rewriteMediaLines(String baseUrl, List<String> lines) {
    final relayOnly = lines.any((l) => l.startsWith('#EXT-X-BYTERANGE'));
    final live = !lines.any((l) => l.trim().startsWith('#EXT-X-ENDLIST'));
    final cacheable = !relayOnly && !live;

    _KeyAttr? key;
    var mediaSeq = 0;
    final out = <String>[];
    final specs = <_SegSpec>[];

    for (final raw in lines) {
      final line = raw.trim();
      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE')) {
        mediaSeq =
            int.tryParse(line.substring(line.indexOf(':') + 1).trim()) ?? 0;
        out.add(raw);
        continue;
      }
      if (line.startsWith('#EXT-X-KEY')) {
        final m = _parseKeyLine(line);
        if (m != null) {
          key = _KeyAttr(m.method,
              m.uri == null ? null : _resolve(baseUrl, m.uri!), m.iv);
        }
        if (m != null && m.method == 'AES-128' && cacheable) {
          continue; // 我们解密:整行剥掉
        }
        if (m?.uri != null) {
          final id = _nextSegId++;
          final spec = _SegSpec(
            upstreamUrl: _resolve(baseUrl, m!.uri!),
            cache: cacheable,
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
        final m = RegExp('URI="([^"]+)"').firstMatch(line);
        if (m != null) {
          final id = _nextSegId++;
          final spec = _SegSpec(
            upstreamUrl: _resolve(baseUrl, m.group(1)!),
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

    // 点播:第一次见到这份媒体列表 → ① 驱逐别的集,② 整集后台预取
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

  /// 预热:拉入口列表(主列表选最高档),注册分片并触发预取。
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

  // -------------------------------------------------------------- 分片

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
      raw = await _fetchBytes(spec.upstreamUrl);
      _netEvent(false);
    } catch (e) {
      _netEvent(true);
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
            out = raw; // 解不动:原样给,别把整集播死
          }
        }
      }
    }
    try {
      final f = await _segFile(spec.upstreamUrl);
      await f.writeAsBytes(out, flush: true);
    } catch (_) {}
    return out;
  }

  void _netEvent(bool failing) {
    if (_upstreamFailing != failing) {
      _upstreamFailing = failing;
      _events.send(['net', failing]);
    }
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

  /// 后台把整集分片顺序拉完(跳过已在盘上的)。三个让路规则,慢网
  /// 不把播放饿着(这也是「一卡一卡」的共犯之一):
  /// 1. mpv 的请求在途(_activeRequests>0)就等它清空;
  /// 2. 段间 400ms 步进;
  /// 3. 单片失败 5 秒重试 3 次再收队。
  Future<void> _prefetch(List<_SegSpec> specs) async {
    var processed = 0;
    for (final spec in specs) {
      if (_stopped) return;
      if (!spec.cache) continue;
      try {
        final f = await _segFile(spec.upstreamUrl);
        if (await f.exists() && await f.length() > 0) continue;
        // 播放请求在途:让路
        var waited = 0;
        while (_activeRequests > 0 && !_stopped && waited < 30000) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          waited += 200;
        }
        if (_stopped) return;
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
      if (capBytes != null && processed % 10 == 0) {
        try {
          if (await _dirSize() >= capBytes!) return;
        } catch (_) {}
      }
      // 步进:给播放留带宽
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }

  /// 「只保留这一集」:清掉预缓存目录里不属于当前分片集合、且早于本
  /// 会话的文件(会话内拉的其它档位留着,切回去不用重下)。
  Future<void> _evictOthers(List<_SegSpec> specs) async {
    try {
      final dir = Directory(_dirPath);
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
    } catch (_) {}
  }

  Future<int> _dirSize() async {
    var n = 0;
    final dir = Directory(_dirPath);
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

  /// 共享 HttpClient(连接复用)。单请求 20s 封顶、单响应 32MB 封顶。
  Future<Uint8List> _fetchBytes(String url) async {
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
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
  }

  // -------------------------------------------------------------- 杂项

  Future<File> _segFile(String upstreamUrl) async {
    return File(p.join(
        _dirPath, '${fnv1a(upstreamUrl).toRadixString(36)}_${upstreamUrl.length}.ts'));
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

  final String upstreamUrl;
  final bool cache;
  final String? keyMethod;
  final String? keyUrl;
  final String? keyIv;
  final int mediaSequence;
}

class _KeyAttr {
  const _KeyAttr(this.method, this.uri, this.iv);
  final String method;
  final String? uri;
  final String? iv;
}

/// 解析 #EXT-X-KEY 行的三个我们关心的属性。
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
