import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/episode.dart';
import '../core/nav.dart';
import '../core/theme.dart';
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
  bool _searching = false;

  @override
  void dispose() {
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
        title: _searching
            ? TextField(
                controller: _search,
                autofocus: true,
                onChanged: (v) => LibraryState.of(context, listen: false).setQuery(v),
                style: const TextStyle(fontSize: 15, color: Colors.white),
                decoration: const InputDecoration(
                  hintText: '搜索标题或分组…',
                  hintStyle: TextStyle(color: Colors.white30),
                  filled: false,
                  contentPadding: EdgeInsets.zero,
                  border: InputBorder.none,
                ),
              )
            : const Text('媒体库'),
        actions: [
          if (_searching)
            IconButton(
              tooltip: '关闭搜索',
              icon: const Icon(Icons.close),
              onPressed: () {
                _search.clear();
                LibraryState.of(context, listen: false).setQuery('');
                setState(() => _searching = false);
              },
            )
          else
            IconButton(
              tooltip: '搜索',
              icon: const Icon(Icons.search),
              onPressed: () => setState(() => _searching = true),
            ),
          IconButton(
            tooltip: '添加本地视频文件',
            icon: const Icon(Icons.add_circle_outline),
            onPressed: _pickLocalFiles,
          ),
        ],
      ),
      // _LibraryBody 是唯一订阅 LibraryState 的节点，AppBar 不跟着重建。
      body: const _LibraryBody(),
    );
  }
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
  bool _grouped = false;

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
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Text('继续观看',
                  style: TextStyle(
                      color: Colors.white70, fontSize: 14, fontWeight: FontWeight.w600)),
            ),
          ),
          SliverToBoxAdapter(
            child: SizedBox(
              height: 158,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: continueList.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (_, i) => ContinueCard(
                  item: continueList[i],
                  onTap: () => openPlayer(context, continueList, i),
                ),
              ),
            ),
          ),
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
                    color: _grouped ? const Color(0xFF9C8FFF) : Colors.white38,
                  ),
                  onPressed: () => setState(() => _grouped = !_grouped),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: _gridView ? '列表视图' : '网格视图',
                  iconSize: 18,
                  icon: Icon(_gridView ? Icons.view_list : Icons.grid_view, color: Colors.white38),
                  onPressed: () => setState(() => _gridView = !_gridView),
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
          // 按剧分组：整组丢进播放器就是正确的连播顺序（组内已按季→集排序）
          ..._seriesSlivers(state)
        else if (_gridView)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 150,
                mainAxisSpacing: 14,
                crossAxisSpacing: 10,
                childAspectRatio: 0.54,
              ),
              delegate: SliverChildBuilderDelegate(
                childCount: visible.length,
                (context, i) => MediaCard(
                  item: visible[i],
                  onTap: () => openPlayer(context, visible, i),
                  onLongPress: () => showItemActions(context, visible[i]),
                  onToggleFavorite: () => state.toggleFavorite(visible[i]),
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 24),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                childCount: visible.length,
                (context, i) => MediaRow(
                  item: visible[i],
                  onTap: () => openPlayer(context, visible, i),
                  onLongPress: () => showItemActions(context, visible[i]),
                ),
              ),
            ),
          ),
      ],
    );
  }

  List<Widget> _seriesSlivers(LibraryState state) {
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
        SliverToBoxAdapter(child: _SeriesHeader(name: k, items: groups[k]!)),
        SliverList(
          delegate: SliverChildBuilderDelegate(
            childCount: groups[k]!.length,
            (context, i) {
              final items = groups[k]!;
              return MediaRow(
                item: items[i],
                onTap: () => openPlayer(context, items, i),
                onLongPress: () => showItemActions(context, items[i]),
              );
            },
          ),
        ),
      ],
      const SliverToBoxAdapter(child: SizedBox(height: 24)),
    ];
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

class _SeriesHeader extends StatelessWidget {
  const _SeriesHeader({required this.name, required this.items});

  final String name;
  final List<MediaItem> items;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white, fontSize: 14.5, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 2),
          Text(_subtitle(), style: const TextStyle(color: Colors.white38, fontSize: 11.5)),
        ],
      ),
    );
  }

  String _subtitle() {
    final eps = items.map((e) => parseEpisode(e.title)?.episode).whereType<int>().toList();
    var s = eps.length == items.length && eps.isNotEmpty ? '共 ${eps.length} 集' : '共 ${items.length} 条';

    final watched = items.where((e) => e.hasProgress && !e.isFinished).toList();
    if (watched.isNotEmpty) {
      watched.sort((a, b) => (a.lastPlayedAt ?? 0).compareTo(b.lastPlayedAt ?? 0));
      final last = watched.last;
      final ep = parseEpisode(last.title)?.episode;
      s += ep != null ? ' · 看到第 $ep 集' : ' · 在看《${last.title}》';
    } else if (items.every((e) => e.isFinished && e.hasProgress)) {
      s += ' · 已看完';
    }
    return s;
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
                selectedColor: const Color(0xFF6C5CE7),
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
