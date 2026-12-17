import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../core/episode.dart';
import '../data/repository.dart';
import '../data/subscription.dart';
import '../models/api_source.dart';
import '../models/models.dart';

enum LibraryFilter { all, favorite, history, unwatched }

/// 全局唯一的内存态 + 落库入口。
///
/// 没有引 provider / riverpod —— 一个 `InheritedNotifier` 就够了，
/// 少一个依赖就少一处版本冲突的可能。
class LibraryState extends ChangeNotifier {
  LibraryState(this.repository);

  final Repository repository;

  List<MediaItem> _items = const [];
  List<Source> _sources = const [];
  bool _loading = true;
  String _query = '';
  LibraryFilter _filter = LibraryFilter.all;
  bool _autoplayNext = true;
  int _resumeThresholdSec = 20;
  bool _autoScanFolders = true;
  Map<String, String> _lastSeriesSource = const {};

  /// 跳过片头/片尾(秒,0=关)。片头:剧集从第 N 秒起播;
  /// 片尾:距结尾不足 N 秒提前收尾(自动连播开着就进下一集)。
  int _introSkipSec = 0;
  int _outroSkipSec = 0;

  /// 边看边缓存:HLS 走本地代理,分片先落盘再播(断网能播已缓存部分,
  /// 后台顺手把整集提前拉完)。
  bool _prefetchEnabled = true;

  /// 边看边缓存的体积上限(MB,0=不限)。只约束后台预取,播放不受影响。
  int _prefetchCapMb = 2048;

  /// AMOLED 纯黑背景(更省电的近黑色表面)。
  bool _amoledTheme = false;

  bool get loading => _loading;
  List<Source> get sources => _sources;

  /// 「浏览」页顶栏下拉框的数据源。
  List<Source> get apiSources =>
      _sources.where((s) => s.kind == SourceKind.api).toList();
  String get query => _query;
  LibraryFilter get filter => _filter;
  bool get autoplayNext => _autoplayNext;
  int get resumeThresholdSec => _resumeThresholdSec;
  bool get autoScanFolders => _autoScanFolders;
  int get introSkipSec => _introSkipSec;
  int get outroSkipSec => _outroSkipSec;
  bool get prefetchEnabled => _prefetchEnabled;
  int get prefetchCapMb => _prefetchCapMb;
  bool get amoledTheme => _amoledTheme;

  /// 给代理用的字节口径;0 = 不限。
  int? get prefetchCapBytes => _prefetchCapMb <= 0 ? null : _prefetchCapMb * 1048576;

  List<MediaItem> get items => _items;

  /// 当前筛选 + 搜索命中的条目，就是首页列表要渲染的东西。
  List<MediaItem> get visible {
    final q = _query.trim().toLowerCase();
    Iterable<MediaItem> it = _items;

    switch (_filter) {
      case LibraryFilter.favorite:
        it = it.where((e) => e.favorite);
        break;
      case LibraryFilter.history:
        // 「最近」= 播过的 + 新加的都算,不做过滤只靠下面的时间排序
        // (lastPlayedAt ?? addedAt 倒序)。原语义(仅 lastPlayedAt!=null)会让
        // 新添加的本地视频在 收藏/最近 两个视图里都不可见 —— 用户去掉
        // 「全部」筛选后就没有能看见它们的地方了。
        break;
      case LibraryFilter.unwatched:
        it = it.where((e) => e.progressMs == 0);
        break;
      case LibraryFilter.all:
        break;
    }

    if (q.isNotEmpty) {
      it = it.where((e) =>
          e.title.toLowerCase().contains(q) || (e.groupTitle?.toLowerCase().contains(q) ?? false));
    }

    final list = it.toList();
    // 「最近播放」排前面对追剧场景最顺手；没播过的按入库顺序垫后面。
    list.sort((a, b) {
      final av = a.lastPlayedAt ?? a.addedAt;
      final bv = b.lastPlayedAt ?? b.addedAt;
      return bv.compareTo(av);
    });
    // 「最近」/「收藏」视图按剧名键去重:一部剧一行/一张卡 ——
    // 收藏挂剧后,同剧的多源条目不该霸屏(收藏取并集,展示取代表)。
    // 搜索「最近」时不去重 —— 搜集数时看到每一条更符合预期。
    if ((_filter == LibraryFilter.history && q.isEmpty) ||
        _filter == LibraryFilter.favorite) {
      final seen = <String>{};
      final deduped = <MediaItem>[];
      for (final e in list) {
        if (seen.add(normalizeSeriesKey(e.title))) deduped.add(e);
      }
      return deduped;
    }
    return list;
  }

