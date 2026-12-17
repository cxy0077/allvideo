import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/aes128.dart';
import '../core/hls.dart';
import '../models/models.dart';
import 'quality.dart';
import 'repository.dart';

enum DownloadStatus { queued, downloading, done, canceled, error }

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.title,
    required this.url,
    required this.destPath,
    this.isHls = false,
    this.poster,
    this.headers = const {},
  });

  final String id;
  final String title;
  final String url;
  final String destPath;

  /// HLS 任务:received/total 计的是**分片数**,destPath 指向最终生成的
  /// 本地播放列表;分片全存在它的同名目录里。
  final bool isHls;

  /// 恢复用的条目快照(海报/请求头):重启续传时要重建 MediaItem。
  final String? poster;
  final Map<String, String> headers;

  DownloadStatus status = DownloadStatus.queued;
  int received = 0;

  /// -1 = 服务器没给 Content-Length(直链)/还没解析出分片数(HLS)
  int total = -1;
  String? error;

  /// 断点续传标记:只有重启恢复的任务置位。全新下载遇到同名文件一律
  /// 从头重下 —— 避免「对已完整的文件发 Range」这种边界。
  bool resumable = false;

  /// 注册进媒体库之后回调，让 UI 刷新（DownloadManager 自己不知道 LibraryState）
  Future<void> Function()? onRegistered;

  /// 当前这次下载的流完成信号。cancel() 要靠它把悬在 await 上的 _run 唤醒，
  /// 否则只 cancel 订阅不会触发 onDone，_run 永远悬着、漏掉 HttpClient
  Completer<void>? _completer;

  double get ratio => total > 0 ? (received / total).clamp(0.0, 1.0) : 0;

  StreamSubscription<List<int>>? _sub;
  IOSink? _sink;
}

/// 单条离线缓存管理器。
///
/// 刻意做得很窄：一次一条、显式触发、不整站遍历、不批量。
/// 两种形态:
/// - 直链文件(mp4/mkv/...):单文件存盘,重启后未完成的任务会从 kv 恢复,
///   按磁盘上的半成品大小发 Range 断点续传;
/// - HLS(m3u8):解析播放列表逐段缓存到本地目录,拼一份本地 m3u8 入库;
///   重启恢复时已下好的分片直接跳过。AES-128 加密的分片在本地解密后
///   以明文落盘(本地播放列表不带 KEY);SAMPLE-AES 和直播流不做。
/// 下载完成的文件注册进媒体库（分组「离线缓存」），重启后仍然能离线播。
class DownloadManager extends ChangeNotifier {
  DownloadManager._();
  static final DownloadManager instance = DownloadManager._();

  final List<DownloadTask> tasks = [];
  Directory? _dir;

  List<DownloadTask> get active => tasks
      .where((t) => t.status == DownloadStatus.queued || t.status == DownloadStatus.downloading)
      .toList();

  DownloadTask? taskFor(String url) {
    for (final t in tasks) {
      if (t.url == url &&
          (t.status == DownloadStatus.queued || t.status == DownloadStatus.downloading)) {
        return t;
      }
    }
    return null;
  }

  Future<Directory> _ensureDir() async {
    if (_dir != null) return _dir!;
    final d = Directory(p.join((await getApplicationSupportDirectory()).path, 'downloads'));
    await d.create(recursive: true);
    return _dir = d;
  }

  /// 这个路径是不是本 App 的离线缓存目录里的文件。
  static Future<bool> isLocalCachePath(String path) async {
    if (path.startsWith('http://') || path.startsWith('https://')) return false;
    try {
      final dir = (await getApplicationSupportDirectory()).path;
      return path.startsWith(p.join(dir, 'downloads'));
    } catch (_) {
      return false;
    }
  }

  /// 离线缓存目录体积(字节)。统计失败返回 0。
  static Future<int> cacheSizeBytes() async {
    try {
      var n = 0;
      final dir = Directory(
          p.join((await getApplicationSupportDirectory()).path, 'downloads'));
      if (!await dir.exists()) return 0;
      await for (final e in dir.list(recursive: true)) {
        if (e is File) n += await e.length();
      }
      return n;
    } catch (_) {
      return 0;
    }
  }

