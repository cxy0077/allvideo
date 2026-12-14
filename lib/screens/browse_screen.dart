import 'package:flutter/material.dart';

import '../core/llm_defaults.dart';
import '../core/nav.dart';
import '../core/theme.dart';
import '../data/api_client.dart';
import '../data/llm_mapper.dart';
import '../models/api_source.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

/// 「浏览」页：下拉框切换自定义 API 源 -> 搜索 -> 结果网格 -> 点开播放。
///
/// 接口长什么样由 [SchemaSniffer] 现场猜，这里不内置任何站点 schema。
class BrowseScreen extends StatefulWidget {
  const BrowseScreen({super.key});

  @override
  State<BrowseScreen> createState() => _BrowseScreenState();
}

class _BrowseScreenState extends State<BrowseScreen> {
  final TextEditingController _query = TextEditingController();
  String? _sourceId;
  List<UnifiedMedia> _results = const [];
  bool _searching = false;
  String? _error;
  String? _openingId;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<Source> get _apiSources => LibraryState.of(context).apiSources;

  Source? _source(String? id) {
    if (id == null) return null;
    for (final s in _apiSources) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// 用户还没选过时默认落到第一个源上。build 和 _search 都必须走这里，
  /// 否则下拉框显示着第一个源、搜索却报「先选一个源」。
  String? _resolvedSourceId() {
    if (_sourceId != null && _source(_sourceId) != null) return _sourceId;
    final sources = _apiSources;
    return sources.isEmpty ? null : sources.first.id;
  }

  Future<void> _search() async {
    final q = _query.text.trim();
    final src = _source(_resolvedSourceId());
    if (src == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('先在右上角下拉框里选一个源')));
      return;
    }
    if (q.isEmpty) return;

    FocusScope.of(context).unfocus();
    setState(() {
      _searching = true;
      _error = null;
      _results = const [];
    });

    final cfg = ApiSourceConfig.decode(src.configJson);
    final r = await ApiClient.search(cfg, src.location, q, sourceName: src.name);

    if (!mounted) return;
    setState(() {
      _searching = false;
      _error = r.ok ? null : r.error;
      _results = r.items;
    });
  }

  Future<void> _open(UnifiedMedia m) async {
    final src = _source(_resolvedSourceId());
    if (src == null) return;
    final state = LibraryState.of(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);

    setState(() => _openingId = m.id);
    var media = m;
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
    // 落库一次，播放进度和收藏才能记住（id 按 url 稳定，重复打开不会翻倍）
    await state.repository.upsertItems(items);
    await state.reloadItems();
    if (!mounted) return;
    await openPlayer(context, items, 0);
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
                    for (final s in sources)
                      DropdownMenuItem(value: s.id, child: Text(s.name, overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (v) => setState(() {
                    _sourceId = v;
                    _results = const [];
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

    if (_searching && _results.isEmpty) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (_error != null) {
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

    if (_results.isEmpty) {
      return const EmptyState(
        icon: Icons.travel_explore,
        title: '输入关键词搜一下',
        hint: '搜索结果会按接口返回的内容自动识别标题、封面和播放地址',
      );
    }

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 150,
        mainAxisSpacing: 14,
        crossAxisSpacing: 10,
        childAspectRatio: 0.56,
      ),
      itemCount: _results.length,
      itemBuilder: (_, i) {
        final m = _results[i];
        return GestureDetector(
          onTap: () => _open(m),
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: kCardRadius,
                    child: m.poster != null && m.poster!.isNotEmpty
                        ? AspectRatio(
                            aspectRatio: 2 / 3,
                            child: Image.network(
                              m.poster!,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => PosterFallback(title: m.title),
                            ),
                          )
                        : PosterFallback(title: m.title),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    m.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, height: 1.25, color: Colors.white),
                  ),
                  if (m.group != null)
                    Text(m.group!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, color: Colors.white38)),
                ],
              ),
              if (_openingId == m.id)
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
                    if (mounted) setState(() => _results = const []);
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
    } else if (action.startsWith('edit:')) {
      final id = action.substring(5);
      await _editSource(_source(id));
    }
    await LibraryState.of(context, listen: false).reloadSources();
    if (mounted) setState(() {});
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
