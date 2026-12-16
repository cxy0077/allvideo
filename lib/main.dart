import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'app.dart';
import 'core/database.dart';
import 'data/backup.dart';
import 'data/downloader.dart';
import 'data/repository.dart';
import 'data/source_health.dart';
import 'state/library_state.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 必须在任何 Player 创建之前调用：它负责把 libmpv 的原生库解出来并加载。
  MediaKit.ensureInitialized();

  // Android 上默认竖屏，播放页里 SystemChrome 会自己放开方向。
  await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);

  final repo = Repository(Db.instance.database);
  final state = LibraryState(repo);

  // 源健康度统计(kv 里滚动窗口):聚合搜索顺手记,换源排序/源管理展示用。
  // 不接也只是没有统计,不影响任何主流程。
  SourceHealthStore.instance.attach(Db.instance.database);

  // 上次没下完的离线缓存任务接着下(直链按半成品续传、HLS 跳过已有分片)
  unawaited(DownloadManager.instance.restore(repo, onRegistered: state.reloadItems));

  // 先跑起来再异步加载，避免数据库慢的时候白屏卡住启动。
  runApp(LibraryState.wrap(state: state, child: const AllVideoApp()));
  unawaited(state.load());
  // 库加载完看一眼自动备份:距上次超过一周就静默导一份到文档目录(保留 3 份)
  unawaited(state.load().then((_) => SourceBackup.autoBackupOnce(repo)));
}
