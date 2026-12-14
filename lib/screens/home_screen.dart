import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/episode.dart';
import '../core/nav.dart';
import '../core/theme.dart';
import '../data/downloader.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final TextEditingController _search = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _pickLocalFiles() async {
    final state = LibraryState.of(context, listen: false);
    final result = await FilePicker.platform.pickFiles(type: FileType.video, allowMultiple: true);
    if (result == null || !mounted) return;

    final paths = result.files.map((f) => f.path).whereType<String>().toList();
    if (paths.isEmpty) return;

    final n = await state.repository.addLocalFiles(paths);
    await state.reloadItems();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已加入 $n 个文件')));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        // 爱奇艺式顶栏：常驻搜索框，而不是藏在图标后面
        title: TextField(
          controller: _search,
          textInputAction: TextInputAction.search,
          onChanged: (v) {
            setState(() {});
            // 200ms 去抖：每个键都重排整库，在大库上会肉眼可见地卡
            _debounce?.cancel();
            _debounce = Timer(const Duration(milliseconds: 200), () {
              if (mounted) LibraryState.of(context, listen: false).setQuery(v);
            });
          },
          style: const TextStyle(fontSize: 14, color: Colors.white),
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: kElevatedSurfaceColor,
            hintText: '搜索片名 / 分组',
            hintStyle: const TextStyle(color: Colors.white30, fontSize: 13),
            prefixIcon: const Icon(Icons.search, size: 18, color: Colors.white38),
            suffixIcon: _search.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.close, size: 16, color: Colors.white54),
                    onPressed: () {
                      _search.clear();
                      setState(() {});
                      LibraryState.of(context, listen: false).setQuery('');
                    },
                  ),
            contentPadding: const EdgeInsets.symmetric(vertical: 9, horizontal: 14),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(20),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        actions: [
          IconButton(
            tooltip: '添加本地视频文件',
            icon: const Icon(Icons.add_circle_outline),
            onPressed: _pickLocalFiles,
          ),
        ],
      ),
      // _LibraryBody 是唯一订阅 LibraryState 的节点，AppBar 不跟着重建。
      body: Column(
        children: [
          // 离线缓存进度条：有活动任务时才占位
          ListenableBuilder(
            listenable: DownloadManager.instance,
            builder: (context, _) {
              final active = DownloadManager.instance.active;
              if (active.isEmpty) return const SizedBox.shrink();
              final t = active.first;
              return Container(
                width: double.infinity,
                color: kElevatedSurfaceColor,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        value: t.total > 0 ? t.ratio : null,
                        color: const Color(0xFF00CC36),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(t.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 12)),
                          Text(
                            t.total > 0
                                ? '缓存中 ${_mb(t.received)} / ${_mb(t.total)}'
                                : '缓存中 ${_mb(t.received)}',
                            style: const TextStyle(color: Colors.white38, fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '取消',
                      visualDensity: VisualDensity.compact,
                      iconSize: 16,
                      icon: const Icon(Icons.close, color: Colors.white54),
                      onPressed: () => DownloadManager.instance.cancel(t.url),
                    ),
                  ],
                ),
              );
            },
          ),
          const Expanded(child: _LibraryBody()),
        ],
      ),
    );
  }

  static String _mb(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)} MB';
}

class _LibraryBody extends StatelessWidget {
  const _LibraryBody();

  @override
  Widget build(BuildContext context) =>
      _LibraryContent(state: LibraryState.of(context));
}

class _LibraryContent extends StatefulWidget {
  const _LibraryContent({required this.state});
  final LibraryState state;

  @override
  State<_LibraryContent> createState() => _LibraryContentState();
}

class _LibraryContentState extends State<_LibraryContent> {
  bool _gridView = true;
  bool _grouped = true;

