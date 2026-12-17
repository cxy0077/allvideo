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

  // 崩溃日志:未捕获的异常落 kv(截断到 2000 字),设置 → 调试 →
  // 「上次异常」里看。以后报问题不再是一句"闪退了",而是一行能定位的栈。
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    unawaited(_recordCrash(repo, details.exceptionAsString()));
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    unawaited(_recordCrash(repo, '$error\n$stack'));
    return true; // 吞掉,不让它把进程带崩(和默认行为一致)
  };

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

/// 异常落盘:前缀时间戳,截断防爆 kv;写失败静默(异常钩子里不能再抛)。
Future<void> _recordCrash(Repository repo, String text) async {
  try {
    final t = text.length > 2000 ? text.substring(0, 2000) : text;
    await repo.setSetting('last_crash', '${DateTime.now()} | $t');
  } catch (_) {}
}
