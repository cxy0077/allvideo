import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
// analyzer 会报 unnecessary_import，说 sqflite_common_ffi 已经提供了同样的符号。
// 但这个 import 不能删：sqflite 这个包负责注册 Android/iOS 上的 MethodChannel
// 工厂，sqflite_common_ffi 只在桌面端提供 FFI 工厂。删了移动端就没有 factory 了。
// ignore: unnecessary_import
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 全局唯一的数据库句柄。所有数据都在这一个 SQLite 文件里，卸载即清空，不上云。
class Db {
  Db._();
  static final Db instance = Db._();

  Database? _db;

  Future<Database> get database async => _db ??= await _open();

  static const _version = 2;

  Future<Database> _open() async {
    final dir = await _dataDir();
    final path = p.join(dir.path, 'allvideo.db');

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }

    return openDatabase(
      path,
      version: _version,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
        await db.execute('PRAGMA journal_mode = WAL');
      },
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE sources (
            id         TEXT PRIMARY KEY,
            name       TEXT NOT NULL,
            kind       TEXT NOT NULL,
            location   TEXT NOT NULL,
            added_at   INTEGER NOT NULL,
            updated_at INTEGER,
            config     TEXT
          )
        ''');
        await db.execute('''
          CREATE TABLE items (
            id             TEXT PRIMARY KEY,
            source_id      TEXT,
            title          TEXT NOT NULL,
            media_url      TEXT NOT NULL,
            poster_url     TEXT,
            group_title    TEXT,
            duration_hint  INTEGER NOT NULL DEFAULT -1,
            added_at       INTEGER NOT NULL,
            favorite       INTEGER NOT NULL DEFAULT 0,
            progress_ms    INTEGER NOT NULL DEFAULT 0,
            duration_ms    INTEGER NOT NULL DEFAULT 0,
            last_played_at INTEGER,
            play_count     INTEGER NOT NULL DEFAULT 0,
            http_headers   TEXT,
            CONSTRAINT fk_source FOREIGN KEY (source_id)
              REFERENCES sources(id) ON DELETE CASCADE
          )
        ''');
        await db.execute('CREATE INDEX idx_items_source ON items(source_id)');
        await db.execute('CREATE INDEX idx_items_played ON items(last_played_at DESC)');
        await db.execute('CREATE INDEX idx_items_fav ON items(favorite)');
        await db.execute('CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)');
      },
      onUpgrade: (db, from, to) async {
        // v2: API 源的接口模板 / 手动映射存在 sources.config 里
        if (from < 2) {
          await db.execute('ALTER TABLE sources ADD COLUMN config TEXT');
        }
      },
    );
  }

  /// 移动端放 documents，桌面端放 applicationSupport（Windows 的 AppData\Roaming）。
  Future<Directory> _dataDir() async {
    if (Platform.isAndroid || Platform.isIOS) {
      return getApplicationDocumentsDirectory();
    }
    return getApplicationSupportDirectory();
  }

  /// 设置里「清除全部数据」用。
  Future<void> wipe() async {
    final db = await database;
    await db.delete('items');
    await db.delete('sources');
    await db.delete('kv');
  }
}
