import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'app.dart';
import 'core/database.dart';
import 'data/repository.dart';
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

  final state = LibraryState(Repository(Db.instance.database));

  // 先跑起来再异步加载，避免数据库慢的时候白屏卡住启动。
  runApp(LibraryState.wrap(state: state, child: const AllVideoApp()));
  unawaited(state.load());
}
