import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/downloader.dart';
import '../models/models.dart';
import '../screens/player_screen.dart';
import '../state/library_state.dart';
import 'share_link.dart' show webPlayerShareLinkProbed;

/// 选本地视频文件并入库 —— 片库页的 FAB 和「我的」页入口共用同一份逻辑,
/// 两处各自实现会越改越歪(进度提示/入库/刷新的细节容易不同步)。
Future<void> pickAndAddLocalVideos(BuildContext context) async {
  final state = LibraryState.of(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final result = await FilePicker.platform.pickFiles(
    type: FileType.video,
    allowMultiple: true,
  );
  if (result == null || !context.mounted) return;

  final paths = result.files.map((f) => f.path).whereType<String>().toList();
  if (paths.isEmpty) return;
  final n = await state.repository.addLocalFiles(paths);
  await state.reloadItems();
  // 加完自动切到「最近」视图:新加的条目还没收藏、还没播放,
  // 停在「收藏」筛选下用户会觉得"加成功了却找不到"(真实踩过的坑)。
  // 「最近」按 播放时间/添加时间 倒序,刚加的就在最顶上。
  state.setFilter(LibraryFilter.history);
  if (!context.mounted) return;
  messenger.showSnackBar(
      SnackBar(content: Text('已加入 $n 个本地视频,在「收藏」页的「最近」里')));
}

/// 进入播放页，返回后自动把库里的进度刷新一遍。
///
/// 播放中每 5 秒落一次盘，但内存里的列表是旧快照 —— 不刷新的话，
/// 退出播放页看到的还是「未观看」，体验很割裂。
Future<void> openPlayer(BuildContext context, List<MediaItem> items, int index) async {
  await Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => PlayerScreen(items: items, initialIndex: index),
  ));
  if (!context.mounted) return;
  await LibraryState.of(context, listen: false).reloadItems();
}

// webPlayerShareLink 已挪到 core/share_link.dart(播放页也要用,
// 放这里会跟 player_screen 形成循环 import)。

/// 长按条目弹出的操作菜单。
Future<void> showItemActions(BuildContext context, MediaItem item) async {
  final state = LibraryState.of(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);

  final dm = DownloadManager.instance;
  final activeTask = dm.taskFor(item.mediaUrl);
  final isNet = item.mediaUrl.startsWith('http://') || item.mediaUrl.startsWith('https://');
  final isCache = await DownloadManager.isLocalCachePath(item.mediaUrl);

  final action = await showModalBottomSheet<_ItemAction>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
            ),
          ),
          ListTile(
            leading: Icon(item.favorite ? Icons.favorite : Icons.favorite_border),
            title: Text(item.favorite ? '取消收藏' : '收藏'),
            onTap: () => Navigator.of(ctx).pop(_ItemAction.fav),
          ),
          if (isNet && activeTask == null && !isCache)
            ListTile(
              leading: const Icon(Icons.download_for_offline_outlined),
              title: const Text('下载到本地'),
              subtitle: const Text('单条直链文件；HLS 流不支持',
                  style: TextStyle(fontSize: 12, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop(_ItemAction.download),
            ),
          if (activeTask != null)
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('取消下载'),
              onTap: () => Navigator.of(ctx).pop(_ItemAction.cancelDownload),
            ),
          if (isCache)
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Color(0xFFFF6B6B)),
              title: const Text('删除本地缓存', style: TextStyle(color: Color(0xFFFF6B6B))),
              onTap: () => Navigator.of(ctx).pop(_ItemAction.deleteCache),
            ),
          if (item.hasProgress)
            ListTile(
              leading: const Icon(Icons.replay),
              title: const Text('清除观看进度'),
              onTap: () => Navigator.of(ctx).pop(_ItemAction.clear),
            ),
          ListTile(
            leading: const Icon(Icons.link),
            title: const Text('复制播放地址'),
            onTap: () => Navigator.of(ctx).pop(_ItemAction.copy),
          ),
          ListTile(
            leading: const Icon(Icons.ios_share),
            title: const Text('分享网页播放链接'),
            subtitle: const Text('复制一个浏览器打开即看的链接',
                style: TextStyle(fontSize: 12, color: Colors.white38)),
            onTap: () => Navigator.of(ctx).pop(_ItemAction.shareWeb),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline, color: Color(0xFFFF6B6B)),
            title: const Text('从库里移除', style: TextStyle(color: Color(0xFFFF6B6B))),
            onTap: () => Navigator.of(ctx).pop(_ItemAction.remove),
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );

  if (action == null) return;

  // 用 if / else 而不是 switch —— Dart 的 switch 语句要求每个非空 case 以
  // break / return 结尾，这里每个分支都是 await，写 break 反而啰嗦。
  if (action == _ItemAction.fav) {
    await state.toggleFavorite(item);
  } else if (action == _ItemAction.download) {
    final err = await dm.start(
      item,
      state.repository,
      // 下完注册进库之后刷新列表，否则新条目要等别的操作才出现
      onRegistered: state.reloadItems,
    );
    messenger.showSnackBar(SnackBar(content: Text(err ?? '开始缓存：${item.title}')));
  } else if (action == _ItemAction.cancelDownload) {
    await dm.cancel(item.mediaUrl);
  } else if (action == _ItemAction.deleteCache) {
    await dm.deleteCache(item, state.repository);
    await state.reloadItems();
    messenger.showSnackBar(const SnackBar(content: Text('本地缓存已删除')));
  } else if (action == _ItemAction.clear) {
    await state.clearProgress(item);
    messenger.showSnackBar(const SnackBar(content: Text('已清除进度，下次从头播放')));
  } else if (action == _ItemAction.copy) {
    await Clipboard.setData(ClipboardData(text: item.mediaUrl));
    messenger.showSnackBar(const SnackBar(content: Text('地址已复制')));
  } else if (action == _ItemAction.shareWeb) {
    // 扩展名认不出的地址要先探测(最多 8s),给个「正在生成」的过渡提示
    messenger.showSnackBar(const SnackBar(
      content: Text('正在生成分享链接…'),
      duration: Duration(seconds: 10),
    ));
    final link = await webPlayerShareLinkProbed(item.mediaUrl);
    await Clipboard.setData(ClipboardData(text: link));
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
        const SnackBar(content: Text('链接已复制，发给任何人，浏览器打开即看')));
  } else if (action == _ItemAction.remove) {
    // 缓存条目连文件一起删，别留孤儿文件占空间
    if (isCache) {
      await dm.deleteCache(item, state.repository);
      await state.reloadItems();
    } else {
      await state.removeItem(item);
    }
  }
}

enum _ItemAction { fav, clear, copy, shareWeb, remove, download, cancelDownload, deleteCache }