  /// 按剧名聚合：能解析出集数的按剧名归组，解析不出来的自成一组（用原标题做键）。
  /// 组内按 季 → 集 → 标题 排序，这样把整组丢进播放器就是正确的连播顺序。
  Map<String, List<MediaItem>> get seriesGroups {
    final out = <String, List<MediaItem>>{};
    for (final e in visible) {
      final info = parseEpisode(e.title);
      final key = (info != null && info.seriesName.isNotEmpty) ? info.seriesName : e.title;
      (out[key] ??= []).add(e);
    }
    for (final list in out.values) {
      list.sort((a, b) {
        final ia = parseEpisode(a.title);
        final ib = parseEpisode(b.title);
        final sa = ia?.season ?? 0;
        final sb = ib?.season ?? 0;
        if (sa != sb) return sa.compareTo(sb);
        final ea = ia?.episode ?? 0;
        final eb = ib?.episode ?? 0;
        if (ea != eb) return ea.compareTo(eb);
        return a.title.compareTo(b.title);
      });
    }
    return out;
  }

  /// 「继续观看」横滑用的数据。只留没看完、且真的看了一会儿的;
  /// 同一部剧换源/换线路后会留下多条条目(进度虽已迁到新条目,旧的还在),
  /// 按剧名键去重:一部剧只占一格,取最近播的那条。
  List<MediaItem> get continueWatching {
    final list = _items
        .where((e) => e.hasProgress && !e.isFinished && e.progressMs > 30000)
        .toList()
      ..sort((a, b) => (b.lastPlayedAt ?? 0).compareTo(a.lastPlayedAt ?? 0));
    final seen = <String>{};
    final out = <MediaItem>[];
    for (final e in list) {
      if (seen.add(normalizeSeriesKey(e.title))) out.add(e);
    }
    return out.length > 12 ? out.sublist(0, 12) : out;
  }

  /// 按分组聚合，用于「全部」页的分组标题展示。
  Map<String, List<MediaItem>> get grouped {
    final out = <String, List<MediaItem>>{};
    for (final e in visible) {
      (out[e.groupTitle ?? '未分组'] ??= []).add(e);
    }
    return out;
  }

  Set<String> get groupNames => grouped.keys.toSet();

  Future<void> load() async {
    _loading = true;
    notifyListeners();
    final results = await Future.wait([
      repository.items(),
      repository.sources(),
      repository.getBool('autoplay_next', fallback: true),
      repository.getSetting('resume_threshold'),
      repository.getBool('auto_scan_folders', fallback: true),
      repository.getSetting('series_last_source'),
      repository.getSetting('intro_skip_sec'),
      repository.getSetting('outro_skip_sec'),
      repository.getBool('prefetch_enabled', fallback: true),
      repository.getSetting('prefetch_cap_mb'),
      repository.getBool('amoled_theme', fallback: false),
    ]);
    _items = results[0] as List<MediaItem>;
    _sources = results[1] as List<Source>;
    _autoplayNext = results[2] as bool;
    _resumeThresholdSec = int.tryParse(results[3] as String? ?? '') ?? 20;
    _autoScanFolders = results[4] as bool;
    _lastSeriesSource = _decodeStringMap(results[5] as String?);
    _introSkipSec = int.tryParse(results[6] as String? ?? '') ?? 0;
    _outroSkipSec = int.tryParse(results[7] as String? ?? '') ?? 0;
    _prefetchEnabled = results[8] as bool;
    _prefetchCapMb = int.tryParse(results[9] as String? ?? '') ?? 2048;
    _amoledTheme = results[10] as bool;
    _loading = false;
    notifyListeners();

    // 「本地视频默认导入」:启动加载完成后自动重扫绑定的文件夹源。
    // 放在首屏渲染之后跑,不挡 UI;importFolder 幂等,已有条目的
    // 进度/收藏原样保留,只把新出现的文件补进来。
    if (_autoScanFolders && _sources.any((s) => s.kind == SourceKind.folder)) {
      unawaited(rescanFolderSources());
    }
  }