  /// 清空离线缓存目录(文件层面;库里的「离线缓存」条目由调用方一并删)。
  /// 注意:整个 downloads/ 都删 —— 连同里面的 prefetch/(边看边缓存)。
  static Future<void> clearCacheDir() async {
    try {
      final dir = Directory(
          p.join((await getApplicationSupportDirectory()).path, 'downloads'));
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }

  /// 边看边缓存(播放预缓存)目录体积。cacheSizeBytes 统计的是整个
  /// downloads/,含本目录 —— 展示时用它拆出「离线缓存 / 播放缓存」。
  static Future<int> prefetchSizeBytes() async {
    try {
      var n = 0;
      final dir = Directory(p.join(
          (await getApplicationSupportDirectory()).path, 'downloads', 'prefetch'));
      if (!await dir.exists()) return 0;
      await for (final e in dir.list()) {
        if (e is File) n += await e.length();
      }
      return n;
    } catch (_) {
      return 0;
    }
  }

  /// 开始下载。返回 null 表示已入队；返回字符串表示拒绝原因（直接给用户看）。
  Future<String?> start(
    MediaItem item,
    Repository repo, {
    Future<void> Function()? onRegistered,
  }) async {
    final url = item.mediaUrl;
    if (taskFor(url) != null) return '已经在下载队列里了';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return '只能缓存网络地址，本地文件本来就在本机';
    }
    final plain = url.toLowerCase().split('?').first;
    final isHls = plain.endsWith('.m3u8') || plain.endsWith('.m3u');

    final dir = await _ensureDir();
    final id = stableItemId('download', url);
    // 后缀必须带 url 的特征：id 形如 'downlo-<hash>'，取前 6 位永远是 'downlo'，
    // 那样重启后的同名冲突避让就完全失效了
    final hashPart = id.substring(id.indexOf('-') + 1);

    if (isHls) {
      // HLS 的落盘单位是「一个目录」:目录名带 url 哈希,同 url 重下天然
      // 覆盖同目录(已下好的分片直接跳过),不同 url 必不同目录,不抢道。
      final base = p.basenameWithoutExtension(_fileName(item));
      final dest = p.join(dir.path, '${base}_$hashPart', 'playlist.m3u8');
      final t = DownloadTask(
        id: id,
        title: item.title,
        url: url,
        destPath: dest,
        isHls: true,
        poster: item.posterUrl,
        headers: item.httpHeaders,
      )..onRegistered = onRegistered;
      tasks.insert(0, t);
      notifyListeners();
      unawaited(_persistPending(repo));
      unawaited(_runHls(t, item, repo));
      return null;
    }

    var dest = p.join(dir.path, _fileName(item));

    // 同一条 url 重复下载：覆盖同一个文件，库里已有的行继续指向它、继续有效。
    // 只有「目标路径已被别人占用」时才加后缀避让 —— 别人 = 磁盘上已存在的
    // 异 url 文件，或内存里另一个 url 的任务（它可能还没 openWrite，磁盘上看不见）
    final existingRow = await repo.itemById(id);
    final rowOwnsDest = existingRow != null && existingRow.mediaUrl == dest;
    final foreignTaken = File(dest).existsSync() || tasks.any((x) => x.destPath == dest && x.url != url);
    if (!rowOwnsDest && foreignTaken) {
      final base = p.basenameWithoutExtension(dest);
      final ext = p.extension(dest);
      var candidate = p.join(dir.path, '${base}_$hashPart$ext');
      var n = 2;
      while (File(candidate).existsSync() || tasks.any((x) => x.destPath == candidate)) {
        candidate = p.join(dir.path, '${base}_$hashPart-$n$ext');
        n++;
      }
      dest = candidate;
    }
    final t = DownloadTask(
      id: id,
      title: item.title,
      url: url,
      destPath: dest,
      poster: item.posterUrl,
      headers: item.httpHeaders,
    )..onRegistered = onRegistered;
    tasks.insert(0, t);
    notifyListeners();
    unawaited(_persistPending(repo));
    unawaited(_run(t, item, repo));
    return null;
  }

  String _fileName(MediaItem item) {
    final clean = item.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    var ext = p.extension(Uri.parse(item.mediaUrl).path);
    if (ext.isEmpty || ext.length > 5) ext = '.mp4';
    final base = clean.isEmpty ? 'video' : clean;
    // 同名冲突的避让在 start() 里做（查磁盘 + 哈希后缀），这里只产出纯文件名。
    // 注意别写 '$base_xxx' —— 下划线是合法标识符字符，会被并进插值标识符里
    return '$base$ext';
  }

