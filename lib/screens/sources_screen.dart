import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/nav.dart';
import '../core/theme.dart';
import '../data/api_client.dart';
import '../data/repository.dart';
import '../models/api_source.dart';
import '../data/source_health.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

class SourcesScreen extends StatefulWidget {
  const SourcesScreen({super.key});

  @override
  State<SourcesScreen> createState() => _SourcesScreenState();
}

class _SourcesScreenState extends State<SourcesScreen> {
  /// API 源健康度(打开本页时读一次):常挂的源一眼可见。
  Map<String, SourceHealth> _health = const {};

  @override
  void initState() {
    super.initState();
    unawaited(SourceHealthStore.instance.loadAll().then((m) {
      if (mounted) setState(() => _health = m);
    }));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('源'),
        actions: [
          IconButton(
            tooltip: '测试所有源并清理死源',
            onPressed: _probeAll,
            icon: const Icon(Icons.health_and_safety_outlined, color: Colors.white),
          ),
        ],
      ),
      body: _SourcesBody(
        state: LibraryState.of(context),
        health: _health,
        onAdd: _showAddSheet,
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showAddSheet,
        icon: const Icon(Icons.add),
        label: const Text('添加源'),
      ),
    );
  }

  /// 源测活:对每个 API 源发一次极小的搜索请求(并发 6,单源 12s 超时),
  /// 成败写进健康度;测完弹结果,一键删除全部失败源。
  /// 场景:导入一大份社区订阅后,里面往往大半是死域名 —— 不清掉的话,
  /// 之后每次搜索都要陪它们等超时。
  Future<void> _probeAll() async {
    final state = LibraryState.of(context, listen: false);
    final sources = state.apiSources;
    final messenger = ScaffoldMessenger.of(context);
    if (sources.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('还没有 API 源,先添加/导入')));
      return;
    }

    var done = 0;
    var alive = 0;
    final dead = <Source>[];
    void progress() {
      messenger.showSnackBar(SnackBar(
        content: Text('测活中 $done/${sources.length}(存活 $alive)…'),
        duration: const Duration(days: 1),
      ));
    }

    progress();
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= sources.length) return;
        final s = sources[i];
        final sw = Stopwatch()..start();
        var ok = false;
        try {
          final r = await ApiClient
              .search(ApiSourceConfig.decode(s.configJson), s.location, '测',
                  sourceName: s.name)
              .timeout(const Duration(seconds: 12),
                  onTimeout: () => const ApiResult([], error: '超时'));
          ok = r.ok;
        } catch (_) {
          ok = false;
        }
        sw.stop();
        await SourceHealthStore.instance
            .record(s.id, ok: ok, elapsedMs: sw.elapsed.inMilliseconds);
        if (ok) {
          alive++;
        } else {
          dead.add(s);
        }
        done++;
        if (done % 5 == 0 || done == sources.length) progress();
      }
    }

    await Future.wait([for (var i = 0; i < 6; i++) worker()]);
    messenger.hideCurrentSnackBar();
    if (!mounted) return;

    // 健康度行跟着测活结果走
    final h = await SourceHealthStore.instance.loadAll();
    if (!mounted) return;
    setState(() => _health = h);

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('测活完成'),
        content: Text(
            '存活 $alive 个,失败 ${dead.length} 个。'
            '${dead.isEmpty ? '不用清理。' : '失败源已按失败标灰(本次排序垫底);死域名留着只会拖慢每次搜索,建议删除。'}',
            style: const TextStyle(color: Colors.white54, height: 1.6)),
        actions: [
          if (dead.isNotEmpty)
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF5C5C)),
              onPressed: () async {
                Navigator.of(ctx).pop();
                await state.deleteSources([for (final s in dead) s.id]);
                if (!mounted) return;
                messenger.showSnackBar(
                    SnackBar(content: Text('已删除 ${dead.length} 个失败源')));
              },
              child: Text('删除全部失败源(${dead.length})'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('先留着'),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ add flows

  Future<void> _showAddSheet() async {
    final messenger = ScaffoldMessenger.of(context);

    final choice = await showModalBottomSheet<_AddKind>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 16, 20, 12),
              child: Row(
                children: [
                  Icon(Icons.playlist_add, color: Colors.white38),
                  SizedBox(width: 10),
                  Text('添加源',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                ],
              ),
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('播放列表地址'),
              subtitle: const Text('填一个 M3U / M3U8 / TXT 的 http(s) 链接',
                  style: TextStyle(fontSize: 12, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop(_AddKind.url),
            ),
            ListTile(
              leading: const Icon(Icons.description_outlined),
              title: const Text('本地播放列表文件'),
              subtitle: const Text('选一个 .m3u / .m3u8 / .txt 文件',
                  style: TextStyle(fontSize: 12, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop(_AddKind.file),
            ),
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: const Text('扫描本地文件夹'),
              subtitle: const Text('把目录里的视频文件建成一个源',
                  style: TextStyle(fontSize: 12, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop(_AddKind.folder),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );

    if (choice == null || !mounted) return;

    // 不用 switch —— 每个分支都是 await，Dart 的 switch 语句要求 case 以 break 结尾，
    // 写 if/else 反而干净。
    if (choice == _AddKind.url) {
      await _addByUrl(messenger);
    } else if (choice == _AddKind.file) {
      await _addByFile(messenger);
    } else if (choice == _AddKind.folder) {
      await _addByFolder(messenger);
    }
  }

  Future<void> _addByUrl(ScaffoldMessengerState messenger) async {
    final state = LibraryState.of(context, listen: false);
    final name = TextEditingController();
    final url = TextEditingController();
    final formKey = GlobalKey<FormState>();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('播放列表地址'),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: name,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(hintText: '名称（可留空）'),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: url,
                autofocus: true,
                keyboardType: TextInputType.url,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(hintText: 'https://example.com/list.m3u'),
                validator: (v) {
                  final s = (v ?? '').trim();
                  if (s.isEmpty) return '请填写地址';
                  final uri = Uri.tryParse(s);
                  if (uri == null || !uri.hasScheme || !uri.hasAuthority) return '这不是一个合法的 URL';
                  return null;
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              if (formKey.currentState?.validate() ?? false) Navigator.of(ctx).pop(true);
            },
            child: const Text('导入'),
          ),
        ],
      ),
    );

    // 先取值再 dispose —— controller 一旦释放，.text 就读不到了。
    final address = url.text.trim();
    final rawName = name.text.trim();
    name.dispose();
    url.dispose();

    if (ok != true || !mounted) return;

    final host = Uri.tryParse(address)?.host ?? address;
    final label = rawName.isEmpty ? host : rawName;

    await _run(state, messenger, () => state.importUrl(label, address));
  }

  Future<void> _addByFile(ScaffoldMessengerState messenger) async {
    final state = LibraryState.of(context, listen: false);
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['m3u', 'm3u8', 'txt'],
    );
    final path = result?.files.single.path;
    if (path == null || !mounted) return;

    String content;
    try {
      content = await File(path).readAsString();
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('读不了这个文件：$e')));
      return;
    }
    await _run(state, messenger, () => state.importContent(prettyTitle(path), path, content));
  }

  Future<void> _addByFolder(ScaffoldMessengerState messenger) async {
    final state = LibraryState.of(context, listen: false);
    final dir = await FilePicker.platform.getDirectoryPath(dialogTitle: '选择包含视频的文件夹');
    if (dir == null || !mounted) return;

    // 不用 Iterable.lastOrNull —— 那是 package:collection 的扩展，核心库没有。
    final parts = dir.split(Platform.pathSeparator).where((s) => s.isNotEmpty).toList();
    final name = parts.isEmpty ? '本地文件夹' : parts.last;

    await _run(state, messenger, () => state.importFolder(name, dir));
  }

  Future<void> _run(LibraryState state, ScaffoldMessengerState messenger,
      Future<ImportOutcome> Function() action) async {
    messenger.showSnackBar(const SnackBar(content: Text('正在导入…')));
    final outcome = await action();
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(outcome.ok
          ? '导入完成：共 ${outcome.total} 条，新增 ${outcome.added} 条'
          : '导入失败：${outcome.message}'),
      duration: Duration(seconds: outcome.ok ? 3 : 6),
    ));
  }
}