  /// 逐个重扫「本地文件夹」源并合并新文件。单个文件夹读不了
  /// (拔了 SD 卡 / 权限被收)只跳过它,不影响其它文件夹。
  Future<void> rescanFolderSources() async {
    final folders = _sources.where((s) => s.kind == SourceKind.folder).toList();
    for (final s in folders) {
      try {
        await repository.refreshSource(s);
      } catch (_) {
        // refreshSource 内部已把错误降级成 ImportOutcome;这里是双保险
      }
    }
    await Future.wait([reloadItems(), reloadSources()]);
  }

  Future<void> setAutoScanFolders(bool v) async {
    _autoScanFolders = v;
    notifyListeners();
    await repository.setBool('auto_scan_folders', v);
  }

  // -------------------------------------------------------- 同剧记住线路

  /// 一部剧(归一化剧名键)最近一次用的源 id。
  /// 换源候选 / 选集并集的默认线路把它排最前 —— 追剧的人几乎总想
  /// 沿用上次那条线,清晰度差一档的体感远小于「莫名跳到别的源」。
  /// 存 kv('series_last_source'),容量 200,超出按插入序淘汰最老。
  String? lastSourceForSeries(String seriesKey) =>
      seriesKey.isEmpty ? null : _lastSeriesSource[seriesKey];

  Future<void> noteSeriesSource(String seriesKey, String sourceId) async {
    if (seriesKey.isEmpty) return;
    if (_lastSeriesSource[seriesKey] == sourceId) return; // 没变化不写盘
    _lastSeriesSource[seriesKey] = sourceId;
    if (_lastSeriesSource.length > 200) {
      // 普通 Map 保持插入序:删掉最早插入的键
      _lastSeriesSource.remove(_lastSeriesSource.keys.first);
    }
    await repository.setSetting('series_last_source', jsonEncode(_lastSeriesSource));
  }

