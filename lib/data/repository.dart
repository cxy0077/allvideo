import 'dart:convert';
import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../core/format.dart';
import '../core/search_history.dart';
import '../models/api_source.dart';
import '../models/models.dart';
import 'm3u.dart';

/// 视频文件后缀，扫描本地文件夹时用。
const Set<String> kVideoExtensions = {
  '.mp4', '.mkv', '.mov', '.avi', '.flv', '.wmv', '.webm',
  '.m4v', '.mpg', '.mpeg', '.ts', '.m2ts', '.3gp', '.rm', '.rmvb', '.vob',
};

class ImportOutcome {
  const ImportOutcome({required this.added, required this.total, this.message});
  final int added;
  final int total;
  final String? message;
  bool get ok => message == null;
}

/// 所有落盘读写的唯一入口。UI 层不直接碰 Database。
class Repository {
  Repository(this._db);

  final Future<Database> _db;

  // ------------------------------------------------------------ 脏行定向刷新

  /// 库变大后(本地视频自动导入动辄几千行),每存一次进度就整表重载
  /// 会把 App 拖钝。进度/收藏类小写入把受影响条目 id 记进这里,
  /// [LibraryState.reloadItems] 优先只补拉这些行。
  final Set<String> _dirtyItemIds = {};
  bool _allDirty = false;

  void _touch(String id) => _dirtyItemIds.add(id);

  /// 标记「整表都不可信」(删源级联/清库/批量导入),下次必须全量。
  void _touchAll() => _allDirty = true;

  /// 取走脏行。null = 需要全量重载(没有脏行,或脏得太多,或被标记全量)。
  List<String>? consumeDirtyItems() {
    if (_allDirty) {
      _allDirty = false;
      _dirtyItemIds.clear();
      return null;
    }
    if (_dirtyItemIds.isEmpty) return null;
    final ids = _dirtyItemIds.toList();
    _dirtyItemIds.clear();
    return ids.length > 200 ? null : ids;
  }

  // ---------------------------------------------------------------- sources

  Future<List<Source>> sources() async {
    final db = await _db;
    final rows = await db.query('sources', orderBy: 'added_at DESC');
    final counts = <String, int>{};
    final c = await db.rawQuery(
      'SELECT source_id AS sid, COUNT(*) AS n FROM items WHERE source_id IS NOT NULL GROUP BY source_id',
    );
    for (final r in c) {
      counts[r['sid'] as String] = (r['n'] as int?) ?? 0;
    }
    return rows.map((r) => Source.fromMap(r, itemCount: counts[r['id'] as String] ?? 0)).toList();
  }

