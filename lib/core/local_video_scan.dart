import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../data/repository.dart';

/// 首次导入手机本地视频 —— 目标是「第一次打开,本地 tab 就有东西」。
///
/// 只负责第一次:
/// 1. 申请视频读取权限(Android 13+ 是 READ_MEDIA_VIDEO,老系统回落
///    READ_EXTERNAL_STORAGE;运行时权限必须由用户点一次允许);
/// 2. 扫描公共媒体目录(Movies / Download / DCIM / Pictures / Video),
///    有视频的目录建成「本地文件夹」源。
///
/// 之后的增量同步不归这里管:启动时的 LibraryState.rescanFolderSources()
/// 会自动重扫这些文件夹源,新放进去的视频自动出现。
///
/// 桌面端不适用(File 直读公共目录是 Android 的能力),iOS 相册视频
/// 走 PhotoLibrary 而非文件系统,也跳过 —— 两端都继续用「选文件/绑文件夹」。
class LocalScanResult {
  const LocalScanResult({
    required this.importedDirs,
    required this.totalVideos,
    this.permissionDenied = false,
  });

  /// 建成了几个文件夹源。
  final int importedDirs;

  /// 导入的视频总数。
  final int totalVideos;

  /// 用户没给权限(没扫成)。
  final bool permissionDenied;
}

Future<LocalScanResult> importPhoneVideosOnce(Repository repo) async {
  if (!Platform.isAndroid) {
    return const LocalScanResult(importedDirs: 0, totalVideos: 0);
  }

  // 13+ 用 videos;老系统 videos 不可用,回落 storage。
  var st = await Permission.videos.request();
  if (!st.isGranted) st = await Permission.storage.request();
  if (!st.isGranted) {
    return const LocalScanResult(importedDirs: 0, totalVideos: 0, permissionDenied: true);
  }

  // 外部存储根目录用 app 专属目录反推:/storage/emulated/<N>/Android/data/<pkg>/files。
  // 不写死 /storage/emulated/0 —— 工作资料夹(双开/企业空间)是 <N>=10。
  Directory? root;
  try {
    final appDir = await getExternalStorageDirectory();
    var d = appDir?.parent; // files -> <pkg>
    d = d?.parent; // <pkg> -> data
    d = d?.parent; // data -> Android
    root = d?.parent; // Android -> 存储根
  } catch (_) {}
  if (root == null) return const LocalScanResult(importedDirs: 0, totalVideos: 0);

  var dirs = 0;
  var videos = 0;
  for (final name in const ['Movies', 'Download', 'DCIM', 'Pictures', 'Video']) {
    final dir = Directory('${root.path}/$name');
    try {
      if (!await dir.exists()) continue;
    } catch (_) {
      continue; // 某些 ROM 上无权限的目录 exists() 也会抛
    }
    // importFolder:递归扫视频后缀、幂等入库(已有条目保进度保收藏)。
    // 没视频/读不了的目录返回 not ok,跳过即可 —— 不算错误。
    final r = await repo.importFolder('手机 · $name', dir.path);
    if (r.ok && r.total > 0) {
      dirs++;
      videos += r.total;
    }
  }
  return LocalScanResult(importedDirs: dirs, totalVideos: videos);
}
