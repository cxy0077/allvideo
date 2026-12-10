import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/models.dart';
import '../screens/player_screen.dart';
import '../state/library_state.dart';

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

/// 长按条目弹出的操作菜单。
Future<void> showItemActions(BuildContext context, MediaItem item) async {
  final state = LibraryState.of(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);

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
  } else if (action == _ItemAction.clear) {
    await state.clearProgress(item);
    messenger.showSnackBar(const SnackBar(content: Text('已清除进度，下次从头播放')));
  } else if (action == _ItemAction.copy) {
    await Clipboard.setData(ClipboardData(text: item.mediaUrl));
    messenger.showSnackBar(const SnackBar(content: Text('地址已复制')));
  } else if (action == _ItemAction.remove) {
    await state.removeItem(item);
  }
}

enum _ItemAction { fav, clear, copy, remove }
