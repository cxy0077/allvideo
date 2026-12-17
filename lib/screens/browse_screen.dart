import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/episode.dart';
import '../core/llm_defaults.dart';
import '../core/nav.dart';
import '../core/theme.dart';
import '../data/aggregator.dart';
import '../data/api_client.dart';
import '../data/backup.dart';
import '../data/cms.dart';
import '../data/llm_mapper.dart';
import '../data/quality.dart';
import '../data/subscription.dart';
import '../models/api_source.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

/// 「分类」页（底栏第 2 个 tab）：顶部分类切换 + 搜索 / CMS 分类浏览双视图。
///
/// - 搜索视图：聚合搜索所有源（增量渲染），结果按剧分组成可展开 section，
///   展开 = 跨源选集并集（每集标 N 源命中）。行点击默认先并行探测各候选的
///   HLS 清晰度再播最清晰的一路；长按手选源。空闲时显示搜索记录 chips。
/// - 分类视图：对 CMS（苹果采集）源拉 `ac=videolist` 全站流，客户端按
///   `type_id_1` 过滤出 电影/电视剧/综艺/动漫，`h=24` 做今日热播；
///   多源并行 + 滚动到底自动分页。
///
/// ≥2 个源时默认进入「聚合 · 全部源」模式。搜索接口长什么样由 [SchemaSniffer]
/// 现场猜，本页不内置任何站点 schema；CMS 协议事实与红线见 data/cms.dart 注释。
class BrowseScreen extends StatefulWidget {
  const BrowseScreen({super.key});

  @override
  State<BrowseScreen> createState() => _BrowseScreenState();
}

/// 顶部视图切换。search = 搜索视图；todayHot 走 CMS `h=24` 时间窗口；
/// 其余四个对应 CMS 父分类（type_id_1），见 [_BrowseModeX.typeId1]。
enum _BrowseMode { search, todayHot, movie, tv, variety, anime }

extension _BrowseModeX on _BrowseMode {
  /// tab 文案：四个分类 tab 直接取 CMS 数据层的分类表，
  /// 与 [typeId1] 的映射同源，避免文案和过滤口径漂移。
  String get label => switch (this) {
        _BrowseMode.search => '搜索',
        _BrowseMode.todayHot => '今日热播',
        _BrowseMode.movie => Cms.categoryName[Cms.catMovie]!,
        _BrowseMode.tv => Cms.categoryName[Cms.catTv]!,
        _BrowseMode.variety => Cms.categoryName[Cms.catVariety]!,
        _BrowseMode.anime => Cms.categoryName[Cms.catAnime]!,
      };

  /// 对应的 `type_id_1` 父分类 id。搜索没有分类；今日热播跨分类（不过滤），
  /// 都为 null。
  int? get typeId1 => switch (this) {
        _BrowseMode.movie => Cms.catMovie,
        _BrowseMode.tv => Cms.catTv,
        _BrowseMode.variety => Cms.catVariety,
        _BrowseMode.anime => Cms.catAnime,
        _BrowseMode.search || _BrowseMode.todayHot => null,
      };
}

class _BrowseScreenState extends State<BrowseScreen> {
  /// 下拉框里「聚合 · 全部源」的哨兵值，不会和任何真实源 id 撞上。
  static const String _kAll = '__all__';

  final TextEditingController _query = TextEditingController();
  String? _sourceId;

  // ------------------------------------------------------------- 搜索视图
  List<SeriesHit> _hits = const [];
  List<String> _failed = const [];
  int _done = 0;
  int _total = 0;
  bool _searching = false;
  String? _error;

  /// 「正在打开」的全局标记，防重入。搜索结果里的行级 key = '${hit.key}:$行号'，
  /// 分类卡片沿用 SourcedMedia.openKey。
  String? _openingId;

  /// 搜索记录（kv JSON，上限 20；去重置顶逻辑在 Repository/core 层）。
  List<String> _history = const [];

  /// 已展开的剧分组（按 hit.key）。
  final Set<String> _expanded = {};

  /// hit.key -> 跨源选集并集。首次展开懒加载详情后算一次缓存，
  /// 电影判定（单行且无集数）也读它。
  final Map<String, List<EpisodeRow>> _rowsCache = {};

  /// 正在补拉详情的分组（section 体内显示小转圈）。
  final Set<String> _loadingSections = {};

  // ------------------------------------------------------------- 分类视图
  _BrowseMode _mode = _BrowseMode.search;
  List<SeriesHit> _catHits = const [];
  List<String> _catFailed = const [];

  /// 当前分类已拉到的原始条目（跨页累积，重排/重归组都基于它）。
  /// [CmsItem] 不带源归属，用 [_catSourceOf]（identity 语义，CmsItem 未重写 ==）记源。
  final List<CmsItem> _catItems = [];
  final Map<CmsItem, Source> _catSourceOf = {};

  /// 已翻到底（!hasMore）的源 id。
  final Set<String> _catNoMore = {};
  int _catPage = 0;
  bool _catLoading = false;
  bool _catDone = false;
  int _catEmptyRounds = 0;

  /// 世代标记：切分类 / 切源后自增，让还在飞的旧请求回来后直接作废，
  /// 否则旧分类的数据会串进新列表。
  int _catGen = 0;