enum _AddKind { url, file, folder }

// --------------------------------------------------------------------- list

class _SourcesBody extends StatelessWidget {
  const _SourcesBody({required this.state, required this.health, required this.onAdd});
  final LibraryState state;
  final Map<String, SourceHealth> health;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    if (state.loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (state.sources.isEmpty) {
      return EmptyState(
        icon: Icons.source_outlined,
        title: '还没有任何源',
        hint: '源就是「一批可播放条目的来源」：\n'
            '· 一个 M3U 播放列表地址\n'
            '· 一个本地的 .m3u 文件\n'
            '· 一个装满视频的本地文件夹\n\n'
            '请只导入你有权访问的内容。',
        action: FilledButton.icon(
          onPressed: onAdd,
          icon: const Icon(Icons.add, size: 18),
          label: const Text('添加源'),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
      itemCount: state.sources.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (_, i) =>
          _SourceCard(source: state.sources[i], state: state, health: health),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({required this.source, required this.state, required this.health});
  final Source source;
  final LibraryState state;
  final Map<String, SourceHealth> health;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: kSurfaceColor,
      shape: RoundedRectangleBorder(borderRadius: kCardRadius),
      child: InkWell(
        borderRadius: kCardRadius,
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => SourceItemsScreen(sourceId: source.id, title: source.name),
        )),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: const Color(0xFF00CC36).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(
                  source.kind == SourceKind.folder
                      ? Icons.folder
                      : source.kind == SourceKind.api
                          ? Icons.cloud_outlined
                          : Icons.playlist_play,
                  color: const Color(0xFF86E086),
                  size: 22,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(source.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 15)),
                    const SizedBox(height: 3),
                    Text(_subtitle(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white38, fontSize: 11.5)),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                color: kElevatedSurfaceColor,
                icon: const Icon(Icons.more_vert, color: Colors.white38),
                onSelected: (v) => _onMenu(context, v),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'refresh', child: _MenuRow(Icons.refresh, '刷新')),
                  PopupMenuItem(value: 'copy', child: _MenuRow(Icons.link, '复制位置')),
                  PopupMenuItem(
                      value: 'delete',
                      child: _MenuRow(Icons.delete_outline, '删除源', danger: true)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _subtitle() {
    final base = '${source.kind.label} · ${source.itemCount} 条';
    // API 源显示健康度(搜索成功率/平均延迟):常挂的源一眼可见,
    // 有数据时优先于「更新于」—— 对 API 源来说搜索好不好用更重要。
    if (source.kind == SourceKind.api) {
      final h = health[source.id];
      if (h != null && (h.ok + h.fail) > 0) return '$base · ${h.label}';
    }
    final upd = source.updatedAt;
    return upd == null ? base : '$base · 更新于 ${formatRelative(upd)}';
  }

  Future<void> _onMenu(BuildContext context, String action) async {
    final messenger = ScaffoldMessenger.of(context);

    if (action == 'refresh') {
      messenger.showSnackBar(SnackBar(content: Text('正在刷新「${source.name}」…')));
      final r = await state.refresh(source);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(
        content: Text(r.ok ? '刷新完成：新增 ${r.added} 条，共 ${r.total} 条' : '刷新失败：${r.message}'),
      ));
      return;
    }

    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: source.location));
      messenger.showSnackBar(const SnackBar(content: Text('位置已复制')));
      return;
    }

