import 'package:flutter/material.dart';

import '../core/llm_defaults.dart';
import '../core/nav.dart';
import '../core/theme.dart';
import '../data/aggregator.dart';
import '../data/api_client.dart';
import '../data/llm_mapper.dart';
import '../data/subscription.dart';
import '../models/api_source.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

/// 「浏览」页：下拉框切换自定义 API 源 -> 搜索 -> 结果网格 -> 点开播放。
///
/// ≥2 个源时默认进入「聚合 · 全部源」模式：一次搜索并行打所有源，
/// 结果按剧名归组（[Aggregator]），一张卡片 = 一部剧，点开可挑线路（源）。
///
/// 接口长什么样由 [SchemaSniffer] 现场猜，这里不内置任何站点 schema。
class BrowseScreen extends StatefulWidget {
  const BrowseScreen({super.key});

  @override
  State<BrowseScreen> createState() => _BrowseScreenState();
}

class _BrowseScreenState extends State<BrowseScreen> {
  /// 下拉框里「聚合 · 全部源」的哨兵值，不会和任何真实源 id 撞上。
  static const String _kAll = '__all__';

  final TextEditingController _query = TextEditingController();
  String? _sourceId;
  List<SeriesHit> _hits = const [];
  List<String> _failed = const [];
  int _done = 0;
  int _total = 0;
  bool _searching = false;
  String? _error;
  String? _openingId;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 网页 tab「找资源」入口：消费外部注入的搜索词，强制聚合模式并发起搜索。
    // IndexedStack 保活了本页，切 tab 前这里就已经收到通知开始搜了。
    final q = LibraryState.of(context).consumePendingBrowseQuery();
    if (q != null && q.trim().isNotEmpty) {
      _query.text = q.trim();
      _sourceId = _kAll;
      _search();
    }
  }

  List<Source> get _apiSources => LibraryState.of(context).apiSources;

  Source? _source(String? id) {
    if (id == null) return null;
    for (final s in _apiSources) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// 用户还没选过时：≥2 个源默认落到「聚合 · 全部源」（这是本页的主打能力），
  /// 单源退回它自己。build 和 _search 都必须走这里，
  /// 否则下拉框显示着一个值、搜索却按另一个值跑。
  String? _resolvedSourceId() {
    final sources = _apiSources;
    if (sources.isEmpty) return null;
    if (_sourceId == _kAll) return sources.length >= 2 ? _kAll : sources.first.id;
    if (_sourceId != null && _source(_sourceId) != null) return _sourceId;
    return sources.length >= 2 ? _kAll : sources.first.id;
  }

  Future<void> _search() async {
    final q = _query.text.trim();
    final sel = _resolvedSourceId();
    if (sel == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('先添加一个 API 源')));
      return;
    }
    if (q.isEmpty) return;

    final all = _apiSources;
    final targets = sel == _kAll ? all : all.where((s) => s.id == sel).toList();
    if (targets.isEmpty) return;

    FocusScope.of(context).unfocus();
    // 累积器放在闭包外，onSourceDone 每源返回就合并一次（增量渲染，
    // 慢源不拖住快源的结果展示）。
    final found = <SourcedMedia>[];
    final failed = <String>[];
    setState(() {
      _searching = true;
      _error = null;
      _hits = const [];
      _failed = const [];
      _done = 0;
      _total = targets.length;
    });

    await Aggregator.searchAll(targets, q, onSourceDone: (o) {
      if (!mounted) return;
      if (o.ok) {
        found.addAll(o.result.items.map((m) => SourcedMedia(source: o.source, media: m)));
      } else {
        failed.add('${o.source.name}（${o.result.error}）');
      }
      setState(() {
        _done++;
        _hits = Aggregator.groupBySeries(found);
        _failed = List.of(failed);
      });
    });
    if (!mounted) return;

    setState(() {
      _searching = false;
      _hits = Aggregator.groupBySeries(found);
      _failed = List.of(failed);
      // 全部源都失败才当作整体失败；部分失败只走顶部横幅，不阻塞成功结果
      _error = found.isEmpty && failed.isNotEmpty
          ? '${failed.length} 个源都没返回结果：\n${failed.join('\n')}'
          : null;
    });
  }

  Future<void> _open(SourcedMedia sm) async {
    final src = sm.source;
    final state = LibraryState.of(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);

    setState(() => _openingId = sm.openKey);
    var media = sm.media;
    if (!media.hasPlays) {
      media = await ApiClient.detail(
        ApiSourceConfig.decode(src.configJson),
        src.location,
        media,
        sourceName: src.name,
      );
    }
    if (!mounted) return;
    setState(() => _openingId = null);

    if (!media.hasPlays) {
      messenger.showSnackBar(const SnackBar(
        content: Text('没拿到播放地址。这个源需要详情接口：去源配置里填「详情模板」。'),
        duration: Duration(seconds: 5),
      ));
      return;
    }

    final items = media.toPlayerItems(
      sourceKey: 'api:${src.id}',
      sourceName: src.name,
      sourceId: src.id,
    );
    // 落库一次，播放进度和收藏才能记住（id 按 url 稳定，重复打开不会翻倍）。
    // 注意：搜索结果本身不落库，只有点开才 upsert —— 否则聚合搜索会把库灌满。
    await state.repository.upsertItems(items);
    await state.reloadItems();
    if (!mounted) return;
    await openPlayer(context, items, 0);
  }

  /// 多源卡片点开后的「选线路」弹层：每行 = 源名 + 该源里的条目标题。
  Future<void> _pickEntry(SeriesHit hit) async {
    final picked = await showModalBottomSheet<SourcedMedia>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Text(
                  hit.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  '${hit.entries.length} 个源有这部剧，挑一条线路',
                  style: const TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ),
              Expanded(
                child: ListView(
                  children: [
                    for (final e in hit.entries)
                      ListTile(
                        leading: const Icon(Icons.cloud_outlined, color: Colors.white54, size: 20),
                        title: Text(e.source.name,
                            style: const TextStyle(color: Colors.white, fontSize: 14)),
                        subtitle: Text(
                          e.media.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white38, fontSize: 11),
                        ),
                        trailing: e.media.plays.length > 1
                            ? Chip2(label: '${e.media.plays.length} 集')
                            : null,
                        onTap: () => Navigator.of(ctx).pop(e),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _open(picked);
  }

  @override
  Widget build(BuildContext context) {
    final sources = _apiSources;

    // 源被删了 / 第一次进来：把选择落到第一个上，避免 DropdownButton 抛异常
    final selected = _resolvedSourceId();

    return Scaffold(
      appBar: AppBar(
        title: sources.isEmpty
            ? const Text('浏览')
            : DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: selected,
                  dropdownColor: kElevatedSurfaceColor,
                  iconEnabledColor: Colors.white70,
                  style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w700),
                  items: [
                    if (sources.length >= 2)
                      const DropdownMenuItem(
                        value: _kAll,
                        child: Text('聚合 · 全部源', overflow: TextOverflow.ellipsis),
                      ),
                    for (final s in sources)
                      DropdownMenuItem(value: s.id, child: Text(s.name, overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (v) => setState(() {
                    _sourceId = v;
                    _hits = const [];
                    _failed = const [];
                    _error = null;
                  }),
                ),
              ),
        actions: [
          IconButton(
            tooltip: '添加 / 管理 API 源',
            icon: const Icon(Icons.tune),
            onPressed: () => _manageSources(),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: TextField(
              controller: _query,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _search(),
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                hintText: selected == null ? '先添加一个 API 源' : '搜索…',
                prefixIcon: const Icon(Icons.search, color: Colors.white38),
                suffixIcon: _searching
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white38),
                        ),
                      )
                    : IconButton(
                        icon: const Icon(Icons.arrow_forward, color: Colors.white54),
                        onPressed: _search,
                      ),
              ),
            ),
          ),
          Expanded(child: _body(selected)),
        ],
      ),
    );
  }

  Widget _body(String? selectedId) {
    if (selectedId == null) {
      return EmptyState(
        icon: Icons.cloud_outlined,
        title: '还没有 API 源',
        hint: 'API 源 = 一个返回 JSON 的搜索接口。\n'
            '填接口地址和搜索路径模板，App 会自动把返回内容\n映射成统一的列表，顶栏下拉框可以随时切源。',
        action: FilledButton.icon(
          onPressed: () => _editSource(null),
          icon: const Icon(Icons.add, size: 18),
          label: const Text('添加 API 源'),
        ),
      );
    }

    if (_searching && _hits.isEmpty) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (_error != null && _hits.isEmpty) {
      return EmptyState(
        icon: Icons.error_outline,
        title: '搜索失败',
        hint: _error!,
        action: OutlinedButton.icon(
          onPressed: _search,
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('重试'),
        ),
      );
    }

    if (_hits.isEmpty) {
      return const EmptyState(
        icon: Icons.travel_explore,
        title: '输入关键词搜一下',
        hint: '聚合模式会同时搜所有 API 源，\n同一部剧在不同源的结果会归到一张卡片上',
      );
    }

    return Column(
      children: [
        if (_searching)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Row(
              children: [
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.5, color: Colors.white38),
                ),
                const SizedBox(width: 8),
                Text('已返回 $_done/$_total 个源',
                    style: const TextStyle(color: Colors.white38, fontSize: 11)),
              ],
            ),
          ),
        if (_failed.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Row(
              children: [
                const Icon(Icons.warning_amber_rounded, size: 13, color: Colors.white30),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${_failed.length} 个源没返回：${_failed.join('、')}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white30, fontSize: 11),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 150,
              mainAxisSpacing: 14,
              crossAxisSpacing: 10,
              childAspectRatio: 0.56,
            ),
            itemCount: _hits.length,
            itemBuilder: (_, i) {
              final hit = _hits[i];
              final opening = hit.entries.any((e) => e.openKey == _openingId);
              return GestureDetector(
                onTap: () => hit.entries.length == 1 ? _open(hit.entries.first) : _pickEntry(hit),
                child: Stack(
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: kCardRadius,
                          child: Stack(
                            children: [
                              hit.poster != null
                                  ? AspectRatio(
                                      aspectRatio: 2 / 3,
                                      child: Image.network(
                                        hit.poster!,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) => PosterFallback(title: hit.title),
                                      ),
                                    )
                                  : PosterFallback(title: hit.title),
                              if (hit.entries.length > 1)
                                Positioned(
                                  top: 6,
                                  left: 6,
                                  child: Chip2(label: '${hit.entries.length} 源'),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          hit.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, height: 1.25, color: Colors.white),
                        ),
                        Text(
                          hit.entries.length == 1
                              ? hit.entries.first.source.name
                              : '${hit.entries.map((e) => e.source.name).toSet().length} 个源可选',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11, color: Colors.white38),
                        ),
                      ],
                    ),
                    if (opening)
                      Positioned.fill(
                        child: Container(
                          decoration: BoxDecoration(color: Colors.black54, borderRadius: kCardRadius),
                          child: const Center(
                            child: SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  /// 拿当前填的基础地址 + 搜索模板发一次样例请求，把响应喂给用户自备的大模型，
  /// 返回字段路径建议。**只取数、不写任何 controller** —— 写表单由调用方在
  /// 确认对话框还活着的时候做，避免对着已 dispose 的 controller 写字。
  Future<Map<String, String>?> _llmFetchGuess(
    TextEditingController base,
    TextEditingController search,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final state = LibraryState.of(context, listen: false);

    // kv 里填过的优先；没填就回落到编译内置值（lib/core/llm_defaults.dart）
    final storedEndpoint = (await state.repository.getSetting('llm_endpoint') ?? '').trim();
    final storedKey = (await state.repository.getSetting('llm_key') ?? '').trim();
    final storedModel = (await state.repository.getSetting('llm_model') ?? '').trim();
    final endpoint = storedEndpoint.isNotEmpty ? storedEndpoint : LlmDefaults.endpoint;
    final apiKey = storedKey.isNotEmpty ? storedKey : LlmDefaults.apiKey;
    final model = storedModel.isNotEmpty ? storedModel : LlmDefaults.model;
    final proto = LlmMapper.parseProtocol(await state.repository.getSetting('llm_protocol'));
    if (!mounted) return null;
    if (endpoint.isEmpty || model.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('先去 设置 → 大模型映射 填接口地址和模型名')));
      return null;
    }
    if (apiKey.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('先去 设置 → 大模型映射 填 API Key')));
      return null;
    }

    final b = base.text.trim();
    final tpl = search.text.trim();
    if (b.isEmpty || !tpl.contains('{query}')) {
      messenger.showSnackBar(const SnackBar(content: Text('先填好基础地址和搜索模板（要含 {query}）')));
      return null;
    }

    final sample = await ApiClient.fetchRaw(ApiSourceConfig(searchTemplate: tpl).buildSearchUrl(b, 'test'));
    if (!mounted) return null;
    if (sample == null) {
      messenger.showSnackBar(const SnackBar(content: Text('样例请求失败，检查基础地址和搜索模板')));
      return null;
    }

    messenger.showSnackBar(const SnackBar(content: Text('正在让大模型看样例响应…')));
    // suggest 对非 200 / 连不上 / 响应不是 JSON 一律抛，这里必须兜住，
    // 否则 401（key 错）、400（模型名错）、429 都会变成静默的死流程。
    Map<String, String>? guess;
    try {
      guess = await LlmMapper.suggest(
        endpoint: endpoint,
        apiKey: apiKey,
        model: model,
        sampleJson: sample.length > 6000 ? sample.substring(0, 6000) : sample,
        protocol: proto,
      );
    } catch (e) {
      if (!mounted) return null;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(
        content: Text('大模型请求失败：$e'),
        duration: const Duration(seconds: 6),
      ));
      return null;
    }
    if (!mounted) return null;
    messenger.hideCurrentSnackBar();

    if (guess == null) {
      messenger.showSnackBar(const SnackBar(content: Text('大模型没给出可用映射，还是得手动填')));
    }
    return guess;
  }

  // ------------------------------------------------------------- 源管理

  Future<void> _manageSources() async {
    final state = LibraryState.of(context, listen: false);
    final sources = state.apiSources;

    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('添加 API 源'),
              onTap: () => Navigator.of(ctx).pop('add'),
            ),
            ListTile(
              leading: const Icon(Icons.playlist_add_outlined),
              title: const Text('导入订阅（TVBox 格式）'),
              subtitle: const Text('粘贴订阅地址或 JSON 配置，批量添加源',
                  style: TextStyle(fontSize: 11, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop('sub'),
            ),
            const Divider(height: 1),
            if (sources.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('还没有任何 API 源', style: TextStyle(color: Colors.white38, fontSize: 12)),
              ),
            for (final s in sources)
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: Text(s.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text(s.location,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white30, fontSize: 11)),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline, color: Color(0xFFFF6B6B)),
                  onPressed: () async {
                    Navigator.of(ctx).pop();
                    await state.deleteSource(s);
                    if (mounted) {
                      setState(() {
                        _hits = const [];
                        _failed = const [];
                      });
                    }
                  },
                ),
                onTap: () => Navigator.of(ctx).pop('edit:${s.id}'),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );

    if (action == null || !mounted) return;
    if (action == 'add') {
      await _editSource(null);
    } else if (action == 'sub') {
      await _importSubscription();
    } else if (action.startsWith('edit:')) {
      final id = action.substring(5);
      await _editSource(_source(id));
    }
    await LibraryState.of(context, listen: false).reloadSources();
    if (mounted) setState(() {});
  }

  /// 订阅导入：粘贴 TVBox 风格的订阅地址（或整段 JSON）→ 解析出
  /// type=1 的 JSON 站点 → 批量入库。只做格式互操作，App 不内置
  /// 也不推荐任何订阅来源。
  Future<void> _importSubscription() async {
    final state = LibraryState.of(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final input = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('导入订阅'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: input,
            maxLines: 4,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            decoration: const InputDecoration(
              hintText: '粘贴订阅地址（http…）或整段 JSON 配置',
              helperText: '导入 type=1 的 JSON 点播源（最多 40 个）和纯地址直播列表（最多 5 个）',
              helperMaxLines: 2,
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('下一步')),
        ],
      ),
    );
    final text = input.text.trim();
    input.dispose();
    if (ok != true || !mounted || text.isEmpty) return;

    messenger.showSnackBar(const SnackBar(content: Text('正在拉取订阅…')));
    var raw = text;
    if (!text.startsWith('{') && !text.startsWith('[')) {
      final fetched = await ApiClient.fetchRaw(text);
      if (!mounted) return;
      messenger.hideCurrentSnackBar();
      if (fetched == null) {
        messenger.showSnackBar(
            const SnackBar(content: Text('订阅地址拉取失败：检查网络或地址')));
        return;
      }
      raw = fetched;
    } else {
      messenger.hideCurrentSnackBar();
    }

    final parsed = await Subscription.resolve(raw, ApiClient.fetchRaw);
    if (!mounted) return;
    messenger.hideCurrentSnackBar();
    if (parsed.sites.isEmpty && parsed.lives.isEmpty) {
      // 失败原因必须可分辨：不是 JSON（多半是网络拦截页/地址失效）、
      // 有 sites 但全被跳过（蜘蛛盒）、还是压根不是站点配置。
      final t = raw.trim();
      final looksJson = t.startsWith('{') || t.startsWith('[');
      final reason = looksJson
          ? '内容拿到了，但解析不出可导入的条目：\n\n'
              '${parsed.skipped > 0
                  ? '· 有 ${parsed.skipped} 条被跳过（type≠1 的 HTML 爬虫 / jar 蜘蛛扩展、不可搜索、地址非法或重复）。如果一份配置几乎全是 type=3，那是 TVBox 专用的「蜘蛛盒」，它的源要靠 TVBox 运行时加载 jar/Python 扩展才能跑，本 App 用不了——请找 sites 里大量 type=1、api 以 /api.php/provide/vod/ 结尾的「采集盒」配置'
                  : '· JSON 里没有 sites / lives 数组，可能不是 TVBox 配置'}'
          : '拉回来的不是 JSON，开头内容如下（公司网络的拦截页 / 需要登录 / 地址失效时就是这样）：\n\n'
              '${t.length > 200 ? '${t.substring(0, 200)}…' : t}';
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
          backgroundColor: kElevatedSurfaceColor,
          title: const Text('没解析出可用的源'),
          content: SingleChildScrollView(
            child: SelectableText(reason,
                style: const TextStyle(color: Colors.white70, fontSize: 13)),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(ctx).pop(), child: const Text('知道了')),
          ],
        ),
      );
      return;
    }

    // 同地址的源/列表不重复导入（点播查 api 地址，直播查播放列表地址）
    final existing = state.sources.map((s) => s.location).toSet();
    final fresh = parsed.sites.where((s) => !existing.contains(s.baseUrl)).toList();
    final dup = parsed.sites.length - fresh.length;
    final freshLives = parsed.lives.where((l) => !existing.contains(l.url)).toList();
    if (fresh.isEmpty && freshLives.isEmpty) {
      messenger.showSnackBar(SnackBar(content: Text('解析出的条目（$dup 个）都已经在库里了')));
      return;
    }

    final lines = <String>[
      if (parsed.followed > 0) '这是配置索引，已自动展开 ${parsed.followed} 个子配置。',
      '跳过 ${parsed.skipped} 条（非 JSON 接口 / 不可搜索 / 重复）。',
      if (fresh.isNotEmpty) '点播源（${fresh.length} 个）：${fresh.take(5).map((s) => s.name).join('、')}',
      if (dup > 0) '另有 $dup 个点播源已在库里，跳过。',
      if (freshLives.isNotEmpty)
        '直播列表（${freshLives.length} 个）：${freshLives.take(3).map((l) => l.name).join('、')}',
      '导入后可在「源」页逐个删除。',
    ];
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: Text('导入 ${fresh.length + freshLives.length} 项？'),
        content: Text(
          lines.join('\n\n'),
          style: const TextStyle(color: Colors.white70, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('导入')),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    var n = 0;
    if (fresh.isNotEmpty) n = await state.addApiSources(fresh);
    // 直播列表走现成的 M3U 导入链路，拉取失败的单独计数、不连坐
    var liveOk = 0;
    var liveFail = 0;
    for (final l in freshLives) {
      final r = await state.importUrl(l.name, l.url);
      if (r.ok) {
        liveOk++;
      } else {
        liveFail++;
      }
    }
    if (!mounted) return;
    setState(() {
      _hits = const [];
      _failed = const [];
    });
    final parts = <String>[
      if (n > 0) '$n 个点播源',
      if (liveOk > 0) '$liveOk 个直播列表',
    ];
    messenger.showSnackBar(SnackBar(
      content: Text(parts.isEmpty
          ? '没有导入任何内容'
          : '已导入 ${parts.join('、')}${liveFail > 0 ? '；$liveFail 个直播列表拉取失败' : ''}'),
      duration: const Duration(seconds: 4),
    ));
  }

  Future<void> _editSource(Source? existing) async {
    final state = LibraryState.of(context, listen: false);
    final existingCfg = existing == null ? null : ApiSourceConfig.decode(existing.configJson);
    // 「用大模型猜」是异步的，用户可能在它回来之前关掉对话框。
    // 这个标志让异步回调在写 controller 之前能知道对话框还活着没有。
    var controllersAlive = true;

    final name = TextEditingController(text: existing?.name ?? '');
    final base = TextEditingController(text: existing?.location ?? '');
    final search = TextEditingController(text: existingCfg?.searchTemplate ?? '{base}?wd={query}');
    final detail = TextEditingController(text: existingCfg?.detailTemplate ?? '');
    final titlePath = TextEditingController(text: existingCfg?.overrides['title'] ?? '');
    final playsPath = TextEditingController(text: existingCfg?.overrides['plays'] ?? '');
    final formKey = GlobalKey<FormState>();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: Text(existing == null ? '添加 API 源' : '编辑 API 源'),
        content: SizedBox(
          width: 420,
          child: Form(
            key: formKey,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    controller: name,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(hintText: '名称（可留空，用域名）'),
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    controller: base,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(hintText: '基础地址 https://…'),
                    validator: (v) {
                      final s = (v ?? '').trim();
                      final u = Uri.tryParse(s);
                      if (s.isEmpty || u == null || !u.hasScheme || !u.hasAuthority) return '填一个合法的 http(s) 地址';
                      return null;
                    },
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    controller: search,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      hintText: '搜索模板，{query} 是搜索词',
                      helperText: '例：{base}/search?wd={query}',
                      helperMaxLines: 2,
                    ),
                    validator: (v) => ((v ?? '').contains('{query}') ? null : '搜索模板里要有 {query}'),
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    controller: detail,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      hintText: '详情模板（可选），{id} 是条目 id',
                      helperText: '搜索结果不带播放地址时才需要',
                      helperMaxLines: 2,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      const Expanded(
                        child: Text('手动映射（自动识别不对时才填）',
                            style: TextStyle(color: Colors.white38, fontSize: 12)),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () async {
                          final messenger = ScaffoldMessenger.of(context);
                          final guess = await _llmFetchGuess(base, search);
                          // 对话框可能在这期间被关掉、controller 已 dispose，
                          // 写之前必须确认还活着，否则抛 used-after-disposed
                          if (guess == null || guess.isEmpty || !mounted || !controllersAlive) {
                            return;
                          }
                          if (guess['title'] != null) titlePath.text = guess['title']!;
                          if (guess['plays'] != null) playsPath.text = guess['plays']!;
                          messenger.showSnackBar(SnackBar(
                            content: Text(
                                '已填入 title=${guess['title'] ?? '－'} / plays=${guess['plays'] ?? '－'}，保存前自己核对'),
                            duration: const Duration(seconds: 5),
                          ));
                        },
                        icon: const Icon(Icons.auto_awesome, size: 15),
                        label: const Text('用大模型猜', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  TextFormField(
                    controller: titlePath,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(hintText: '标题字段路径，如 data.name'),
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    controller: playsPath,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(hintText: '播放字段路径，如 data.play_url'),
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              if (formKey.currentState?.validate() ?? false) Navigator.of(ctx).pop(true);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );

    // 先取值再 dispose —— controller 一旦释放 .text 就读不到了。
    final nameVal = name.text.trim();
    final baseVal = base.text.trim();
    final cfg = ApiSourceConfig(
      searchTemplate: search.text.trim(),
      detailTemplate: detail.text.trim().isEmpty ? null : detail.text.trim(),
      overrides: {
        if (titlePath.text.trim().isNotEmpty) 'title': titlePath.text.trim(),
        if (playsPath.text.trim().isNotEmpty) 'plays': playsPath.text.trim(),
      },
    );

    for (final c in [name, base, search, detail, titlePath, playsPath]) {
      c.dispose();
    }
    controllersAlive = false;

    if (ok != true || !mounted) return;

    if (existing == null) {
      await state.addApiSource(name: nameVal, baseUrl: baseVal, config: cfg);
    } else {
      await state.updateApiSource(existing.id, name: nameVal, config: cfg);
    }
    await state.reloadSources();
    if (!mounted) return;
    setState(() {
      if (existing != null) _sourceId = existing.id;
    });
  }
}
