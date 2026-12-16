import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart' show fnv1a;

/// 海报磁盘缓存:Image.network 只有内存缓存,冷启动整页海报全部重拉。
/// 这里把图落到 <support>/poster_cache/,命中直接喂 FileImage ——
/// Flutter 的内存 ImageCache 对 FileImage 一样生效,行为不变、流量省了。
///
/// 手写而不引 cached_network_image:一个 HttpClient 的事不值得带进
/// 一整套依赖矩阵(这个项目的原则,见 pubspec 注释)。
/// 失败不缓存(防盗链/源失效是常态,下次再试);单图 8MB 封顶防恶意大图。
class PosterCache {
  PosterCache._();
  static final PosterCache instance = PosterCache._();

  static const _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  Directory? _dir;

  /// 进程内命中表:同一 URL 的第二次 load 不再碰磁盘 exists()。
  final Map<String, File> _mem = {};

  Future<Directory> _ensureDir() async {
    final d = _dir;
    if (d != null) return d;
    final created = Directory(
        p.join((await getApplicationSupportDirectory()).path, 'poster_cache'));
    await created.create(recursive: true);
    _dir = created;
    return created;
  }

  /// 拿一张图:磁盘命中 / 下载落盘。失败返回 null(调用方回落 Image.network
  /// 或首字色块)。douban 之类带防盗链的源把 headers 传进来。
  static Future<File?> load(String url, {Map<String, String>? headers}) =>
      instance._load(url, headers);

  Future<File?> _load(String url, Map<String, String>? headers) async {
    final hit = _mem[url];
    if (hit != null) return hit;
    try {
      final dir = await _ensureDir();
      // 文件名 = fnv1a(url) + url 长度:纯哈希理论可碰撞,拼上长度把概率压到忽略不计
      final f = File(
          p.join(dir.path, '${fnv1a(url).toRadixString(36)}_${url.length}.img'));
      if (await f.exists()) {
        _mem[url] = f;
        return f;
      }
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set(HttpHeaders.userAgentHeader, _kUa);
        headers?.forEach((k, v) => req.headers.set(k, v));
        req.followRedirects = true;
        req.maxRedirects = 5;
        final res = await req.close().timeout(const Duration(seconds: 12));
        if (res.statusCode != 200) return null;
        final bytes = <int>[];
        await for (final c in res) {
          bytes.addAll(c);
          if (bytes.length > 8 * 1024 * 1024) return null;
        }
        await f.writeAsBytes(bytes, flush: true);
        _mem[url] = f;
        return f;
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      return null;
    }
  }

  /// 缓存体积(字节),设置页统计用。
  static Future<int> sizeBytes() => instance._sizeBytes();

  Future<int> _sizeBytes() async {
    try {
      final dir = await _ensureDir();
      var n = 0;
      await for (final e in dir.list()) {
        if (e is File) n += await e.length();
      }
      return n;
    } catch (_) {
      return 0;
    }
  }

  /// 清空缓存(设置页用)。清完 _mem 一起清,否则进程内还当命中。
  static Future<void> clear() => instance._clear();

  Future<void> _clear() async {
    _mem.clear();
    try {
      final dir = await _ensureDir();
      await for (final e in dir.list()) {
        if (e is File) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }
}