    if (action == 'delete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
          backgroundColor: kElevatedSurfaceColor,
          title: Text('删除「${source.name}」？'),
          content: Text('该源下的 ${source.itemCount} 条条目、收藏和观看进度会一起删除，无法恢复。',
              style: const TextStyle(color: Colors.white54, height: 1.6)),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF5C5C)),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (ok == true) await state.deleteSource(source);
    }
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow(this.icon, this.text, {this.danger = false});
  final IconData icon;
  final String text;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final color = danger ? const Color(0xFFFF6B6B) : Colors.white;
    return Row(children: [
      Icon(icon, size: 18, color: color),
      const SizedBox(width: 12),
      Text(text, style: TextStyle(color: color)),
    ]);
  }
}

/// 点进某个源，看它下面的所有条目。
class SourceItemsScreen extends StatelessWidget {
  const SourceItemsScreen({super.key, required this.sourceId, required this.title});

  final String sourceId;
  final String title;

  @override
  Widget build(BuildContext context) {
    final state = LibraryState.of(context);
    final items = state.items.where((e) => e.sourceId == sourceId).toList();

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: items.isEmpty
          ? const EmptyState(
              icon: Icons.inbox_outlined,
              title: '这个源里没有条目',
              hint: '刷新一下试试，或者源本身是空的',
            )
          : GridView.builder(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 150,
                mainAxisSpacing: 14,
                crossAxisSpacing: 10,
                childAspectRatio: 0.46,
              ),
              itemCount: items.length,
              itemBuilder: (_, i) => MediaCard(
                item: items[i],
                onTap: () => openPlayer(context, items, i),
                onLongPress: () => showItemActions(context, items[i]),
                onToggleFavorite: () => state.toggleFavorite(items[i]),
              ),
            ),
    );
  }
}