  @override
  void initState() {
    super.initState();
    // 搜索历史存在 sqlite kv 里，initState 拿不到（异步），首帧后读一次。
    // 这张页是 IndexedStack 常驻页，只需要这一次。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final h = await LibraryState.of(context, listen: false).repository.searchHistory();
      if (!mounted) return;
      setState(() => _history = h);
    });
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 网页 tab「找资源」/ 首页热榜入口：消费外部注入的搜索词，切回搜索视图、
    // 强制聚合模式并发起搜索。IndexedStack 保活了本页，
    // 切 tab 前这里就已经收到通知开始搜了。
    final q = LibraryState.of(context).consumePendingBrowseQuery();
    if (q != null && q.trim().isNotEmpty) {
      _query.text = q.trim();
      _sourceId = _kAll;
      _mode = _BrowseMode.search;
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

    // 搜索真正发起了才记历史（空词 / 无源前面已 return）。写入不 await，
    // 不拖慢搜索发起；落库后把最新列表刷回 UI（去重置顶在 Repository 层）。
    final repo = LibraryState.of(context, listen: false).repository;
    unawaited(repo.pushSearchHistory(q).then((_) async {
      final h = await repo.searchHistory();
      if (mounted) setState(() => _history = h);
    }));

    // 同词短缓存(5 分钟,进程内):「回看刚才搜过的词」是高频动作,
    // 而聚合搜索一次全源并行的电耗不小。换源下拉/改词/超时都会绕开缓存。
    final cacheKey = '$sel|$q';
    if (_searchCacheKey == cacheKey &&
        DateTime.now().difference(_searchCacheAt) < _kSearchCacheTtl &&
        (_searchCacheFound.isNotEmpty || _searchCacheFailed.isNotEmpty)) {
      setState(() {
        _searching = false;
        _clearSearchResults();
        _hits = Aggregator.groupBySeries(_searchCacheFound);
        _failed = List.of(_searchCacheFailed);
        _error = _searchCacheFound.isEmpty && _searchCacheFailed.isNotEmpty
            ? '${_searchCacheFailed.length} 个源都没返回结果：\n${_searchCacheFailed.join('\n')}'
            : null;
      });
      return;
    }

    // 累积器放在闭包外，onSourceDone 每源返回就合并一次（增量渲染，
    // 慢源不拖住快源的结果展示）。
    final found = <SourcedMedia>[];
    final failed = <String>[];
    setState(() {
      _searching = true;
      _done = 0;
      _total = targets.length;
      _clearSearchResults();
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

    // 搜索成功收尾后进短缓存(见 _search 顶部注释)
    _searchCacheKey = cacheKey;
    _searchCacheAt = DateTime.now();
    _searchCacheFound = List.of(found);
    _searchCacheFailed = List.of(failed);
  }

  // -------------------------------------------------------------- 搜索短缓存

  static const _kSearchCacheTtl = Duration(minutes: 5);
  String? _searchCacheKey;
  DateTime _searchCacheAt = DateTime.now();
  List<SourcedMedia> _searchCacheFound = const [];
  List<String> _searchCacheFailed = const [];

  /// 清空搜索结果及展开/选集缓存。缓存必须跟着清：hit.key 是剧名归一键，
  /// 新一轮搜索的同名剧会命中上一轮的旧选集行（条目对象都换了）。
  void _clearSearchResults() {
    _hits = const [];
    _failed = const [];
    _error = null;
    _expanded.clear();
    _rowsCache.clear();
    _loadingSections.clear();
  }

  // ------------------------------------------------------------- 搜索记录

  Future<void> _removeHistory(String q) async {
    final repo = LibraryState.of(context, listen: false).repository;
    await repo.removeSearchHistory(q);
    if (!mounted) return;
    setState(() => _history = _history.where((e) => e != q).toList());
  }

  Future<void> _clearHistory() async {
    final repo = LibraryState.of(context, listen: false).repository;
    await repo.clearSearchHistory();
    if (!mounted) return;
    setState(() => _history = const []);
  }

  // ------------------------------------------------- 搜索结果：分组展开/选集

  /// 电影判定：跨源并集只有一行、且解析不出集数（'正片'、'HD国语' 这类）。
  /// 电影点头部不展开，直接走「最清晰」播放流程。
  static bool _isMovieRows(List<EpisodeRow> rows) =>
      rows.length == 1 && rows.first.epNum == null;

  Future<void> _toggleSection(SeriesHit hit) async {
    final rows = _rowsCache[hit.key];
    if (rows != null) {
      if (_isMovieRows(rows)) {
        await _playBestRow('${hit.key}:0', rows.first);
        return;
      }
      setState(() {
        if (!_expanded.remove(hit.key)) _expanded.add(hit.key);
      });
      return;
    }
    // 首次点击：懒加载详情 -> 算并集 -> 自动展开（点击本身就是想看选集）；
    // 加载期间重复点击直接忽略。
    if (_loadingSections.contains(hit.key)) return;
    await _loadSection(hit);
  }

  /// 首次展开的懒加载：只给「搜索结果没带播放地址」的条目补拉详情。
  /// 并行拉、每条包 10s 超时（ApiClient 内部只有 15s 连接超时，慢响应体
  /// 不在其管辖），单条失败不连坐 —— 保留原条目继续，并集只是少它那几集。
  Future<void> _loadSection(SeriesHit hit) async {
    setState(() => _loadingSections.add(hit.key));
    final tasks = <Future<void>>[];
    for (var i = 0; i < hit.entries.length; i++) {
      final entry = hit.entries[i];
      if (entry.media.hasPlays) continue;
      final src = entry.source;
      tasks.add(() async {
        try {
          final m = await ApiClient.detail(
            ApiSourceConfig.decode(src.configJson),
            src.location,
            entry.media,
            sourceName: src.name,
          ).timeout(const Duration(seconds: 10), onTimeout: () => entry.media);
          hit.entries[i] = SourcedMedia(source: src, media: m);
        } catch (_) {
          // 超时之外的意外异常也兜住：保留原条目（没 plays，不产出行）
        }
      }());
    }
    await Future.wait(tasks);
    if (!mounted) return;
    // episodeUnion 是纯本地计算（前提：plays 已拉齐），绝不发网络
    final rows = Aggregator.episodeUnion(hit);
    setState(() {
      _rowsCache[hit.key] = rows;
      _loadingSections.remove(hit.key);
      if (!_isMovieRows(rows)) _expanded.add(hit.key);
    });
    if (_isMovieRows(rows)) {
      await _playBestRow('${hit.key}:0', rows.first);
    }
  }

  /// 行点击 = 默认播这条线:① 这部剧**上次用的源**(追剧的人几乎总想
  /// 沿用那条线,清晰度差一档的体感远小于「莫名跳源」);② 没记过才走
  /// 「最清晰」。为什么要先探测：产品要求「默认播最清晰」，而各源 m3u8
  /// 的档位只有拉一次主播放列表才知道。rankByProbedQuality 并行探测
  /// （最多 4 路、每路 8s），探测失败不连坐、绝不抛，
  /// 最坏退化成原顺序（源配置顺序）播第一条。
  Future<void> _playBestRow(String rowKey, EpisodeRow row) async {
    if (_openingId != null) return; // 防重入：同一时刻只允许一个「打开」流程
    setState(() => _openingId = rowKey);
    final remembered =
        LibraryState.of(context, listen: false).lastSourceForSeries(rowKey);
    EpisodeCandidate? hit;
    if (remembered != null) {
      for (final c in row.candidates) {
        if (c.entry.source.id == remembered) {
          hit = c;
          break;
        }
      }
    }
    if (hit != null) {
      await _playCandidate(hit);
    } else {
      final ranked = await rankByProbedQuality<EpisodeCandidate>(row.candidates, (c) => c.url);
      if (!mounted) return;
      await _playCandidate(ranked.first);
    }
    if (mounted) setState(() => _openingId = null);
  }

  /// 行长按 = 手选源。弹层只列 源名 + 该源里的选集名：清晰度探测只发生在
  /// 默认播放流程内部（rankByProbedQuality 不回吐探测数据），
  /// 这里没有可展示的探测结果，按约定标「清晰度未知」。
  Future<void> _pickCandidate(String rowKey, EpisodeRow row) async {
    if (_openingId != null) return;
    final picked = await showModalBottomSheet<EpisodeCandidate>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.55,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                child: Text(
                  row.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  '${row.candidates.length} 个源有这一集，挑一条线路',
                  style: const TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ),
              Expanded(
                child: ListView(
                  children: [
                    for (final c in row.candidates)
                      ListTile(
                        leading: const Icon(Icons.cloud_outlined, color: Colors.white54, size: 20),
                        title: Text(c.entry.source.name,
                            style: const TextStyle(color: Colors.white, fontSize: 14)),
                        subtitle: Text(
                          '${c.label} · 清晰度未知',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white38, fontSize: 11),
                        ),
                        onTap: () => Navigator.of(ctx).pop(c),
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
    setState(() => _openingId = rowKey);
    await _playCandidate(picked);
    if (mounted) setState(() => _openingId = null);
  }

  Future<void> _playCandidate(EpisodeCandidate cand) async {
    if (!cand.entry.media.hasPlays) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('没拿到播放地址。这个源需要详情接口：去源配置里填「详情模板」。'),
        duration: Duration(seconds: 5),
      ));
      return;
    }
    await _playFromMedia(cand.entry, cand.playIndex);
  }

  /// 公共尾段：plays 展开成 MediaItem -> 落库 -> 刷库 -> 进播放页。
  /// 只有点开才 upsert（id 按 url 稳定，重复打开不会翻倍），
  /// 搜索结果本身不落库 —— 否则聚合搜索会把库灌满。
  Future<void> _playFromMedia(SourcedMedia sm, int playIndex) async {
    final src = sm.source;
    final state = LibraryState.of(context, listen: false);
    final items = sm.media.toPlayerItems(
      sourceKey: 'api:${src.id}',
      sourceName: src.name,
      sourceId: src.id,
    );
    if (items.isEmpty) return; // 调用方已保证 hasPlays，纯兜底
    // 不用 num.clamp：显式钳位，保证静态类型就是 int
    final index = playIndex < 0 ? 0 : (playIndex >= items.length ? items.length - 1 : playIndex);
    await state.repository.upsertItems(items);
    await state.reloadItems();
    if (!mounted) return;
    await openPlayer(context, items, index);
  }

  Future<void> _open(SourcedMedia sm) async {
    final src = sm.source;
    final messenger = ScaffoldMessenger.of(context);

    setState(() => _openingId = sm.openKey);
    var media = sm.media;
    if (!media.hasPlays) {
      media = await ApiClient.detail(
        ApiSourceConfig.decode(src.configJson),
        src.location,
        media,
        sourceName: src.name,
        // detail 内部只有 15s 连接超时，慢站响应体会把转圈拖死，显式封顶
      ).timeout(const Duration(seconds: 10), onTimeout: () => media);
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

    final resolved = SourcedMedia(source: src, media: media);
    if (media.plays.length <= 1) {
      // 单集（或只解析出一条地址）：选集没有意义，直接播
      await _playFromMedia(resolved, 0);
      return;
    }
    final idx = await _pickPlayIndex(media);
    if (idx == null || !mounted) return;
    await _playFromMedia(resolved, idx);
  }

  /// 选集 chip 墙底部弹层（样式对齐播放页的选集弹层）。
  /// 返回选中的集下标；直接关掉返回 null。
  Future<int?> _pickPlayIndex(UnifiedMedia media) {
    return showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                child: Text(
                  media.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  '共 ${media.plays.length} 集，挑一集',
                  style: const TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < media.plays.length; i++)
                        ChoiceChip(
                          selected: false,
                          showCheckmark: false,
                          label: Text(
                            _truncLabel(media.plays[i].label),
                            style: const TextStyle(fontSize: 12, color: Colors.white70),
                          ),
                          backgroundColor: kElevatedSurfaceColor,
                          side: BorderSide.none,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          onSelected: (_) => Navigator.of(ctx).pop(i),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// 选集 label 截断：CMS 的集名可能很长（'第01集高清国语版'），
  /// chip 放不下就截到 8 个字符。
  static String _truncLabel(String s) {
    final t = s.trim();
    if (t.isEmpty) return '播放';
    return t.length > 8 ? '${t.substring(0, 8)}…' : t;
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

  // ------------------------------------------------------------- 分类视图

  /// 分类视图的目标源：当前下拉选中范围里的 CMS 采集源。
  /// 聚合模式最多取前 6 个：CMS 全站流一页就返回几百条，源越多流量和
  /// 解析耗时线性上涨，6 个源足够铺满一屏（防请求风暴）。
  /// listen:false —— 这个方法也会在事件回调（非 build）里被调用。
  List<Source> _catSources() {
    final sources = LibraryState.of(context, listen: false).apiSources;
    if (sources.isEmpty) return const [];
    // 与 _resolvedSourceId 同语义：显式选中某个真实源才缩小范围，
    // 其余（聚合哨兵 / 未选过 / 源已被删）都按全部源处理。
    final sel = _sourceId;
    final single = sel != null && sel != _kAll && sources.any((s) => s.id == sel);
    final pool = single ? sources.where((s) => s.id == sel).toList() : sources;
    return pool.where(Cms.isCmsSource).take(6).toList();
  }

  /// 清空分类视图全部状态（切分类 / 切源 / 源列表变动时调用）。
  /// [_catGen] 自增让还在飞的旧请求回来后作废。
  void _resetCat() {
    _catGen++;
    _catItems.clear();
    _catSourceOf.clear();
    _catNoMore.clear();
    _catHits = const [];
    _catFailed = const [];
    _catPage = 0;
    _catLoading = false;
    _catDone = false;
    _catEmptyRounds = 0;
  }

  void _switchMode(_BrowseMode m) {
    if (m == _mode) return;
    setState(() {
      _mode = m;
      if (m != _BrowseMode.search) _resetCat();
    });
    // 切到分类立刻拉第一页，不需要用户再点任何按钮
    if (m != _BrowseMode.search) _loadCatPage(1);
  }

  /// 没有 CMS 源时的退路：把分类名当关键词走搜索通道
  /// （搜索模板几乎所有源都配了，采集接口则未必）。
  void _searchByKeyword(String kw) {
    _query.text = kw;
    setState(() => _mode = _BrowseMode.search);
    _search();
  }

  void _loadMoreCat() {
    if (_catLoading || _catDone) return;
    _loadCatPage(_catPage + 1);
  }

  /// 拉分类视图的一页：每个未翻完的 CMS 源并行取第 [pg] 页，合并后重归组。
  Future<void> _loadCatPage(int pg) async {
    if (_catLoading) return;
    final sources = _catSources();
    // 没有 CMS 源：不发请求，EmptyState 负责引导
    if (sources.isEmpty) return;
    final active = sources.where((s) => !_catNoMore.contains(s.id)).toList();
    if (active.isEmpty) {
      setState(() {
        _catLoading = false;
        _catDone = true;
      });
      return;
    }

    final gen = _catGen;
    final hot = _mode == _BrowseMode.todayHot;
    final typeId1 = _mode.typeId1;
    setState(() => _catLoading = true);

    // 多源并行、各自包 12s 整体超时：Cms.fetch 内部走 ApiClient.fetchRaw，
    // 只有 15s「连接」超时，慢站的响应体不在它管辖内 —— 对齐
    // Aggregator.searchTimeout 的做法。单源失败（超时 / 解析不出返回 null）
    // 只记横幅、不连坐。
    final results = await Future.wait([
      for (final s in active)
        () async {
          CmsPage? page;
          try {
            // 今日热播用 h=24（最近 24 小时窗口）；分类页拉全站最近更新流。
            // 【为什么不用 t=1..4 查父分类】t= 是精确匹配且不含子分类，
            // 内容全挂在各站自编的子分类 id 上，查父分类几乎必空。
            page = await Cms.fetch(s, h: hot ? 24 : null, pg: pg)
                .timeout(const Duration(seconds: 12));
          } catch (_) {
            page = null; // TimeoutException 等一律当该源本轮失败
          }
          return MapEntry(s, page);
        }(),
    ]);
    if (!mounted || gen != _catGen) return; // 期间切了分类/源：本轮作废

    final failed = <String>[];
    var rawCount = 0; // 各源返回的原始条数（判断「空轮」用它，见下）
    for (final e in results) {
      final s = e.key;
      final page = e.value;
      if (page == null) {
        failed.add(s.name);
        continue;
      }
      if (!page.hasMore) _catNoMore.add(s.id);
      rawCount += page.list.length;
      // 全站流在客户端按 type_id_1 过滤（四站一致的唯一可靠分类口径）；
      // 今日热播跨分类，不过滤。
      final items = typeId1 == null ? page.list : Cms.filterByCategory(page.list, typeId1);
      for (final it in items) {
        _catItems.add(it);
        _catSourceOf[it] = s;
      }
    }

    setState(() {
      _catPage = pg;
      _catLoading = false;
      _catFailed = failed;
      // 「空轮」按原始返回数判断而不是过滤后：分类页拉的是全站流，
      // 连续两页恰好都没有本分类的内容很正常，源并没翻完，不该提前停。
      if (rawCount == 0) {
        _catEmptyRounds++;
        // 连续 2 轮全空：没翻完的源也拿不出东西了，停止翻页防死循环
        if (_catEmptyRounds >= 2) _catDone = true;
      } else {
        _catEmptyRounds = 0;
      }
      // 所有源都 !hasMore 也算到底
      if (sources.every((s) => _catNoMore.contains(s.id))) _catDone = true;
      _rebuildCatHits();
    });
  }

  /// 合并的原始条目 -> SourcedMedia -> 按剧归组 -> 恢复流内顺序。
  /// 纯计算不发网络，只在 setState 闭包里调用。
  void _rebuildCatHits() {
    final items = List<CmsItem>.of(_catItems);
    // 今日热播：服务端不支持任何排序参数（没有 orderby，传了也被忽略），
    // 只能客户端按 max(hits_day, hits) 降序；整批全 0（部分站不做点击统计）
    // 时 sortByHot 内部退化成 vod_time 倒序 = 最近更新 —— CMS 数据层既定策略。
    // 其它分类不排，保持接口默认的 vod_time 倒序。
    if (_mode == _BrowseMode.todayHot) Cms.sortByHot(items);

    final sourced = <SourcedMedia>[];
    final firstSeen = <String, int>{};
    for (var i = 0; i < items.length; i++) {
      final src = _catSourceOf[items[i]];
      if (src == null) continue;
      final sm = Cms.toSourcedMedia(items[i], src);
      sourced.add(sm);
      firstSeen.putIfAbsent(normalizeSeriesKey(sm.media.title), () => i);
    }
    final hits = Aggregator.groupBySeries(sourced);
    // groupBySeries 内部按「源数多在前」排序，会覆盖上面的热度/时间流顺序；
    // 按组在流中首次出现的位置重排，让热播榜真的按热度、分类页按更新序展示。
    final n = sourced.length;
    hits.sort((a, b) => (firstSeen[a.key] ?? n).compareTo(firstSeen[b.key] ?? n));
    _catHits = hits;
  }

  @override
  Widget build(BuildContext context) {
    final sources = _apiSources;

    // 源被删了 / 第一次进来：把选择落到第一个上，避免 DropdownButton 抛异常
    final selected = _resolvedSourceId();

    return Scaffold(
      appBar: AppBar(
        title: sources.isEmpty
            ? const Text('分类')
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
                  onChanged: (v) {
                    setState(() {
                      _sourceId = v;
                      _clearSearchResults();
                      // 分类视图的数据管道完全由当前源集合决定：旧数据作废
                      _resetCat();
                    });
                    if (_mode != _BrowseMode.search) _loadCatPage(1);
                  },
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
          _ModeBar(current: _mode, onSelected: _switchMode),
          if (_mode == _BrowseMode.search)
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
          Expanded(
            child: _mode == _BrowseMode.search
                ? _searchBody(selected)
                : _categoryBody(selected),
          ),
        ],
      ),
    );
  }

  /// 两个视图共用的「还没有 API 源」空态。
  /// 入口只剩订阅导入(手动「添加 API 源」表单按用户要求移除)。
  Widget _noSourceEmpty() {
    return EmptyState(
      icon: Icons.cloud_outlined,
      title: '还没有 API 源',
      hint: '用右上角按钮导入一份 TVBox 订阅即可\n(粘贴订阅地址或整段 JSON 配置),\nApp 会把里面的 JSON 点播源批量加进来。',
      action: FilledButton.icon(
        onPressed: _importSubscription,
        icon: const Icon(Icons.playlist_add, size: 18),
        label: const Text('导入订阅'),
      ),
    );
  }

  /// 部分失败横幅（搜索 / 分类视图共用）：只提示哪些源没返回，不阻塞成功结果。
  Widget _failedBanner(List<String> failed) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        children: [
          const Icon(Icons.warning_amber_rounded, size: 13, color: Colors.white30),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${failed.length} 个源没返回：${failed.join('、')}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white30, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------- 搜索视图

  Widget _searchBody(String? selectedId) {
    if (selectedId == null) return _noSourceEmpty();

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

    if (_hits.isEmpty) return _idleBody();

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
        if (_failed.isNotEmpty) _failedBanner(_failed),
        Expanded(
          // 分组列表：每部剧一个可展开 section，替代原来的网格 ——
          // 选集是搜索页的主交互，列表更适合展示「每集 N 源命中」
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 24),
            itemCount: _hits.length,
            itemBuilder: (_, i) {
              final hit = _hits[i];
              return _SeriesSection(
                hit: hit,
                expanded: _expanded.contains(hit.key),
                loading: _loadingSections.contains(hit.key),
                rows: _rowsCache[hit.key],
                openingId: _openingId,
                onToggle: () => _toggleSection(hit),
                onPlayRow: (ri) {
                  final rows = _rowsCache[hit.key];
                  if (rows != null && ri >= 0 && ri < rows.length) {
                    _playBestRow('${hit.key}:$ri', rows[ri]);
                  }
                },
                onPickSource: (ri) {
                  final rows = _rowsCache[hit.key];
                  if (rows != null && ri >= 0 && ri < rows.length) {
                    _pickCandidate('${hit.key}:$ri', rows[ri]);
                  }
                },
              );
            },
          ),
        ),
      ],
    );
  }

  /// 搜索空闲态：搜索记录 chips（历史为空整块隐藏）+ 引导空态。
  Widget _idleBody() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
      children: [
        if (_history.isNotEmpty) ...[
          Row(
            children: [
              const Text('搜索记录',
                  style: TextStyle(
                      color: Colors.white38, fontSize: 12, fontWeight: FontWeight.w600)),
              const Spacer(),
              TextButton(
                onPressed: _clearHistory,
                child: const Text('清空', style: TextStyle(fontSize: 12, color: Colors.white38)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final h in _history)
                InputChip(
                  label: Text(h),
                  labelStyle: const TextStyle(fontSize: 12.5, color: Colors.white70),
                  backgroundColor: kElevatedSurfaceColor,
                  side: BorderSide.none,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                  deleteIcon: const Icon(Icons.close, size: 14),
                  deleteIconColor: Colors.white30,
                  // 点主体 = 立刻重搜该词；点 X = 只删这一条历史
                  onPressed: () {
                    _query.text = h;
                    _search();
                  },
                  onDeleted: () => _removeHistory(h),
                ),
            ],
          ),
          const SizedBox(height: 24),
        ],
        const EmptyState(
          icon: Icons.travel_explore,
          title: '输入关键词搜一下',
          hint: '聚合模式会同时搜所有 API 源，\n同一部剧在不同源的结果会归到一张卡片上，\n展开卡片能看到每一集有几个源，点集默认播最清晰的一路',
        ),
      ],
    );
  }

  // ------------------------------------------------------------- 分类视图

  Widget _categoryBody(String? selectedId) {
    if (selectedId == null) return _noSourceEmpty();

    if (_catSources().isEmpty) {
      final label = _mode.label;
      return EmptyState(
        icon: Icons.live_tv_outlined,
        title: '没有 CMS 采集源',
        hint: '分类浏览依赖苹果CMS（maccms）采集接口\n（地址含 api.php/provide/vod）。\n'
            '当前选中的源里没有这类源，\n可以点右上角 tune 导入一份「采集盒」订阅。',
        action: FilledButton.icon(
          onPressed: () => _searchByKeyword(label),
          icon: const Icon(Icons.search, size: 18),
          label: Text('按关键词搜索「$label」'),
        ),
      );
    }

    if (_catLoading && _catHits.isEmpty) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (_catHits.isEmpty) {
      return Column(
        children: [
          if (_catFailed.isNotEmpty) _failedBanner(_catFailed),
          Expanded(
            child: EmptyState(
              icon: Icons.inbox_outlined,
              title: '这个分类暂时没有内容',
              hint: _catFailed.isNotEmpty
                  ? '本轮所有源都没返回，稍后重试或换个源'
                  : '源的最近更新流里没有这个分类的内容，\n换个源或稍后再来看看',
              action: OutlinedButton.icon(
                onPressed: () {
                  setState(_resetCat);
                  _loadCatPage(1);
                },
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        if (_catFailed.isNotEmpty) _failedBanner(_catFailed),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            // 滚动接近底部 = 拉下一页：每个没翻完的源 pg+1 并行拉，追加合并重归组
            onNotification: (n) {
              if (n.metrics.pixels >= n.metrics.maxScrollExtent - 300) _loadMoreCat();
              return false;
            },
            child: CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  sliver: SliverGrid(
                    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 150,
                      mainAxisSpacing: 14,
                      crossAxisSpacing: 10,
                      childAspectRatio: 0.56,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (context, i) {
                        final hit = _catHits[i];
                        return _SeriesGridCard(
                          hit: hit,
                          opening: hit.entries.any((e) => e.openKey == _openingId),
                          onTap: () => hit.entries.length == 1
                              ? _open(hit.entries.first)
                              : _pickEntry(hit),
                        );
                      },
                      childCount: _catHits.length,
                    ),
                  ),
                ),
                SliverToBoxAdapter(child: _catFooter()),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 分页 footer：加载中转圈、到底提示「没有更多」，其余情况只占位。
  Widget _catFooter() {
    if (_catLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white30),
          ),
        ),
      );
    }
    if (_catDone) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: Text('没有更多了', style: TextStyle(color: Colors.white24, fontSize: 12)),
        ),
      );
    }
    return const SizedBox(height: 16);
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
            // 手动「添加 API 源」入口按用户要求移除,加源统一走订阅导入;
            // 逐个编辑/删除仍在下面的列表里。
            ListTile(
              leading: const Icon(Icons.playlist_add_outlined),
              title: const Text('导入订阅（TVBox 格式）'),
              subtitle: const Text('粘贴订阅地址或 JSON 配置，批量添加源',
                  style: TextStyle(fontSize: 11, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop('sub'),
            ),
            ListTile(
              leading: const Icon(Icons.upload_file_outlined),
              title: const Text('从备份文件恢复源'),
              subtitle: const Text('选之前导出的 allvideo-sources-backup.json，重装后一键找回',
                  style: TextStyle(fontSize: 11, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop('restore'),
            ),
            ListTile(
              leading: const Icon(Icons.save_alt),
              title: const Text('导出源备份'),
              subtitle: const Text('把当前所有源存成一个文件；卸载重装不丢源',
                  style: TextStyle(fontSize: 11, color: Colors.white38)),
              onTap: () => Navigator.of(ctx).pop('export'),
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
                        _clearSearchResults();
                        // 源没了：分类视图的目标源集合变了，旧数据作废
                        _resetCat();
                      });
                      if (_mode != _BrowseMode.search) _loadCatPage(1);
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
    if (action == 'sub') {
      await _importSubscription();
    } else if (action == 'restore') {
      await _restoreBackup();
    } else if (action == 'export') {
      await _exportBackup();
    } else if (action.startsWith('edit:')) {
      final id = action.substring(5);
      await _editSource(_source(id));
    }
    if (!mounted) return; // 上面几个流程都带 await,回来先确认页面还在
    await LibraryState.of(context, listen: false).reloadSources();
    if (mounted) setState(() {});
  }

  /// 导出源备份:落盘优先(保存对话框/SAF),平台不支持就回落剪贴板 ——
  /// 备份这件事必须「一定有产出」,否则用户重装后照样两眼一抹黑。
  Future<void> _exportBackup() async {
    final state = LibraryState.of(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    // folder 源的路径是设备相关的,备份了也恢复不了,直接排除
    final sources = state.sources.where((s) => s.kind != SourceKind.folder).toList();
    if (sources.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('还没有可备份的源')));
      return;
    }
    final json = SourceBackup.encode(
        sources, state.items, await state.repository.kvSnapshot(SourceBackup.kvWhitelist));
    final path = await SourceBackup.saveToDisk(json);
    if (!mounted) return;
    if (path != null) {
      messenger.showSnackBar(SnackBar(
        content: Text('已备份 ${sources.length} 个源到:\n$path\n'
            '(备份含接口密钥,自己保管,别随手转发)'),
        duration: const Duration(seconds: 8),
      ));
      return;
    }
    await Clipboard.setData(ClipboardData(text: json));
    if (!mounted) return;
    messenger.showSnackBar(const SnackBar(
      content: Text('这台系统不让 App 选保存位置,备份已复制到剪贴板:'
          '粘贴到备忘录/文件里存好,重装后粘回「导入订阅」框即可恢复'),
      duration: Duration(seconds: 10),
    ));
  }

  /// 从备份文件恢复(源 + 收藏/进度/历史)。读出来不是本 App 的备份
  /// 格式时,当作 TVBox 订阅转给 [_importSubscription](预填进粘贴框)。
  Future<void> _restoreBackup() async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(
      content: Text('读取文件…'),
      duration: Duration(seconds: 15),
    ));
    final text = await SourceBackup.pickBackupText();
    messenger.hideCurrentSnackBar();
    if (!mounted) return;
    final t = text?.trim() ?? '';
    if (t.isEmpty) return; // 用户取消选择

    final data = SourceBackup.tryDecode(t);
    if (data == null) {
      messenger.showSnackBar(const SnackBar(
        content: Text('不是 AllVideo 备份文件,转入订阅导入流程'),
        duration: Duration(seconds: 3),
      ));
      await _importSubscription(preset: t);
      return;
    }

    final state = LibraryState.of(context, listen: false);
    // 备份里的源 -> Source 模型:v2 带原始 id(条目挂靠全靠它对上),
    // v1 没有就现场生成。folder 源的路径是设备相关的,恢复不了,跳过。
    final sources = <Source>[];
    for (final b in data.sources) {
      if (b.location.isEmpty || b.kind == SourceKind.folder.name) continue;
      sources.add(Source(
        id: b.id.isEmpty ? newId() : b.id,
        name: b.name,
        kind: SourceKind.parse(b.kind),
        location: b.location,
        addedAt: b.addedAt > 0 ? b.addedAt : DateTime.now().millisecondsSinceEpoch,
        configJson: b.configJson,
      ));
    }
    final remap = await state.restoreSources(sources);

    // 新插回的播放列表源顺手拉一次内容;联网失败不挡恢复
    //(用户之后可在源管理里手动刷新)。
    var m3uOk = 0;
    for (final s in sources) {
      if (s.kind != SourceKind.m3u) continue;
      if (remap[s.id] != s.id) continue; // 已存在的老源,内容本来就在
      final r = await state.refresh(s);
      if (r.ok) m3uOk++;
    }

    final nItems = await state.restoreBackupItems(data.items, remap);
    // v3 备份还带 kv 设置(assrt token / LLM 配置 / 开关):写回后整体重读
    if (data.kv.isNotEmpty) {
      for (final e in data.kv.entries) {
        await state.repository.setSetting(e.key, e.value);
      }
      await state.load();
    }
    if (!mounted) return;
    setState(() {
      _clearSearchResults();
      _resetCat();
    });
    messenger.showSnackBar(SnackBar(
      content: Text('恢复完成:${sources.length} 个源'
          '${m3uOk > 0 ? '(其中 $m3uOk 个播放列表已重新拉取)' : ''}、'
          '$nItems 条收藏/进度已合并'),
      duration: const Duration(seconds: 6),
    ));
  }

  /// 订阅导入：粘贴 TVBox 风格的订阅地址（或整段 JSON）→ 解析出
  /// type=1 的 JSON 站点 → 批量入库。只做格式互操作，App 不内置
  /// 也不推荐任何订阅来源。[preset] 给「备份文件格式不对转进来」预填用。
  Future<void> _importSubscription({String? preset}) async {
    final state = LibraryState.of(context, listen: false);
    final messenger = ScaffoldMessenger.of(context);
    final input = TextEditingController(text: preset);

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

    // 30s:fetchRaw 有 25s 整体超时,期间这条常驻(会被 hideCurrentSnackBar 主动关)
    messenger.showSnackBar(const SnackBar(
      content: Text('正在拉取订阅…'),
      duration: Duration(seconds: 30),
    ));
    var raw = text;
    if (!text.startsWith('{') && !text.startsWith('[')) {
      final fetched = await ApiClient.fetchRaw(text);
      if (!mounted) return;
      messenger.hideCurrentSnackBar();
      if (fetched == null) {
        // 6s 自动消失 + 可操作的自查路径:连续重试会排队刷屏,别只给一句模糊的"失败"
        messenger.showSnackBar(const SnackBar(
          content: Text('订阅地址拉取失败(超时/无响应)。先用手机浏览器打开这个地址试试:'
              '浏览器也打不开就是地址失效或被网络拦截,和 App 无关'),
          duration: Duration(seconds: 6),
        ));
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
      _clearSearchResults();
      // 刚导入的采集源多半支持分类浏览：旧的空结果作废
      _resetCat();
    });
    if (_mode != _BrowseMode.search) _loadCatPage(1);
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
      // 新增/改名的源可能改变 CMS 源集合，分类视图重拉
      if (_mode != _BrowseMode.search) _resetCat();
    });
    if (_mode != _BrowseMode.search) _loadCatPage(1);
  }
}