  static Map<String, String> _decodeStringMap(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final m = jsonDecode(raw);
      if (m is Map) {
        return {for (final e in m.entries) e.key.toString(): e.value.toString()};
      }
    } catch (_) {
      // 存坏了就当没有
    }
    return const {};
  }

  /// 只刷新条目，不动源列表 —— 存进度后调用，比全量 load 轻。
  /// 库变大后优先走「脏行定向补拉」(见 Repository.consumeDirtyItems):
  /// 播放页退出只刷新真正动过的那几条,不再整表重载。
  Future<void> reloadItems() async {
    final dirty = repository.consumeDirtyItems();
    if (dirty != null) {
      var changed = false;
      for (final id in dirty) {
        final it = await repository.itemById(id);
        final i = _items.indexWhere((e) => e.id == id);
        if (it == null) {
          if (i >= 0) {
            _items.removeAt(i);
            changed = true;
          }
          continue;
        }
        if (i >= 0) {
          _items[i] = it;
        } else {
          _items.add(it);
        }
        changed = true;
      }
      if (changed) notifyListeners();
      return;
    }
    _items = await repository.items();
    notifyListeners();
  }

  Future<void> reloadSources() async {
    _sources = await repository.sources();
    notifyListeners();
  }

  void setQuery(String v) {
    if (_query == v) return;
    _query = v;
    notifyListeners();
  }

  // -------------------------------------------------------- 收藏挂「剧」

  /// 已收藏的剧集键集合(normalizeSeriesKey(title))。
  /// 「收藏挂剧不挂条目」的语义靠它表达:同剧任意一条目收藏 =
  /// 整部剧收藏,换源/换线路后图标照样亮。
  Set<String> get favSeriesKeys => {
        for (final e in _items)
          if (e.favorite) normalizeSeriesKey(e.title),
      };

  bool isSeriesFav(String seriesKey) => favSeriesKeys.contains(seriesKey);

  void setFilter(LibraryFilter v) {
    if (_filter == v) return;
    _filter = v;
    notifyListeners();
  }

  Future<void> toggleFavorite(MediaItem item) async {
    // 挂剧语义:取反的是「这部剧」的状态(任一条目已收藏 = 已收藏)
    final key = normalizeSeriesKey(item.title);
    final now = isSeriesFav(key);
    await setFavorite(item.id, !now);
  }

  /// 直接写目标值，而不是「取反传入的 item」。
  ///
  /// 播放页必须用这个：它手里的 `MediaItem` 是进页面时的快照，看完一集再点收藏
  /// 时快照早就过期了，`toggleFavorite` 会基于旧值取反，结果永远取消不掉收藏。
  ///
  /// 【挂剧】写的是整部剧:同一剧名键的所有条目一起置位/清除 ——
  /// 收藏 A 源的「庆余年」,B 源同一部的图标也亮;取消就是整部取消。
  /// 条目级 favorite 字段保持为唯一事实源(备份/恢复/重建全兼容),
  /// 「剧」= 同键条目的并集。
  Future<void> setFavorite(String id, bool value) async {
    final target = _items.where((e) => e.id == id).toList();
    if (target.isEmpty) {
      await repository.setFavorite(id, value);
      await reloadItems();
      return;
    }
    final key = normalizeSeriesKey(target.first.title);
    // 同剧的所有条目一起动(内存里的;别的入口后来新增的条目
    // 收藏状态会在下次 reload 时由并集语义自然对齐)
    final group = key.isEmpty
        ? target
        : _items.where((e) => normalizeSeriesKey(e.title) == key).toList();
    for (final e in group) {
      await repository.setFavorite(e.id, value);
      final i = _items.indexOf(e);
      if (i >= 0) _items[i] = e.copyWith(favorite: value);
    }
    notifyListeners();
  }

  Future<void> removeItem(MediaItem item) async {
    await repository.deleteItem(item.id);
    await reloadItems();
    await reloadSources();
  }

  Future<void> clearProgress(MediaItem item) async {
    await repository.clearProgress(item.id);
    await reloadItems();
  }

  Future<ImportOutcome> importUrl(String name, String url) async {
    final r = await repository.importFromUrl(name, url);
    if (r.ok) {
      await Future.wait([reloadItems(), reloadSources()]);
    }
    return r;
  }

  Future<ImportOutcome> importContent(String name, String location, String content) async {
    final r = await repository.importFromContent(name, location, content);
    if (r.ok) {
      await Future.wait([reloadItems(), reloadSources()]);
    }
    return r;
  }

  Future<ImportOutcome> importFolder(String name, String path) async {
    final r = await repository.importFolder(name, path);
    if (r.ok) {
      await Future.wait([reloadItems(), reloadSources()]);
    }
    return r;
  }

  Future<ImportOutcome> refresh(Source s) async {
    final r = await repository.refreshSource(s);
    if (r.ok) {
      await Future.wait([reloadItems(), reloadSources()]);
    }
    return r;
  }

  Future<void> deleteSource(Source s) async {
    await repository.deleteSource(s.id);
    await Future.wait([reloadItems(), reloadSources()]);
  }

  /// 批量删源(测活清理):一次提交,一次刷新。
  Future<int> deleteSources(List<String> ids) async {
    await repository.deleteSources(ids);
    await Future.wait([reloadItems(), reloadSources()]);
    return ids.length;
  }

  Future<Source> addApiSource({
    required String name,
    required String baseUrl,
    required ApiSourceConfig config,
  }) async {
    final s = await repository.addApiSource(name: name, baseUrl: baseUrl, config: config);
    await reloadSources();
    return s;
  }

  Future<void> updateApiSource(String id, {String? name, ApiSourceConfig? config}) async {
    await repository.updateApiSource(id, name: name, config: config);
    await reloadSources();
  }

  /// 订阅导入用的批量入库：逐条写入，最后只刷一次源列表 ——
  /// 一次导几十个源时，不能每条都触发一轮 reloadSources + 全树重建。
  Future<int> addApiSources(List<SubSite> sites) async {
    for (final s in sites) {
      await repository.addApiSource(name: s.name, baseUrl: s.baseUrl, config: s.config);
    }
    await reloadSources();
    return sites.length;
  }

  /// 全量备份恢复(backup.dart v2):源按原始 id 插回(条目的挂靠
  /// 才对得上),返回 老id->现id 的映射给条目恢复用。
  Future<Map<String, String>> restoreSources(List<Source> sources) async {
    final remap = await repository.restoreSources(sources);
    await reloadSources();
    return remap;
  }

  /// 全量备份恢复的条目半场:收藏/进度合并回库(见 repository.restoreItems)。
  Future<int> restoreBackupItems(List<MediaItem> items, Map<String, String> remap) async {
    final n = await repository.restoreItems(items, remap);
    await reloadItems();
    return n;
  }

  Future<void> setAutoplayNext(bool v) async {    _autoplayNext = v;
    notifyListeners();
    await repository.setBool('autoplay_next', v);
  }

  Future<void> setResumeThreshold(int seconds) async {
    _resumeThresholdSec = seconds;
    notifyListeners();
    await repository.setSetting('resume_threshold', seconds.toString());
  }

  Future<void> setIntroSkip(int seconds) async {
    _introSkipSec = seconds;
    notifyListeners();
    await repository.setSetting('intro_skip_sec', seconds.toString());
  }

  Future<void> setOutroSkip(int seconds) async {
    _outroSkipSec = seconds;
    notifyListeners();
    await repository.setSetting('outro_skip_sec', seconds.toString());
  }

  Future<void> setPrefetchEnabled(bool v) async {
    _prefetchEnabled = v;
    notifyListeners();
    await repository.setBool('prefetch_enabled', v);
  }

  Future<void> setPrefetchCapMb(int v) async {
    _prefetchCapMb = v;
    notifyListeners();
    await repository.setSetting('prefetch_cap_mb', v.toString());
  }

  Future<void> setAmoledTheme(bool v) async {
    _amoledTheme = v;
    notifyListeners();
    await repository.setBool('amoled_theme', v);
  }

  /// 清空媒体库但【保留源】—— 用户改的口径:重新配一套源麻烦,
  /// 条目/进度/收藏可以再拉回来。搜索历史/热榜缓存一并清掉。
  Future<void> wipeLibrary() async {
    await repository.wipeLibrary();
    _items = await repository.items();
    notifyListeners();
  }

  // ------------------------------------------------------------ 跨页跳转

  /// 「本地」tab 的底栏索引(0首页/1分类/2收藏/3本地/4我的)。
  /// 加完本地视频后跳过去用([pickAndAddLocalVideos])。
  static const int kTabLocal = 3;

  String? _pendingBrowseQuery;
  int? _pendingTab;

  /// 编程切 tab:目前用在「加完本地视频 → 切到本地 tab」。
  /// ShellScreen 消费 [_pendingTab],取出即置空,只触发一次。
  void requestTab(int index) {
    _pendingTab = index;
    notifyListeners();
  }

  /// 网页 tab「找资源」：把提取到的剧名送去浏览页并请求切到那个 tab。
  /// ShellScreen 消费 [_pendingTab]，分类页消费 [_pendingBrowseQuery]，
  /// 各自取出即置空，保证只触发一次。
  void requestBrowseSearch(String query) {
    _pendingBrowseQuery = query;
    _pendingTab = 1; // 底栏顺序：0 首页 / 1 分类 / 2 收藏 / 3 AI / 4 网页 / 5 我的
    notifyListeners();
  }

  String? consumePendingBrowseQuery() {
    final q = _pendingBrowseQuery;
    _pendingBrowseQuery = null;
    return q;
  }

  int? consumePendingTab() {
    final t = _pendingTab;
    _pendingTab = null;
    return t;
  }

  // ------------------------------------------------------------ inheritance

  static Widget wrap({required LibraryState state, required Widget child}) =>
      _InheritedLibrary(state: state, child: child);

  static LibraryState of(BuildContext context, {bool listen = true}) {
    final w = listen
        ? context.dependOnInheritedWidgetOfExactType<_InheritedLibrary>()
        : context.getInheritedWidgetOfExactType<_InheritedLibrary>();
    assert(w != null, '没有找到 LibraryState —— 确认 widget 树里有 LibraryState.wrap()');
    return w!.state;
  }
}

class _InheritedLibrary extends InheritedNotifier<LibraryState> {
  const _InheritedLibrary({required LibraryState state, required super.child})
      : super(notifier: state);

  LibraryState get state => notifier!;
}