  Future<void> _run(DownloadTask t, MediaItem item, Repository repo) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      t.status = DownloadStatus.downloading;
      notifyListeners();

      // 断点续传:只有重启恢复的任务(且磁盘上真有半成品)才发 Range。
      // 服务器不认 Range 会回 200,按整体重下 —— 结果仍然正确。
      final file = File(t.destPath);
      var have = 0;
      if (t.resumable && await file.exists()) {
        final len = await file.length();
        // 半成品太小不值得续,直接重下
        if (len >= 64 * 1024) have = len;
      }

      final req = await client.getUrl(Uri.parse(t.url));
      req.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36');
      item.httpHeaders.forEach((k, v) => req.headers.set(k, v));
      req.followRedirects = true;
      req.maxRedirects = 5;
      if (have > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');

      final res = await req.close();
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      // 用户在「连接窗口」里点了取消：到此为止，连文件都不建
      if (t.status == DownloadStatus.canceled) return;

      final IOSink sink;
      if (res.statusCode == 206) {
        // 续传:追加写,把已有字节先入账(206 的 contentLength 是剩余量)
        final remaining = res.contentLength;
        t.received = have;
        t.total = remaining > 0 ? have + remaining : -1;
        sink = file.openWrite(mode: FileMode.append);
      } else {
        t.received = 0;
        t.total = res.contentLength;
        sink = file.openWrite();
      }
      t._sink = sink;

      final completer = Completer<void>();
      t._completer = completer;
      var lastNotify = DateTime.now();
      t._sub = res.listen(
        (chunk) {
          // 流式途中被取消：停掉订阅，剩下的 chunk 不再写盘
          if (t.status == DownloadStatus.canceled) {
            t._sub?.cancel();
            return;
          }
          sink.add(chunk);
          t.received += chunk.length;
          if (DateTime.now().difference(lastNotify) > const Duration(milliseconds: 250)) {
            lastNotify = DateTime.now();
            notifyListeners();
          }
        },
        onError: (Object e) {
          if (!completer.isCompleted) completer.completeError(e);
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete();
        },
        cancelOnError: true,
      );
      await completer.future;
      t._completer = null;

      // 流结束了（或被 cancel 唤醒）但任务已不在下载态：关 sink、删半成品，绝不注册
      if (t.status != DownloadStatus.downloading) {
        try {
          await sink.close();
        } catch (_) {}
        t._sink = null;
        try {
          await File(t.destPath).delete();
        } catch (_) {}
        return;
      }

      await sink.flush();
      await sink.close();
      t._sink = null;

      // flush / close 是让出点，取消可能正好落在这里：再查一次，取消赢就不注册
      if (t.status != DownloadStatus.downloading) {
        try {
          await File(t.destPath).delete();
        } catch (_) {}
        return;
      }

      t.status = DownloadStatus.done;
      notifyListeners();
      unawaited(_persistPending(repo));

      // 注册失败不该连累已经下好的文件：单独 try，文件留着、用户可手动删
      try {
        await repo.upsertItems([
          MediaItem(
            id: t.id,
            title: item.title,
            mediaUrl: t.destPath,
            sourceId: null,
            posterUrl: item.posterUrl,
            groupTitle: '离线缓存',
            addedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        ]);
        await t.onRegistered?.call();
      } catch (_) {}
    } catch (e) {
      try {
        await t._sink?.close();
      } catch (_) {}
      t._sink = null;
      // 已经下完的文件不删（可能是注册环节抛的错），只删半成品
      if (t.status != DownloadStatus.done) {
        try {
          await File(t.destPath).delete();
        } catch (_) {
          // 半成品文件删不掉就算了，下次同名会覆盖
        }
      }
      if (t.status != DownloadStatus.canceled) {
        t.status = DownloadStatus.error;
        t.error = '$e';
      }
      notifyListeners();
      unawaited(_persistPending(repo));
    } finally {
      client.close(force: true);
      t._sub = null;
    }
  }

  // ------------------------------------------------------------------- HLS