  @override
  Widget build(BuildContext context) {
    final state = widget.state;

    if (state.loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (state.items.isEmpty) {
      return EmptyState(
        icon: Icons.movie_creation_outlined,
        title: '库里还是空的',
        hint: '去「源」页面导入一个 M3U 播放列表，\n或者点右上角把本地视频文件加进来。\n\n所有数据只存在这台设备上。',
        action: FilledButton.icon(
          onPressed: _pickLocalFiles,
          icon: const Icon(Icons.folder_open, size: 18),
          label: const Text('添加本地文件'),
        ),
      );
    }

    final visible = state.visible;
    final continueList = state.continueWatching;
    final showContinue =
        continueList.isNotEmpty && state.filter == LibraryFilter.all && state.query.isEmpty;

    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(child: _FilterBar(state: state)),

        if (showContinue) ...[
          // 爱奇艺式头图 banner：继续观看的第一条做大图
          SliverToBoxAdapter(
            child: _HeroBanner(
              item: continueList.first,
              onTap: () => openPlayer(context, continueList, 0),
            ),
          ),
          if (continueList.length > 1) ...[
            const SliverToBoxAdapter(child: _RailHeader(title: '继续观看')),
            SliverToBoxAdapter(
              child: SizedBox(
                height: 168,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: continueList.length - 1,
                  separatorBuilder: (_, __) => const SizedBox(width: 10),
                  itemBuilder: (_, i) => ContinueCard(
                    item: continueList[i + 1],
                    onTap: () => openPlayer(context, continueList, i + 1),
                  ),
                ),
              ),
            ),
          ],
        ],

        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
            child: Row(
              children: [
                Text('${visible.length} 条',
                    style: const TextStyle(color: Colors.white38, fontSize: 12)),
                const Spacer(),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: _grouped ? '平铺' : '按剧分组',
                  iconSize: 18,
                  icon: Icon(
                    _grouped ? Icons.view_list_outlined : Icons.video_library_outlined,
                    color: _grouped ? const Color(0xFF86E086) : Colors.white38,
                  ),
                  onPressed: () => setState(() => _grouped = !_grouped),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: _gridView ? '切到列表（退出分组视图）' : '切到网格（退出分组视图）',
                  iconSize: 18,
                  icon: Icon(_gridView ? Icons.view_list : Icons.grid_view, color: Colors.white38),
                  // 分组视图下这两个按钮不是死的：点它们就退出 rail 回到平铺
                  onPressed: () => setState(() {
                    _grouped = false;
                    _gridView = !_gridView;
                  }),
                ),
              ],
            ),
          ),
        ),

        if (visible.isEmpty)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyState(
              icon: Icons.search_off,
              title: '没有匹配的条目',
              hint: '换个筛选条件或搜索词试试',
            ),
          )
        else if (_grouped)
          // 爱奇艺式横向 rail：一部剧一条，点「更多」进该组的完整列表
          ..._railSlivers(state)
        else if (_gridView)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 150,
                mainAxisSpacing: 14,
                crossAxisSpacing: 10,
                childAspectRatio: 0.46,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, i) => MediaCard(
                  item: visible[i],
                  onTap: () => openPlayer(context, visible, i),
                  onLongPress: () => showItemActions(context, visible[i]),
                  onToggleFavorite: () => state.toggleFavorite(visible[i]),
                ),
                childCount: visible.length,
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 24),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, i) => MediaRow(
                  item: visible[i],
                  onTap: () => openPlayer(context, visible, i),
                  onLongPress: () => showItemActions(context, visible[i]),
                ),
                childCount: visible.length,
              ),
            ),
          ),
      ],
    );
  }

  List<Widget> _railSlivers(LibraryState state) {
    final groups = state.seriesGroups;
    // 最近看过的剧排前面，没看过的按剧名垫后
    final keys = groups.keys.toList()
      ..sort((a, b) {
        int latest(List<MediaItem> l) => l.fold<int>(
            0, (m, e) => e.lastPlayedAt != null && e.lastPlayedAt! > m ? e.lastPlayedAt! : m);
        final la = latest(groups[a]!);
        final lb = latest(groups[b]!);
        if (la != lb) return lb.compareTo(la);
        return a.compareTo(b);
      });

    return [
      for (final k in keys) ...[
        SliverToBoxAdapter(
          child: _RailHeader(
            title: k,
            subtitle: _groupSubtitle(groups[k]!),
            onMore: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => GroupItemsScreen(title: k)),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: SizedBox(
            // 228 = 海报 177 + 间距 6 + 两行标题 32.5 + 系统字体放大余量。
            // rail 卡片关掉 groupTitle（rail 头已显示组名），否则固定高度必溢出
            height: 228,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: groups[k]!.length,
              separatorBuilder: (_, __) => const SizedBox(width: 10),
              itemBuilder: (context, i) {
                final items = groups[k]!;
                return SizedBox(
                  width: 118,
                  child: MediaCard(
                    item: items[i],
                    showGroupTitle: false,
                    onTap: () => openPlayer(context, items, i),
                    onLongPress: () => showItemActions(context, items[i]),
                  ),
                );
              },
            ),
          ),
        ),
      ],
      const SliverToBoxAdapter(child: SizedBox(height: 24)),
    ];
  }

  String _groupSubtitle(List<MediaItem> items) {
    final eps = items.map((e) => parseEpisode(e.title)?.episode).whereType<int>().toList();
    var s = eps.length == items.length && eps.isNotEmpty ? '${eps.length} 集' : '${items.length} 条';
    final watched = items.where((e) => e.hasProgress && !e.isFinished).toList();
    if (watched.isNotEmpty) {
      watched.sort((a, b) => (a.lastPlayedAt ?? 0).compareTo(b.lastPlayedAt ?? 0));
      final ep = parseEpisode(watched.last.title)?.episode;
      if (ep != null) s += ' · 看到第 $ep 集';
    }
    return s;
  }

  Future<void> _pickLocalFiles() async {
    final state = widget.state;
    final result = await FilePicker.platform.pickFiles(type: FileType.video, allowMultiple: true);
    if (result == null || !mounted) return;

    final paths = result.files.map((f) => f.path).whereType<String>().toList();
    if (paths.isEmpty) return;

    final n = await state.repository.addLocalFiles(paths);
    await state.reloadItems();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已加入 $n 个文件')));
  }
}