// ---------------------------------------------------------------- 子 widget
//
// 状态源头全部留在 _BrowseScreenState，这里只传数据和回调 ——
// 拆 widget 是为了控制 build 体积和 setState 范围，不引入第二份状态，
// 避免跨 widget 同步问题。

/// 顶部分类 tab 行：横向滚动 ChoiceChip，视觉对齐收藏页的 _FilterBar
/// （选中绿底 0xFF00CC36）。
class _ModeBar extends StatelessWidget {
  const _ModeBar({required this.current, required this.onSelected});

  final _BrowseMode current;
  final ValueChanged<_BrowseMode> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          for (final m in _BrowseMode.values)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(m.label),
                selected: current == m,
                showCheckmark: false,
                labelStyle: TextStyle(
                  fontSize: 12.5,
                  color: current == m ? Colors.white : Colors.white54,
                ),
                selectedColor: const Color(0xFF00CC36),
                backgroundColor: kElevatedSurfaceColor,
                side: BorderSide.none,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                onSelected: (_) => onSelected(m),
              ),
            ),
        ],
      ),
    );
  }
}

/// 搜索结果里的一个可展开分组：头部（44x60 海报 + 剧名 + N 源 + 箭头/播放钮）
/// + 展开后的跨源选集行。电影（并集单行且无集数）不展开，头部直接是播放钮。
class _SeriesSection extends StatelessWidget {
  const _SeriesSection({
    required this.hit,
    required this.expanded,
    required this.loading,
    required this.rows,
    required this.openingId,
    required this.onToggle,
    required this.onPlayRow,
    required this.onPickSource,
  });