  /// HLS 离线缓存:拉播放列表(主列表选最高档)→ 拒掉直播/加密 →
  /// 逐分片下载到 destPath 的同名目录 → 拼本地 m3u8 → 入库「离线缓存」。
  ///
  /// 重启恢复时重跑本函数,已下好的分片按文件存在性直接跳过 —— 接着下。
  /// 诚实边界(v1 不做,给明确报错而不是瞎猜):
  /// - 直播流(无 #EXT-X-ENDLIST):分片无限增长,离线没有意义;
  /// - 加密流(#EXT-X-KEY 非 METHOD=NONE):纯 Dart 解 AES 不引新依赖不现实。
  Future<void> _runHls(DownloadTask t, MediaItem item, Repository repo) async {
    t.status = DownloadStatus.downloading;
    notifyListeners();
    try {
      // 1) 播放列表本身(带上条目自带请求头 —— HLS 源普遍查 UA/Referer)
      var mediaUrl = t.url;
      var text = await StreamQuality.fetchPlaylistText(mediaUrl, headers: item.httpHeaders);
      if (text == null) throw const HttpException('播放列表拉取失败');
      if (t.status == DownloadStatus.canceled) return;
      var pl = parseHlsPlaylist(text, baseUrl: mediaUrl);
      if (pl == null) throw const FormatException('地址不是 HLS 播放列表');

      // 2) 主列表 → 最高档位的媒体列表
      if (pl.isMaster) {
        final best = pl.best;
        if (best == null) throw const FormatException('主播放列表里没有可用档位');
        mediaUrl = best.url;
        text = await StreamQuality.fetchPlaylistText(mediaUrl, headers: item.httpHeaders);
        if (text == null) throw const HttpException('媒体播放列表拉取失败');
        if (t.status == DownloadStatus.canceled) return;
        pl = parseHlsPlaylist(text, baseUrl: mediaUrl);
        if (pl == null || pl.isMaster) {
          throw const FormatException('媒体播放列表解析失败');
        }
      }

      // 3) 解析分片;直播/SAMPLE-AES 在此拦下(AES-128 下面逐片解)
      final m = parseMediaPlaylist(text, mediaUrl);
      if (m == null) throw const FormatException('不是媒体播放列表(没有分片)');
      if (m.live) {
        throw const FormatException('直播流(没有 ENDLIST 标记)暂不支持离线缓存');
      }
      if (m.segments.isEmpty) throw const FormatException('播放列表里没有分片');
      for (final s in m.segments) {
        final meth = s.keyMethod;
        if (meth != null && meth != 'NONE' && meth != 'AES-128') {
          // SAMPLE-AES 只在广电/DRM 体系里有通用解法,这里诚实拒绝
          throw FormatException('加密方式 $meth 暂不支持(只支持 AES-128)');
        }
      }

      // 4) 逐分片下载(3 次重试,单分片失败不连坐整任务);
      //    AES-128 加密流:拉一次密钥,分片解密后以明文落盘。
      final dir = Directory(p.dirname(t.destPath));
      await dir.create(recursive: true);
      t.total = m.segments.length;
      t.received = 0;
      notifyListeners();
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      final keyCache = <String, Aes128>{};
      try {
        for (var i = 0; i < m.segments.length; i++) {
          if (t.status == DownloadStatus.canceled) return;
          final seg = m.segments[i];
          final encrypted = seg.keyMethod == 'AES-128';
          final f = File(p.join(dir.path, _segName(i)));
          // 断点续传:上次已下好的分片直接跳过
          if (await f.exists() && await f.length() > 0) {
            t.received++;
            continue;
          }
          Aes128? aes;
          if (encrypted) {
            final keyUrl = seg.keyUrl;
            if (keyUrl == null) {
              throw const FormatException('加密分片没给密钥地址');
            }
            aes = keyCache[keyUrl];
            if (aes == null) {
              final keyBytes = await _fetchBytes(client, keyUrl, item.httpHeaders);
              if (keyBytes.length != 16) {
                throw FormatException('密钥长度不对(${keyBytes.length} 字节,应 16)');
              }
              aes = Aes128(keyBytes);
              keyCache[keyUrl] = aes;
            }
          }
          var lastErr = 'unknown';
          var ok = false;
          for (var attempt = 0; attempt < 3 && !ok; attempt++) {
            if (t.status == DownloadStatus.canceled) return;
            try {
              final req = await client.getUrl(Uri.parse(seg.url));
              req.headers.set(HttpHeaders.userAgentHeader,
                  'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36');
              item.httpHeaders.forEach((k, v) => req.headers.set(k, v));
              req.followRedirects = true;
              req.maxRedirects = 5;
              final res = await req.close();
              if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
              if (encrypted) {
                // 密文进内存 → 解密 → 明文落盘
                final bytes = <int>[];
                await for (final chunk in res) {
                  bytes.addAll(chunk);
                }
                final plain = aes!.decryptCbc(bytes, _segmentIv(seg));
                await f.writeAsBytes(plain, flush: true);
              } else {
                final sink = f.openWrite();
                await res.pipe(sink);
              }
              ok = true;
            } catch (e) {
              lastErr = '$e';
              // 半截分片必须删:不删的话恢复时会被「存在且非空」误判成已下好
              try {
                await f.delete();
              } catch (_) {}
            }
          }
          if (!ok) throw HttpException('分片 $i 下载失败: $lastErr');
          t.received++;
          if (i % 5 == 0 || i == m.segments.length - 1) notifyListeners();
        }
      } finally {
        client.close(force: true);
      }
      if (t.status == DownloadStatus.canceled) return;

      // 5) 拼本地播放列表(相对地址,和分片同目录;mpv 已开 load-unsafe-playlist)
      final buf = StringBuffer('#EXTM3U\n');
      for (var i = 0; i < m.segments.length; i++) {
        final dur = m.segments[i].durationSec ?? 4.0;
        buf.write('#EXTINF:${dur.toStringAsFixed(3)},\n${_segName(i)}\n');
      }
      buf.write('#EXT-X-ENDLIST\n');
      await File(t.destPath).writeAsString(buf.toString());

      t.status = DownloadStatus.done;
      notifyListeners();
      unawaited(_persistPending(repo));

      try {
        await repo.upsertItems([
          MediaItem(
            id: t.id,
            title: item.title,
            mediaUrl: t.destPath,
            sourceId: null,
            posterUrl: item.posterUrl,
            groupTitle: '离线缓存',
            addedAt: DateTime.now().millisecondsSinceEpoch,
          ),
        ]);
        await t.onRegistered?.call();
      } catch (_) {}
    } catch (e) {
      // 取消/失败都把整个分片目录清掉:半套分片离线播不了,留着只是占地方
      if (t.status != DownloadStatus.done) {
        try {
          await Directory(p.dirname(t.destPath)).delete(recursive: true);
        } catch (_) {}
      }
      if (t.status != DownloadStatus.canceled) {
        t.status = DownloadStatus.error;
        t.error = '$e';
      }
      notifyListeners();
      unawaited(_persistPending(repo));
    }
  }