/// rail 头：左竖条 + 标题 + 副标题 + 更多。爱奇艺首页内容区的标准样式。
class _RailHeader extends StatelessWidget {
  const _RailHeader({required this.title, this.subtitle, this.onMore});

  final String title;
  final String? subtitle;
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 8, 8),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 14,
            decoration:
                BoxDecoration(color: const Color(0xFF00CC36), borderRadius: BorderRadius.circular(2)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
          if (subtitle != null)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Text(subtitle!, style: const TextStyle(color: Colors.white38, fontSize: 11.5)),
            ),
          if (onMore != null)
            InkWell(
              onTap: onMore,
              borderRadius: BorderRadius.circular(12),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('更多', style: TextStyle(color: Colors.white38, fontSize: 12)),
                    Icon(Icons.chevron_right, size: 16, color: Colors.white38),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 头图 banner：继续观看的第一条做 16:8 大图 + 底部渐变 + 进度 + 播放钮。
class _HeroBanner extends StatelessWidget {
  const _HeroBanner({required this.item, required this.onTap});

  final MediaItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final poster = item.posterUrl;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: GestureDetector(
        onTap: onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: AspectRatio(
            aspectRatio: 16 / 8,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (poster != null && poster.isNotEmpty)
                  Image.network(
                    poster,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFF1B1B22)),
                  )
                else
                  const ColoredBox(color: Color(0xFF1B1B22)),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Colors.black87],
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.bottomLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 70, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          item.hasProgress
                              ? '看到 ${(item.progressRatio * 100).round()}% · 点击继续'
                              : '点击开始播放',
                          style: const TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                        if (item.hasProgress) ...[
                          const SizedBox(height: 6),
                          ProgressBar(ratio: item.progressRatio),
                        ],
                      ],
                    ),
                  ),
                ),
                const Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: EdgeInsets.only(right: 18),
                    child: CircleAvatar(
                      radius: 23,
                      backgroundColor: Color(0xCC00CC36),
                      child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 30),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// rail 的「更多」进这里：一个组的完整网格。
///
/// 只拿组名、每次 build 从 LibraryState 现场取条目 —— 传快照列表的话，
/// 在这个页里收藏/删除/清进度都不会刷新，是个冻住的页面。
class GroupItemsScreen extends StatelessWidget {
  const GroupItemsScreen({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final state = LibraryState.of(context);
    final items = state.seriesGroups[title] ?? const <MediaItem>[];

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: items.isEmpty
          ? const EmptyState(
              icon: Icons.inbox_outlined,
              title: '这个分组空了',
              hint: '条目可能被删除或源被刷新掉了',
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

class _FilterBar extends StatelessWidget {
  const _FilterBar({required this.state});
  final LibraryState state;

  static const _filters = <LibraryFilter, String>{
    LibraryFilter.all: '全部',
    LibraryFilter.favorite: '收藏',
    LibraryFilter.history: '最近播放',
    LibraryFilter.unwatched: '未看',
  };

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          for (final entry in _filters.entries)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(entry.value),
                selected: state.filter == entry.key,
                showCheckmark: false,
                labelStyle: TextStyle(
                  fontSize: 12.5,
                  color: state.filter == entry.key ? Colors.white : Colors.white54,
                ),
                selectedColor: const Color(0xFF00CC36),
                backgroundColor: kElevatedSurfaceColor,
                side: BorderSide.none,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                onSelected: (_) => state.setFilter(entry.key),
              ),
            ),
        ],
      ),
    );
  }
}
