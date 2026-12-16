import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/local_video_scan.dart';
import '../core/nav.dart';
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
  /// 首次自动导入只在本页尝试一次(库加载完之前先挂起等下一轮)。
  bool _firstImportTried = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // LibraryState 是 InheritedNotifier:loading 从 true 翻成 false 时
    // 这里会被再叫一次,正好补上首次导入的触发时机。
    unawaited(_maybeFirstImport());
  }

  /// 第一次进「本地」tab 且本地空空如也时,自动导入手机里的视频:
  /// 申请一次读取权限、扫公共媒体目录、建成文件夹源 —— 之后的增量
  /// 同步由启动时的自动重扫接手。被拒/没扫到也不再自动打扰,
  /// 空状态里留了手动入口(绑定文件夹 / 右下角选文件)。
  Future<void> _maybeFirstImport() async {
    if (_firstImportTried) return;
    final state = LibraryState.of(context, listen: false);
    if (state.loading) return;
    _firstImportTried = true;

    if (await state.repository.getBool('local_first_scan_done', fallback: false)) return;
    final hasLocal = state.items.any((e) => e.sourceId == null) ||
        state.sources.any((s) => s.kind == SourceKind.folder);
    if (hasLocal) {
      // 已经有本地内容(手动加过/绑过):只把标记置上,别打扰
      await state.repository.setBool('local_first_scan_done', true);
      return;
    }

    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(
      content: Text('首次使用:正在扫描手机里的视频…'),
      duration: Duration(seconds: 60),
    ));
    final r = await importPhoneVideosOnce(state.repository);
    // 无论成没成都置标记:被拒后反复弹权限框比空 tab 更烦人
    await state.repository.setBool('local_first_scan_done', true);
    await Future.wait([state.reloadItems(), state.reloadSources()]);
    if (!mounted) return;
    messenger.hideCurrentSnackBar();
    if (r.importedDirs > 0) {
      messenger.showSnackBar(SnackBar(
        content: Text('已导入手机里的 ${r.totalVideos} 个视频'
            '(${r.importedDirs} 个文件夹,以后新放进去的会自动同步)'),
        duration: const Duration(seconds: 5),
      ));
    } else if (r.permissionDenied) {
      messenger.showSnackBar(const SnackBar(
        content: Text('没拿到视频读取权限:点右下角「本地视频」手动选,'
            '或点下方「绑定视频文件夹」再试一次'),
        duration: const Duration(seconds: 6),
      ));
    }
  }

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

  /// 空状态里的「绑定视频文件夹」:选一次目录,以后启动自动重扫同步。
  /// 和源管理里的「本地文件夹」是同一条 importFolder 路径(幂等)。
  Future<void> _bindFolder(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final dir =
        await FilePicker.platform.getDirectoryPath(dialogTitle: '选择视频所在文件夹');
    if (dir == null) return;
    // 不用 Iterable.lastOrNull —— 那是 package:collection 的扩展,核心库没有。
    final parts = dir.split(Platform.pathSeparator).where((s) => s.isNotEmpty).toList();
    final name = parts.isEmpty ? '本地文件夹' : parts.last;
    final r = await state.importFolder(name, dir);
    if (!context.mounted) return;
    messenger.showSnackBar(SnackBar(
      content: Text(r.ok
          ? '已绑定:共 ${r.total} 个视频,以后新放进去的会自动同步'
          : '导入失败:${r.message}'),
      duration: const Duration(seconds: 5),
    ));
  }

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
        hint: '点右下角「本地视频」挑文件,或者绑定一个文件夹 ——\n'
            '绑定后每次打开 App 都会自动把里面新放的视频\n同步进来,不用再手动加。',
        action: FilledButton.tonal(
          onPressed: () => _bindFolder(context),
          child: const Text('绑定视频文件夹'),
        ),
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