  static String _segName(int i) => 'seg_${i.toString().padLeft(5, '0')}.ts';

  /// 拉一小段二进制(密钥就是 16 字节的小文件,直接整读)。
  static Future<List<int>> _fetchBytes(
      HttpClient client, String url, Map<String, String> headers) async {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set(HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36');
    headers.forEach((k, v) => req.headers.set(k, v));
    req.followRedirects = true;
    req.maxRedirects = 5;
    final res = await req.close();
    if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
    final bytes = <int>[];
    await for (final c in res) {
      bytes.addAll(c);
    }
    return bytes;
  }

  /// 分片的 IV:KEY 给了 IV 属性用之(0x + 32 个 hex),没给按 HLS 规范
  /// 用分片序号(MEDIA-SEQUENCE + 出现序)的 16 字节大端。
  static List<int> _segmentIv(HlsSegment seg) {
    final raw = seg.keyIv;
    if (raw != null && raw.length > 2) {
      final hex =
          raw.startsWith('0x') || raw.startsWith('0X') ? raw.substring(2) : raw;
      if (hex.length == 32) {
        final iv = <int>[];
        for (var i = 0; i < 16; i++) {
          final b = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
          if (b == null) return _seqIv(seg.mediaSequence); // hex 坏了退默认
          iv.add(b);
        }
        return iv;
      }
    }
    return _seqIv(seg.mediaSequence);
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

  // ------------------------------------------------------------- 持久化/恢复

  static const _kPendingKey = 'download_tasks_pending';

  /// 未完成任务落 kv(队列态的才存:完成/取消/出错的都清出去)。
  /// 供 [restore] 在下次启动时接续 —— 直链按半成品文件续传,HLS 按分片跳过。
  Future<void> _persistPending(Repository repo) async {
    try {
      final pending = tasks
          .where((t) =>
              t.status == DownloadStatus.queued || t.status == DownloadStatus.downloading)
          .map((t) => {
                'id': t.id,
                'title': t.title,
                'url': t.url,
                'dest': t.destPath,
                'hls': t.isHls,
                'poster': t.poster,
                'headers': t.headers.isEmpty ? null : jsonEncode(t.headers),
              })
          .toList();
      await repo.setSetting(_kPendingKey, jsonEncode(pending));
    } catch (_) {
      // 持久化失败不影响下载本身,大不了下次重启重下
    }
  }

  /// App 启动时恢复上次没下完的任务。main() 调用;恢复的任务
  /// [DownloadTask.resumable] = true(直链会发 Range 续传)。
  Future<void> restore(Repository repo, {Future<void> Function()? onRegistered}) async {
    try {
      final raw = await repo.getSetting(_kPendingKey);
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw);
      if (list is! List) return;
      for (final e in list) {
        if (e is! Map) continue;
        final url = (e['url'] ?? '').toString();
        final dest = (e['dest'] ?? '').toString();
        if (url.isEmpty || dest.isEmpty) continue;
        if (taskFor(url) != null) continue;
        final poster = (e['poster'] ?? '').toString();
        final t = DownloadTask(
          id: (e['id'] ?? '').toString().isEmpty
              ? stableItemId('download', url)
              : (e['id'] ?? '').toString(),
          title: (e['title'] ?? '').toString(),
          url: url,
          destPath: dest,
          isHls: e['hls'] == true,
          poster: poster.isEmpty ? null : poster,
          headers: _decodeHeaders(e['headers']),
        )
          ..resumable = true
          ..onRegistered = onRegistered;
        tasks.add(t); // 恢复的排在队尾,不打断新任务的位置
        final item = MediaItem(
          id: t.id,
          title: t.title,
          mediaUrl: t.url,
          posterUrl: t.poster,
          httpHeaders: t.headers,
        );
        unawaited(t.isHls ? _runHls(t, item, repo) : _run(t, item, repo));
      }
      if (tasks.isNotEmpty) notifyListeners();
      await _persistPending(repo);
    } catch (_) {
      // kv 存坏了就当没有待恢复任务
    }
  }

  static Map<String, String> _decodeHeaders(Object? raw) {
    if (raw is! String || raw.isEmpty) return const {};
    try {
      final m = jsonDecode(raw);
      if (m is Map) return m.map((k, v) => MapEntry(k.toString(), v.toString()));
    } catch (_) {}
    return const {};
  }

  Future<void> cancel(String url, {Repository? repo}) async {
    final t = taskFor(url);
    if (t == null) return;
    t.status = DownloadStatus.canceled;
    await t._sub?.cancel();
    t._sub = null;
    // 唤醒悬在 completer 上的 _run，让它走「已取消」分支自己收尾（关 sink、删文件）。
    // 只 cancel 订阅不会触发 onDone，不唤醒的话 _run 永远悬在 await 上、漏掉 HttpClient
    final c = t._completer;
    if (c != null && !c.isCompleted) c.complete();
    if (t.isHls) {
      // HLS 取消:半套分片离线播不了,清掉整个分片目录
      try {
        await Directory(p.dirname(t.destPath)).delete(recursive: true);
      } catch (_) {}
    }
    notifyListeners();
    if (repo != null) unawaited(_persistPending(repo));
  }

  /// 删除已缓存的文件，并把库里那条也移除。
  /// 如果这条还在下载中，先真正取消掉，否则会留下一个「僵尸任务」继续写盘。
  Future<void> deleteCache(MediaItem item, Repository repo) async {
    // 活动任务要按 url 和 destPath 两种口径匹配：缓存行的 mediaUrl 是本地路径，
    // 而任务的 url 永远是 http(s)，只比 url 的话这个守卫永远不触发
    for (final t in tasks
        .where((t) =>
            (t.destPath == item.mediaUrl || t.url == item.mediaUrl) &&
            (t.status == DownloadStatus.queued || t.status == DownloadStatus.downloading))
        .toList()) {
      await cancel(t.url, repo: repo);
    }
    try {
      if (p.extension(item.mediaUrl).toLowerCase() == '.m3u8' &&
          await isLocalCachePath(item.mediaUrl)) {
        // HLS 缓存:删的是整个分片目录 —— 光删 playlist.m3u8 会留一堆 .ts 孤儿
        await Directory(p.dirname(item.mediaUrl)).delete(recursive: true);
      } else {
        await File(item.mediaUrl).delete();
      }
    } catch (_) {}
    tasks.removeWhere((t) => t.destPath == item.mediaUrl || t.url == item.mediaUrl);
    await repo.deleteItem(item.id);
    notifyListeners();
  }
}