  final SeriesHit hit;
  final bool expanded;

  /// 正在补拉详情（section 体内显示小转圈）
  final bool loading;

  /// 跨源选集并集；首次点击懒加载完成前为 null
  final List<EpisodeRow>? rows;

  /// 全局「正在打开」标记，行级 key = '${hit.key}:$行号'
  final String? openingId;

  final VoidCallback onToggle;
  final ValueChanged<int> onPlayRow;
  final ValueChanged<int> onPickSource;

  bool get _isMovie => rows != null && rows!.length == 1 && rows!.first.epNum == null;

  @override
  Widget build(BuildContext context) {
    final list = rows ?? const <EpisodeRow>[];
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: kElevatedSurfaceColor,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: 44,
                      height: 60,
                      child: hit.poster != null && hit.poster!.isNotEmpty
                          ? PosterImage(
                              url: hit.poster!,
                              fallbackTitle: hit.title,
                            )
                          : PosterFallback(title: hit.title),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          hit.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            height: 1.25,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Chip2(label: '${hit.entries.length} 源'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_isMovie)
                    // 电影：头部点击不展开，直接走「最清晰」播放流程
                    const Icon(Icons.play_circle_outline, color: Color(0xFF00CC36), size: 28)
                  else
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: const Icon(Icons.expand_more, color: Colors.white38),
                    ),
                ],
              ),
            ),
          ),
          if (loading)
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: Row(
                children: [
                  SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(strokeWidth: 1.5, color: Colors.white38),
                  ),
                  SizedBox(width: 8),
                  Text('正在拉取详情…', style: TextStyle(color: Colors.white38, fontSize: 11)),
                ],
              ),
            ),
          if (expanded && !loading && list.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: Text('没从这组源里拿到选集',
                  style: TextStyle(color: Colors.white30, fontSize: 12)),
            ),
          if (expanded && list.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Column(
                children: [
                  for (var i = 0; i < list.length; i++) ...[
                    if (i > 0)
                      const Divider(
                          height: 1, thickness: 0.5, indent: 14, endIndent: 14, color: Colors.white10),
                    _EpisodeTile(
                      row: list[i],
                      opening: openingId == '${hit.key}:$i',
                      onTap: () => onPlayRow(i),
                      onLongPress: () => onPickSource(i),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 一集的行：左边选集名，右边「N 源」角标 + 播放小图标（打开中换成小转圈）。
/// 点击 = 默认播最清晰；长按 = 手选源。
class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.row,
    required this.opening,
    required this.onTap,
    required this.onLongPress,
  });

  final EpisodeRow row;
  final bool opening;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: opening ? null : onTap,
      onLongPress: opening ? null : onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            Expanded(
              child: Text(
                row.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
            const SizedBox(width: 8),
            Chip2(label: '${row.sourceCount} 源'),
            const SizedBox(width: 8),
            opening
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white54),
                  )
                : const Icon(Icons.play_arrow, size: 20, color: Colors.white54),
          ],
        ),
      ),
    );
  }
}

/// 分类视图的网格卡片：海报 + N 源角标 + 标题 + 源名行
/// （原浏览页网格卡片原样抽出，视觉不变）。
class _SeriesGridCard extends StatelessWidget {
  const _SeriesGridCard({required this.hit, required this.opening, required this.onTap});

  final SeriesHit hit;
  final bool opening;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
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
                        ? PosterImage(
                            url: hit.poster!,
                            fallbackTitle: hit.title,
                            aspectRatio: 2 / 3,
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
  }
}