  Future<void> touchSource(String id) async {
    final db = await _db;
    await db.update(
      'sources',
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> deleteSource(String id) async {
    final db = await _db;
    // 外键 CASCADE 会带走该源下所有条目，但收藏和进度也一起没了 —— 这是预期行为，
    // 因为「删除源」就是「我不要这批东西了」。
    _touchAll(); // 级联删除波及面不可枚举,标记全量刷新
    await db.delete('sources', where: 'id = ?', whereArgs: [id]);
  }

  /// 批量删源(测活清理用)。删 N 个只标一次全量、由调用方刷一次,
  /// 别走 N 次 deleteSource —— 每次都全量 reload 会把界面拖死。
  Future<void> deleteSources(List<String> ids) async {
    if (ids.isEmpty) return;
    final db = await _db;
    _touchAll();
    final batch = db.batch();
    for (final id in ids) {
      batch.delete('sources', where: 'id = ?', whereArgs: [id]);
    }
    await batch.commit(noResult: true);
  }

  // ------------------------------------------------------------------ items

  Future<List<MediaItem>> items({String? sourceId}) async {
    final db = await _db;
    final rows = await db.query(
      'items',
      where: sourceId == null ? null : 'source_id = ?',
      whereArgs: sourceId == null ? null : [sourceId],
      orderBy: 'added_at ASC',
    );
    return rows.map(MediaItem.fromMap).toList();
  }

  Future<MediaItem?> itemById(String id) async {
    final db = await _db;
    final rows = await db.query('items', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return null;
    return MediaItem.fromMap(rows.first);
  }

  /// 按 id 批量取条目(播放页进页回填进度/收藏用)。
  /// IN 查询按 400 个一片分片 —— SQLite 默认变量上限 999,几百集的
  /// 选集列表一次塞进去会炸。
  Future<Map<String, MediaItem>> itemsByIds(List<String> ids) async {
    final db = await _db;
    final out = <String, MediaItem>{};
    for (var i = 0; i < ids.length; i += 400) {
      final end = i + 400 < ids.length ? i + 400 : ids.length;
      final chunk = ids.sublist(i, end);
      final qs = List.filled(chunk.length, '?').join(',');
      final rows = await db.query('items', where: 'id IN ($qs)', whereArgs: chunk);
      for (final r in rows) {
        final m = MediaItem.fromMap(r);
        out[m.id] = m;
      }
    }
    return out;
  }

  Future<void> setFavorite(String id, bool value) async {
    final db = await _db;
    _touch(id);
    await db.update('items', {'favorite': value ? 1 : 0}, where: 'id = ?', whereArgs: [id]);
  }

  Future<void> deleteItem(String id) async {
    final db = await _db;
    _touch(id);
    await db.delete('items', where: 'id = ?', whereArgs: [id]);
  }

  /// 开始播放时记一笔。进度本身由 [saveProgress] 周期性写入。
  Future<void> markPlaying(String id) async {
    final db = await _db;
    _touch(id);
    await db.rawUpdate(
      'UPDATE items SET last_played_at = ?, play_count = play_count + 1 WHERE id = ?',
      [DateTime.now().millisecondsSinceEpoch, id],
    );
  }

  Future<void> saveProgress(String id, int progressMs, int durationMs) async {
    final db = await _db;
    _touch(id);
    await db.update(
      'items',
      {
        'progress_ms': progressMs,
        'duration_ms': durationMs,
        'last_played_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 本地视频首帧封面生成后写回(播放页 screenshot-to-file 之后调)。
  Future<void> setItemPoster(String id, String posterPath) async {
    final db = await _db;
    _touch(id);
    await db.update(
      'items',
      {'poster_url': posterPath},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> clearProgress(String id) async {
    final db = await _db;
    _touch(id);
    await db.update(
      'items',
      {'progress_ms': 0, 'duration_ms': 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // -------------------------------------------------------------- importing

  /// 从网络地址拉取 M3U 并入库。
  Future<ImportOutcome> importFromUrl(String name, String url) async {
    String text;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..badCertificateCallback = (_, __, ___) => false;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kDefaultUa);
      req.followRedirects = true;
      req.maxRedirects = 5;
      final res = await req.close();
      if (res.statusCode != 200) {
        return ImportOutcome(added: 0, total: 0, message: '下载失败：HTTP ${res.statusCode}');
      }
      text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
    } on SocketException catch (e) {
      return ImportOutcome(added: 0, total: 0, message: '网络不可达：${e.message}');
    } on HttpException catch (e) {
      return ImportOutcome(added: 0, total: 0, message: '请求失败：${e.message}');
    } on FormatException catch (e) {
      return ImportOutcome(added: 0, total: 0, message: '地址不是合法的 URL：${e.message}');
    } catch (e) {
      return ImportOutcome(added: 0, total: 0, message: '未知错误：$e');
    } finally {
      client.close(force: true);
    }

    return _persist(name, SourceKind.m3u, url, text);
  }

  /// 从本地 M3U 文件内容入库（用户在文件选择器里挑的）。
  Future<ImportOutcome> importFromContent(String name, String location, String content) {
    return _persist(name, SourceKind.m3u, location, content);
  }

  /// 扫描本地文件夹，把里面的视频文件建成一个源。
  Future<ImportOutcome> importFolder(String name, String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      return ImportOutcome(added: 0, total: 0, message: '文件夹不存在：$dirPath');
    }

    final found = <FileSystemEntity>[];
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final lower = e.path.toLowerCase();
        final dot = lower.lastIndexOf('.');
        if (dot < 0) continue;
        if (!kVideoExtensions.contains(lower.substring(dot))) continue;
        found.add(e);
      }
    } on FileSystemException catch (e) {
      return ImportOutcome(
        added: 0,
        total: 0,
        message: '没有读取权限：${e.osError?.message ?? e.message}',
      );
    }

    if (found.isEmpty) {
      return ImportOutcome(added: 0, total: 0, message: '这个文件夹里没找到视频文件');
    }

    found.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));

    final now = DateTime.now().millisecondsSinceEpoch;
    final db = await _db;

    // 同一个文件夹已经存在就复用它的 id —— 否则每点一次「刷新」就多出一个源，
    // 外加一整份条目副本（旧的那份还留着），用户点两下就会撞上。
    // 查重逻辑和 _persist 里对 location 的处理保持一致。
    final existing = await db.query(
      'sources',
      where: 'location = ?',
      whereArgs: [dirPath],
      limit: 1,
    );
    final isNew = existing.isEmpty;
    final sourceId = isNew ? newId() : existing.first['id'] as String;

    // 一次性把已有条目捞出来。别在循环里逐条 query —— 文件夹里几千个文件
    // 就是几千次 SQL。
    final existingIds = <String>{
      for (final r in await db.query(
        'items',
        columns: ['id'],
        where: 'source_id = ?',
        whereArgs: [sourceId],
      ))
        r['id'] as String,
    };

    final batch = db.batch();
    if (isNew) {
      batch.insert('sources', {
        'id': sourceId,
        'name': name,
        'kind': SourceKind.folder.name,
        'location': dirPath,
        'added_at': now,
        'updated_at': now,
      });
    } else {
      batch.update(
        'sources',
        {'name': name, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [sourceId],
      );
    }

    var added = 0;
    for (final f in found) {
      final path = f.path;
      final id = stableItemId(sourceId, path);
      if (!existingIds.contains(id)) added++;
      // ignore 而不是 replace：已存在的条目保留进度和收藏，只把新文件补进来。
      batch.insert(
        'items',
        MediaItem(
          id: id,
          sourceId: sourceId,
          title: prettyTitle(path),
          mediaUrl: path,
          addedAt: now,
        ).toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    await batch.commit(noResult: true);

    // 这里刻意不删「文件夹里已经不存在的条目」：外接硬盘没挂上、目录临时不可读
    // 都会让文件看起来消失，自动删会连带清掉观看进度。死条目点开会给明确的
    // 「播放失败 + 路径」，用户长按就能移除。和 _persist 的行为保持一致。
    return ImportOutcome(added: added, total: found.length);
  }

  /// 解析文本并批量落库。重复导入同一个源不会把条目翻倍 ——
  /// 稳定 ID + `ConflictAlgorithm.replace` 保证幂等，同时保留已有的进度和收藏。
  Future<ImportOutcome> _persist(String name, SourceKind kind, String location, String content) async {
    final result = parseM3u(content);
    if (result.entries.isEmpty) {
      return ImportOutcome(
        added: 0,
        total: 0,
        message: result.skipped > 0
            ? '解析到 ${result.skipped} 行，但没有一条是可用的媒体地址'
            : '这个文件里没有可识别的条目',
      );
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final db = await _db;

    // 同一个 location 已经存在就复用它的 id，做到「刷新」而不是「新增」。
    final existing = await db.query(
      'sources',
      where: 'location = ?',
      whereArgs: [location],
      limit: 1,
    );
    final sourceId = existing.isEmpty ? newId() : existing.first['id'] as String;

    final batch = db.batch();
    if (existing.isEmpty) {
      batch.insert('sources', {
        'id': sourceId,
        'name': name,
        'kind': kind.name,
        'location': location,
        'added_at': now,
        'updated_at': now,
      });
    } else {
      batch.update(
        'sources',
        {'name': name, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [sourceId],
      );
    }

    var added = 0;

    // 一次性把这个源下已有的条目捞出来做成 map。
    // 千万别在循环里逐条 query —— 一个一万行的 M3U 会跑一万次 SQL，慢到像卡死。
    final prevRows = await db.query(
      'items',
      columns: ['id', 'progress_ms', 'duration_ms', 'favorite', 'play_count', 'last_played_at', 'added_at'],
      where: 'source_id = ?',
      whereArgs: [sourceId],
    );
    final prevById = {for (final r in prevRows) r['id'] as String: r};

    for (final e in result.entries) {
      final id = stableItemId(sourceId, e.url);
      // 已存在的条目只更新标题/封面/分组，进度和收藏原样保留。
      final old = prevById[id];
      if (old == null) added++;
      _touch(id);

      batch.insert(
        'items',
        MediaItem(
          id: id,
          sourceId: sourceId,
          title: e.title,
          mediaUrl: e.url,
          posterUrl: e.logo,
          groupTitle: e.group,
          durationHint: e.durationHint,
          addedAt: (old?['added_at'] as int?) ?? now,
          favorite: ((old?['favorite'] as int?) ?? 0) == 1,
          progressMs: (old?['progress_ms'] as int?) ?? 0,
          durationMs: (old?['duration_ms'] as int?) ?? 0,
          lastPlayedAt: old?['last_played_at'] as int?,
          playCount: (old?['play_count'] as int?) ?? 0,
          httpHeaders: e.headers,
        ).toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);

    return ImportOutcome(added: added, total: result.entries.length);
  }

  /// 刷新一个 M3U 源：重新拉一次并合并。
  /// API 源没有「刷新」语义（它是搜索接口，不是条目清单），直接说明。
  Future<ImportOutcome> refreshSource(Source s) async {
    if (s.kind == SourceKind.api) {
      return ImportOutcome(
        added: 0,
        total: 0,
        message: 'API 源是搜索接口，去「浏览」页搜索使用，不需要刷新',
      );
    }
    if (s.kind == SourceKind.folder) {
      return importFolder(s.name, s.location);
    }
    if (s.location.startsWith('http://') || s.location.startsWith('https://')) {
      return importFromUrl(s.name, s.location);
    }
    final f = File(s.location);
    if (!await f.exists()) {
      return ImportOutcome(added: 0, total: 0, message: '本地文件已不存在：${s.location}');
    }
    return importFromContent(s.name, s.location, await f.readAsString());
  }

  // ------------------------------------------------------------- quick adds

  /// 全量备份恢复:把备份里的源**按原始 id** 原样插回 —— 条目的 source_id
  /// 才能对得上(常规添加走 newId(),id 对不上条目就成孤儿)。
  /// 已有同 id、或同 location 的源跳过(后者返回 老id->现id 的映射,
  /// 恢复条目时把挂靠一起改过去)。
  Future<Map<String, String>> restoreSources(List<Source> sources) async {
    final db = await _db;
    final byId = <String, bool>{
      for (final r in await db.query('sources', columns: ['id'])) (r['id'] as String): true,
    };
    final byLoc = <String, String>{
      for (final r in await db.query('sources', columns: ['id', 'location']))
        (r['location'] as String): (r['id'] as String),
    };
    final remap = <String, String>{};
    for (final s in sources) {
      if (byId.containsKey(s.id)) {
        remap[s.id] = s.id;
        continue;
      }
      final existing = byLoc[s.location];
      if (existing != null) {
        remap[s.id] = existing;
        continue;
      }
      try {
        await db.insert('sources', s.toMap(), conflictAlgorithm: ConflictAlgorithm.ignore);
        remap[s.id] = s.id;
      } catch (_) {
        // 单条失败不挡整批
      }
    }
    return remap;
  }

  /// 全量备份恢复:条目合并回库。已存在的取「更远」的进度 / 更新的时间 /
  /// 并集的收藏(在旧库上恢复也不丢任何一边);不存在的直接插入。
  /// [sourceRemap] 是 [restoreSources] 的返回:源 id 对不上时改挂;
  /// 源彻底不在了就挂 null(条目本身仍可播,只是换源兜底失效)。
  /// 返回恢复成功的条数。
  Future<int> restoreItems(List<MediaItem> items, Map<String, String> sourceRemap) async {
    final db = await _db;
    var n = 0;
    for (final it in items) {
      try {
        final sid = it.sourceId == null ? null : sourceRemap[it.sourceId];
        final item = sid == it.sourceId ? it : _reSource(it, sid);
        final rows = await db.query('items', where: 'id = ?', whereArgs: [item.id], limit: 1);
        if (rows.isEmpty) {
          await db.insert('items', item.toMap(), conflictAlgorithm: ConflictAlgorithm.ignore);
          n++;
          continue;
        }
        final cur = MediaItem.fromMap(rows.first);
        final takeBackup = it.progressMs > cur.progressMs;
        await db.update(
          'items',
          {
            'progress_ms': takeBackup ? it.progressMs : cur.progressMs,
            'duration_ms': takeBackup ? it.durationMs : cur.durationMs,
            'last_played_at': (it.lastPlayedAt ?? 0) > (cur.lastPlayedAt ?? 0)
                ? it.lastPlayedAt
                : cur.lastPlayedAt,
            'play_count': it.playCount > cur.playCount ? it.playCount : cur.playCount,
            'favorite': (it.favorite || cur.favorite) ? 1 : 0,
          },
          where: 'id = ?',
          whereArgs: [item.id],
        );
        n++;
      } catch (_) {
        // 单条失败不挡整批
      }
    }
    return n;
  }

  /// MediaItem 没提供 sourceId 的 copyWith,恢复挂靠时手工重建。
  MediaItem _reSource(MediaItem it, String? sid) => MediaItem(
        id: it.id,
        title: it.title,
        mediaUrl: it.mediaUrl,
        sourceId: sid,
        posterUrl: it.posterUrl,
        groupTitle: it.groupTitle,
        durationHint: it.durationHint,
        addedAt: it.addedAt,
        favorite: it.favorite,
        progressMs: it.progressMs,
        durationMs: it.durationMs,
        lastPlayedAt: it.lastPlayedAt,
        playCount: it.playCount,
        httpHeaders: it.httpHeaders,
      );

  /// 添加一个自定义 API 源。配置（搜索/详情模板、手动映射）序列化进 config 列。
  Future<Source> addApiSource({
    required String name,
    required String baseUrl,
    required ApiSourceConfig config,
  }) async {
    final db = await _db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final s = Source(
      id: newId(),
      name: name.trim().isEmpty ? Uri.tryParse(baseUrl)?.host ?? baseUrl : name.trim(),
      kind: SourceKind.api,
      location: baseUrl.trim(),
      addedAt: now,
      updatedAt: now,
      configJson: config.encode(),
    );
    await db.insert('sources', s.toMap());
    return s;
  }

  /// 更新一个 API 源的配置（编辑映射时用）。
  Future<void> updateApiSource(String id, {String? name, ApiSourceConfig? config}) async {
    final db = await _db;
    final patch = <String, Object?>{
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    };
    if (name != null) patch['name'] = name;
    if (config != null) patch['config'] = config.encode();
    await db.update('sources', patch, where: 'id = ?', whereArgs: [id]);
  }

  /// 把一批条目塞进库（已存在的跳过，保住进度和收藏）。
  /// 浏览页打开播放前调用，这样 API 源的播放进度也能正常记录。
  Future<void> upsertItems(List<MediaItem> items) async {
    final db = await _db;
    final batch = db.batch();
    for (final it in items) {
      _touch(it.id);
      batch.insert('items', it.toMap(), conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  /// 手动加一条直链。
  Future<MediaItem> addDirectUrl(String title, String url) async {    final db = await _db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final item = MediaItem(
      id: stableItemId('manual', url),
      sourceId: null,
      title: title.trim().isEmpty ? prettyTitle(url) : title.trim(),
      mediaUrl: url.trim(),
      addedAt: now,
    );
    await db.insert('items', item.toMap(), conflictAlgorithm: ConflictAlgorithm.ignore);
    return item;
  }

  /// 把选中的本地视频文件直接加进库。
  Future<int> addLocalFiles(List<String> paths) async {
    final db = await _db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = db.batch();
    var n = 0;
    for (final path in paths) {
      final id = stableItemId('local', path);
      batch.insert(
        'items',
        MediaItem(
          id: id,
          sourceId: null,
          title: prettyTitle(path),
          mediaUrl: path,
          addedAt: now,
        ).toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      n++;
    }
    await batch.commit(noResult: true);
    return n;
  }

  // --------------------------------------------------------------- settings

  Future<String?> getSetting(String key) async {
    final db = await _db;
    final rows = await db.query('kv', where: 'k = ?', whereArgs: [key], limit: 1);
    return rows.isEmpty ? null : rows.first['v'] as String?;
  }

  Future<void> setSetting(String key, String value) async {
    final db = await _db;
    await db.insert('kv', {'k': key, 'v': value}, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<bool> getBool(String key, {bool fallback = false}) async {
    final v = await getSetting(key);
    return v == null ? fallback : v == '1';
  }

  Future<void> setBool(String key, bool value) => setSetting(key, value ? '1' : '0');

  /// 备份用:按白名单把 kv 快照出来(只取存在的,空值跳过)。
  Future<Map<String, String>> kvSnapshot(List<String> keys) async {
    final db = await _db;
    final out = <String, String>{};
    for (final k in keys) {
      final rows = await db.query('kv', where: 'k = ?', whereArgs: [k], limit: 1);
      if (rows.isEmpty) continue;
      final v = rows.first['v'] as String?;
      if (v != null && v.isNotEmpty) out[k] = v;
    }
    return out;
  }

  // ------------------------------------------------------------ 搜索历史

  /// 搜索历史存 kv 里的一个 JSON 数组(最新在前,上限 20 条)。
  /// 去重/截断的纯逻辑在 core/search_history.dart,这里只管读写。
  static const _kSearchHistoryKey = 'search_history';
  static const kSearchHistoryCap = 20;

  Future<List<String>> searchHistory() async {
    final raw = await getSetting(_kSearchHistoryKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.map((e) => e.toString()).toList();
    } catch (_) {
      // 存坏了就当没有,不该让浏览页打不开
    }
    return const [];
  }

  Future<void> pushSearchHistory(String query) async {
    final merged = mergeSearchHistory(
      await searchHistory(),
      query,
      cap: kSearchHistoryCap,
    );
    await setSetting(_kSearchHistoryKey, jsonEncode(merged));
  }

  Future<void> removeSearchHistory(String query) async {
    final next = removeSearchHistoryEntry(await searchHistory(), query);
    await setSetting(_kSearchHistoryKey, jsonEncode(next));
  }

  Future<void> clearSearchHistory() => setSetting(_kSearchHistoryKey, '[]');

  /// 删除「离线缓存」分组的全部条目(文件由 DownloadManager.clearCacheDir 删)。
  /// 返回删除条数。
  Future<int> deleteCacheItems() async {
    final db = await _db;
    _touchAll();
    return await db.delete('items', where: "group_title = '离线缓存'");
  }

  /// 「清除全部数据」的当前口径:删条目(连带进度/收藏)和可再生成的缓存,
  /// 【源不动】—— 重新攒一套源的成本远高于重新拉条目。
  Future<void> wipeLibrary() async {
    final db = await _db;
    // 外键 CASCADE 只在删 sources 时生效;直接删 items 即可带走全部条目
    _touchAll();
    await db.delete('items');
    await db.delete('kv',
        where: 'k = ? OR k = ?',
        whereArgs: ['search_history', 'trending_cache_v1']);
  }

  static const _kDefaultUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36';
}
