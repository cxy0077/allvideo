import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'repository.dart';

enum DownloadStatus { queued, downloading, done, canceled, error }

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.title,
    required this.url,
    required this.destPath,
  });

  final String id;
  final String title;
  final String url;
  final String destPath;

  DownloadStatus status = DownloadStatus.queued;
  int received = 0;

  /// -1 表示服务器没给 Content-Length
  int total = -1;
  String? error;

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
/// 刻意做得很窄：一次一条、显式触发、只收直链文件。不做整站遍历、不做批量、
/// 不做 HLS 逐段下载 —— 那几样不在这个 App 的职责里。
/// 任务表纯内存；下载完成的文件会注册进媒体库（分组「离线缓存」），所以重启后
/// 仍然能离线播，只是进度中的任务不恢复。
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

  /// 开始下载。返回 null 表示已入队；返回字符串表示拒绝原因（直接给用户看）。
  Future<String?> start(
    MediaItem item,
    Repository repo, {
    Future<void> Function()? onRegistered,
  }) async {
    final url = item.mediaUrl;
    if (taskFor(url) != null) return '已经在下载队列里了';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return '只能缓存网络直链，本地文件本来就在本机';
    }
    // HLS 是播放清单不是文件，直接存下来离线也播不了，得逐段下载 —— v1 不做
    if (url.toLowerCase().split('?').first.endsWith('.m3u8')) {
      return 'HLS 流（.m3u8）是播放清单不是文件，暂不支持离线缓存；直链 mp4/mkv 可以';
    }

    final dir = await _ensureDir();
    final id = stableItemId('download', url);
    // 后缀必须带 url 的特征：id 形如 'downlo-<hash>'，取前 6 位永远是 'downlo'，
    // 那样重启后的同名冲突避让就完全失效了
    final hashPart = id.substring(id.indexOf('-') + 1);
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
    final t = DownloadTask(id: id, title: item.title, url: url, destPath: dest)
      ..onRegistered = onRegistered;
    tasks.insert(0, t);
    notifyListeners();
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

      final req = await client.getUrl(Uri.parse(t.url));
      req.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36');
      item.httpHeaders.forEach((k, v) => req.headers.set(k, v));
      req.followRedirects = true;
      req.maxRedirects = 5;

      final res = await req.close();
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      // 用户在「连接窗口」里点了取消：到此为止，连文件都不建
      if (t.status == DownloadStatus.canceled) return;
      t.total = res.contentLength;

      final sink = File(t.destPath).openWrite();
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
    } finally {
      client.close(force: true);
      t._sub = null;
    }
  }

  Future<void> cancel(String url) async {
    final t = taskFor(url);
    if (t == null) return;
    t.status = DownloadStatus.canceled;
    await t._sub?.cancel();
    t._sub = null;
    // 唤醒悬在 completer 上的 _run，让它走「已取消」分支自己收尾（关 sink、删文件）。
    // 只 cancel 订阅不会触发 onDone，不唤醒的话 _run 永远悬在 await 上、漏掉 HttpClient
    final c = t._completer;
    if (c != null && !c.isCompleted) c.complete();
    notifyListeners();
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
      await cancel(t.url);
    }
    try {
      await File(item.mediaUrl).delete();
    } catch (_) {}
    tasks.removeWhere((t) => t.destPath == item.mediaUrl || t.url == item.mediaUrl);
    await repo.deleteItem(item.id);
    notifyListeners();
  }
}
