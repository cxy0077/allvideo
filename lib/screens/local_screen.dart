import 'package:flutter/material.dart';

import '../core/nav.dart';
import '../core/theme.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

/// 「本地」tab:手机本地视频文件的家(用户要求的独立 tab)。
///
/// 收录两种条目:
/// - 右下角 FAB / 我的页入口手动选进来的文件(sourceId 为 null);
/// - 「源管理」里扫描本地文件夹得到的条目(所属源 kind == folder)。
/// 在线流(M3U / API)一律不进这里 —— 那些在收藏页。
/// 行样式只有名字(用户要求):本地文件没有海报,缩略图位置永远是首字色块,
/// 对本地列表纯属噪音。
class LocalScreen extends StatefulWidget {
  const LocalScreen({super.key});

  @override
  State<LocalScreen> createState() => _LocalScreenState();
}

class _LocalScreenState extends State<LocalScreen> {
  @override
  Widget build(BuildContext context) {
    final state = LibraryState.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('本地视频')),
      body: _LocalBody(state: state),
      // 添加入口就长在本页:进了这个 tab 就看得见,不用记图标在哪
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => pickAndAddLocalVideos(context),
        tooltip: '添加本地视频文件',
        icon: const Icon(Icons.video_file_outlined),
        label: const Text('本地视频'),
      ),
    );
  }
}

class _LocalBody extends StatelessWidget {
  const _LocalBody({required this.state});

  final LibraryState state;

  @override
  Widget build(BuildContext context) {
    if (state.loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    final folderIds =
        state.sources.where((s) => s.kind == SourceKind.folder).map((s) => s.id).toSet();
    final items = state.items
        .where((e) => e.sourceId == null || folderIds.contains(e.sourceId))
        .toList()
      // 新加的在最顶上 —— 「加完立刻看见」是本地 tab 存在的全部意义
      ..sort((a, b) => b.addedAt.compareTo(a.addedAt));

    if (items.isEmpty) {
      return EmptyState(
        icon: Icons.video_file_outlined,
        title: '还没有本地视频',
        hint: '点右下角「本地视频」选手机里的视频文件,\n加进来就能直接播放。',
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: items.length,
      itemBuilder: (_, i) => MediaRow(
        item: items[i],
        onTap: () => openPlayer(context, items, i),
        onLongPress: () => showItemActions(context, items[i]),
      ),
    );
  }
}
