import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/episode.dart';
import '../core/format.dart';
import '../core/gate.dart';
import '../core/hls.dart';
import '../core/llm_defaults.dart';
import '../core/theme.dart';
import '../data/aggregator.dart';
import '../data/api_client.dart';
import '../data/llm_chat.dart';
import '../data/llm_mapper.dart';
import '../data/quality.dart';
import '../data/play_cache_proxy.dart';
import '../data/repository.dart';
import '../data/source_health.dart';
import '../data/subtitles.dart';
import '../models/api_source.dart';
import '../models/models.dart';
import '../state/library_state.dart';

/// 播放页。
///
/// 一次只往 mpv 里塞一个 [Media]，播放列表顺序由本页自己维护（[_index]）。
/// 这样比用 media_kit 的 Playlist 模式可控得多 —— 我们需要在切集时单独
/// 保存上一集的进度、单独读取下一集的续播位置。
class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key, required this.items, required this.initialIndex});

  final List<MediaItem> items;
  final int initialIndex;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  final Player _player = Player();
  late final VideoController _controller;

  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _saveTimer;
  Timer? _hideTimer;
  Timer? _flashTimer;

  late Repository _repo;
  late LibraryState _state;
  late bool _autoplayNext;
  late int _resumeThresholdSec;

  /// 边看边缓存的本地代理(见 play_cache_proxy.dart)。每次起播/换源/
  /// 切档重建(请求头档位可能变了),磁盘缓存跨会话复用。
  PlayCacheProxy? _proxy;
  late bool _prefetchEnabled;

  /// 「下一集预热」用的独立代理:本集尾声启动,把下一集分片先拉进
  /// 缓存;切到下一集时正常播放代理直接命中,起播和断网衔接都顺。
  PlayCacheProxy? _warmProxy;
  bool _warmedNext = false;

  /// widget.items 的 State 内可变副本。换源会整体替换这份列表 ——
  /// 选集墙 / 上下一集 / 自动连播读的都是它，替换后自动落到新源上。
  late List<MediaItem> _items;

  /// 进页时的 API 源快照（listen:false，沿用 repo/autoplayNext 的模式）。
  /// 换源只在这个列表里找候选，播放中增删源不会半途改变行为。
  late List<Source> _apiSources;

  /// 源健康度快照(进页时读一次)。换源候选按它排序:成功率高的先试。
  Map<String, SourceHealth> _health = const {};

  /// 换源搜索/切换进行中，盖一层转圈防重复触发。
  bool _switching = false;

  /// 转圈层文案：换源和切清晰度共用同一层遮罩，各自报各自在等什么。
  /// 置 _switching=true 时一起写，落回 false 时一起清。
  String? _switchingLabel;

  /// 当前「实际在播」的清晰度档位（地址 + 人话标签）。
  /// null = 没切过档，播的是条目原始地址 —— HLS 主列表交给 ffmpeg 自己
  /// 挑档（默认挑最高）。只有 _switchQuality 成功才写；_open 一律重置回 null。
  String? _activeQualityUrl;
  String? _activeQualityLabel;

  int _index = 0;
  bool _controlsVisible = true;
  bool _scrubbing = false;
  double _scrubValue = 0;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _buffering = false;
  Tracks _tracks = const Tracks();
  double _rate = 1.0;
  double _volume = 100;

  /// 长按临时 2× 生效中(手势层置位,松开复位回用户自选的 [_rate])。
  bool _speedHold = false;

  /// 手动字幕延迟(毫秒;正=延后,负=提前)。切集/换源/切清晰度重开流后
  /// mpv 会把 sub-delay 重置回 0,所以存字段、每次 _open 后重放。
  int _subDelayMs = 0;

  /// 跳过片头/片尾(秒,0=关)。进页时从 LibraryState 读快照。
  late int _introSkipSec;
  late int _outroSkipSec;

  /// 片尾自动跳已为哪条条目触发过(一集只跳一次;_open 换集时清)。
  String? _outroFiredFor;

  /// 全局字幕开关（kv 'subtitles_enabled' 持久化，默认开）。
  /// 与「字幕轨」单次选择的区别：开关在每次起播后都压掉字幕轨，
  /// 记住之后切集/连播/换源/切清晰度全都跟随，不用每集手动关。
  bool _subsEnabled = true;
  String? _error;
  String? _flash;
  Offset? _doubleTapAt;

  MediaItem get _current => _items[_index];
  bool get _isLive => _duration <= Duration.zero;

  /// 收藏状态以本地覆盖为准 —— `widget.items` 是进播放页时的快照，
  /// 直接读 `_current.favorite` 会一直是旧值，图标点了不变。
  bool? _favOverride;
  /// 收藏挂剧:进页快照可能不带收藏位,用「同剧任一条目已收藏」兜底,
  /// 换源/换线路后图标照样亮。
  bool get _isFav =>
      _favOverride ??
      (_current.favorite ||
          _state.isSeriesFav(normalizeSeriesKey(_current.title)));

  @override
  void initState() {
    super.initState();

    _items = List.of(widget.items);
    final n = _items.length;
    // items 为空时 clamp(0, -1) 会抛 ArgumentError，先兜住。
    _index = n == 0 ? 0 : widget.initialIndex.clamp(0, n - 1);

    final state = LibraryState.of(context, listen: false);
    _repo = state.repository;
    _state = state;
    _autoplayNext = state.autoplayNext;
    _resumeThresholdSec = state.resumeThresholdSec;
    _introSkipSec = state.introSkipSec;
    _outroSkipSec = state.outroSkipSec;
    _prefetchEnabled = state.prefetchEnabled;
    _apiSources = state.apiSources;

    // 健康度快照异步读一次,换源候选排序用
    unawaited(SourceHealthStore.instance.loadAll().then((m) {
      if (mounted) setState(() => _health = m);
    }));

    _controller = VideoController(_player);
    _bind();

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    // main.dart 把方向锁死在竖屏了，播放页必须放开，否则横屏视频永远是竖的
    // —— 那句「播放页里 SystemChrome 会自己放开方向」的注释靠的就是这一行。
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);

    // 放到首帧之后再 open：_open 里有 setState，在 initState 里同步调用不安全。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // 进页先把 DB 里的进度/收藏回填到条目快照上(搜索/选集并集入口的
      // 快照不带历史进度,不回填的话看过的集从头播)。必须赶在第一次
      // _open 之前 —— 续播判断读的就是这份快照。
      await _hydrateProgressFromDb();
      // 倍速记忆:上次选过的倍速直接生效(不用每次再点)
      final savedRate = double.tryParse(await _repo.getSetting('play_rate') ?? '');
      if (savedRate != null && savedRate > 0 && savedRate != 1.0) {
        _rate = savedRate;
      }
      if (!mounted) return;
      // mpv 属性必须赶在第一次 open 之前设好 —— load-unsafe-playlist 在
      // loadfile 展开播放列表那一刻就会被检查，晚一步照样报 unsafe。
      await _tuneMpv();
      if (!mounted) return;
      // 字幕开关也要在首集起播前读到，否则关闭状态第一集会闪一下字幕
      _subsEnabled = await _repo.getBool('subtitles_enabled', fallback: true);
      if (!mounted) return;
      _open(_index, resume: true);
      _scheduleHide();
    });
  }

  /// mpv 行为微调（只对桌面/移动端的 NativePlayer 生效，web 端直接跳过）：
  ///
  /// 1. load-unsafe-playlist：采集站给的「播放地址」经常是普通 m3u/m3u8
  ///    播放列表而不是标准 HLS，media_kit 内置的 libmpv 默认把网络播放列表
  ///    当不安全内容拒载（报错 "Use the --load-unsafe-playlist to load it
  ///    anyway."）。新旧 mpv 的选项名单复数拼写不同，两个都设 ——
  ///    不存在的属性 mpv 只会静默忽略，不会抛。
  /// 2. force-seekable：部分 HTTP 直链不声明 Range 支持，mpv 判为不可
  ///    seek，快进/快退点了毫无反应；强制可 seek 后靠解复用缓存跳转。
  /// 3. 流畅度四件套（2026-12-17「网速不差还卡」的两类根源）：
  ///    - hwdec=auto-safe：mpv 默认**软解**，1080P/H.265 在手机上必掉帧
  ///      （「画面一顿一顿但进度在走」就是它）；auto-safe 能硬解就硬解，
  ///      选不出安全方式自动回落软解，不会花屏；
  ///    - demuxer-readahead-secs=30：默认只往前备几秒，HLS 一个分片一个
  ///      请求，带宽再大、单请求往返延迟一抖就断流停等（「转圈等缓冲」），
  ///      备 30 秒抗抖；
  ///    - demuxer-max-bytes / -back-bytes：缓存上限与回看窗口
  ///      （短距离回退不用重新拉）；
  ///    - stream-lavf-o 重连：采集站 CDN 偶发掐断连接，默认直接卡死，
  ///      自动重连比换源兜底便宜得多。
  ///
  /// 注意：这里【不设】全局 user-agent/referrer。历史上设过全局浏览器 UA，
  /// 结果一批 CDN 对浏览器 UA 返回 HTML 引导页而不是视频流，mpv 报
  /// "Failed to recognize file format"（2026-12-15 真实回归）。请求头现在
  /// 按「档位」逐次起播时随 Media.httpHeaders 传入，见 _playHeadersFor。
  Future<void> _tuneMpv() async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('load-unsafe-playlist', 'yes');
      await platform.setProperty('load-unsafe-playlists', 'yes');
      await platform.setProperty('force-seekable', 'yes');
      await platform.setProperty('hwdec', 'auto-safe');
      await platform.setProperty('demuxer-readahead-secs', '30');
      await platform.setProperty('demuxer-max-bytes', '268435456'); // 256MiB
      await platform.setProperty('demuxer-max-back-bytes', '67108864'); // 64MiB
      await platform.setProperty(
          'stream-lavf-o', 'reconnect=1,reconnect_streamed=1,reconnect_delay_max=5');
    } catch (_) {
      // 设置失败不挡播放，最多维持 mpv 默认行为。
    }
  }

  /// 把 DB 里的进度/时长/收藏回填到进页时传入的条目快照。
  ///
  /// 播放页的 items 常来自「现场构建」的列表(聚合搜索结果、选集并集、
  /// 网页嗅探直链),快照里的进度永远是 0 —— 不回填的话,看过的集从
  /// 这些入口进去都从头播,收藏图标也不亮(2026-12-17 用户实测:
  /// 「观看过的切换源、刷新都是从头播放」)。批量一次 IN 查询,
  /// 分片防超 SQLite 参数上限。
  Future<void> _hydrateProgressFromDb() async {
    if (_items.isEmpty) return;
    try {
      final dbItems = await _repo.itemsByIds([for (final e in _items) e.id]);
      if (dbItems.isEmpty) return;
      var touched = false;
      for (var i = 0; i < _items.length; i++) {
        final db = dbItems[_items[i].id];
        if (db == null) continue;
        final cur = _items[i];
        if (db.progressMs <= cur.progressMs &&
            db.durationMs <= cur.durationMs &&
            db.favorite == cur.favorite) {
          continue;
        }
        _items[i] = cur.copyWith(
          progressMs: db.progressMs > cur.progressMs ? db.progressMs : cur.progressMs,
          durationMs: db.durationMs > cur.durationMs ? db.durationMs : cur.durationMs,
          favorite: db.favorite || cur.favorite,
          lastPlayedAt: db.lastPlayedAt ?? cur.lastPlayedAt,
          playCount: db.playCount > cur.playCount ? db.playCount : cur.playCount,
        );
        touched = true;
      }
      if (touched && mounted) setState(() {});
    } catch (_) {
      // 回填失败不挡播放,大不了维持从头播的老行为
    }
  }

  /// 当前地址要不要走边看边缓存代理:开关开着 + http(s) + m3u8/m3u 扩展名。
  /// 每次调用都换一个新代理(旧代理停掉 —— 请求头档位/地址可能变了),
  /// 磁盘缓存按上游 URL 哈希落盘,跨代理实例/跨会话复用。
  Future<String> _proxyUrlFor(String url, Map<String, String> headers) async {
    final old = _proxy;
    _proxy = null;
    if (old != null) unawaited(old.stop());
    if (!_prefetchEnabled) return url;
    if (!url.startsWith('http://') && !url.startsWith('https://')) return url;
    final plain = url.toLowerCase().split('?').first;
    if (!plain.endsWith('.m3u8') && !plain.endsWith('.m3u')) return url;
    final proxy =
        await PlayCacheProxy.start(url, headers, capBytes: _state.prefetchCapBytes);
    if (proxy == null) return url;
    _proxy = proxy;
    return proxy.localUrl;
  }

  /// 本集尾声(最后 3 分钟)把下一集的分片提前拉进缓存。
  /// 用独立的「预热代理」:不干扰正在播的流,切到下一集时
  /// 正常播放代理直接命中盘上文件,起播/断网衔接都顺。
  Future<void> _warmNextEpisode() async {
    if (!_prefetchEnabled || _index + 1 >= _items.length) return;
    final next = _items[_index + 1];
    final url = next.mediaUrl;
    if (!url.startsWith('http://') && !url.startsWith('https://')) return;
    final plain = url.toLowerCase().split('?').first;
    if (!plain.endsWith('.m3u8') && !plain.endsWith('.m3u')) return;
    final old = _warmProxy;
    _warmProxy = null;
    if (old != null) unawaited(old.stop());
    final proxy = await PlayCacheProxy.start(url, _playHeaders ?? next.httpHeaders,
        capBytes: _state.prefetchCapBytes);
    if (proxy == null) return;
    _warmProxy = proxy;
    await proxy.warmUp();
  }

  void _bind() {
    _subs.add(_player.stream.position.listen((p) {
      if (_scrubbing || !mounted) return;
      // 位置动了 = 没卡死,看门狗撤岗
      if (_stallTimer != null && p != _stallPosAtStart) {
        _stallTimer?.cancel();
        _stallTimer = null;
      }
      // 起播 1 秒左右顺手截本地视频首帧(有 _thumbTriedId 挡着,只试一次)
      if (p > const Duration(milliseconds: 900)) {
        unawaited(_maybeCaptureThumb());
      }
      // 跳过片尾:距结尾不足设定秒数提前收尾(开自动连播→直接进下一集,
      // 关了→本集标为看完停住)。放在「隐藏控制条跳过重绘」之前 ——
      // 它不依赖 UI,不能被跳过。15 秒守卫防超短片被秒跳。
      if (_outroSkipSec > 0 &&
          _outroFiredFor != _current.id &&
          _duration > Duration.zero &&
          p > const Duration(seconds: 15) &&
          _duration - p <= Duration(seconds: _outroSkipSec)) {
        _outroFiredFor = _current.id;
        unawaited(_onCompleted());
        return;
      }
      // 下一集预热:本集只剩最后 3 分钟时,把下一集分片提前拉进缓存
      if (!_warmedNext &&
          _items.length > 1 &&
          _index + 1 < _items.length &&
          _duration > Duration.zero &&
          _duration - p <= const Duration(minutes: 3)) {
        _warmedNext = true;
        unawaited(_warmNextEpisode());
      }
      // 控制条隐藏时跳过重绘:位置流每秒触发几十次,每次 setState 都
      // 重建整个覆盖层(顶栏/底栏/进度条),和视频渲染抢 UI 线程 ——
      // 沉浸播放掉帧的经典来源。字段照常更新(看门狗/存进度都读它),
      // 控制条一出来下一个 tick 自然刷上。
      if (!_controlsVisible) {
        _position = p;
        return;
      }
      setState(() => _position = p);
    }));
    _subs.add(_player.stream.duration.listen((d) {
      if (!mounted) return;
      setState(() => _duration = d);
    }));
    _subs.add(_player.stream.playing.listen((v) {
      if (!mounted) return;
      setState(() => _playing = v);
    }));
    _subs.add(_player.stream.buffering.listen(_onBuffering));
    _subs.add(_player.stream.tracks.listen((t) {
      if (!mounted) return;
      setState(() => _tracks = t);
    }));
    _subs.add(_player.stream.error.listen((e) {
      if (!mounted || e.isEmpty) return;
      setState(() => _error = e);
      // 起播阶段就报错 → 先逐档换请求头重试,不行再自动换源(见 _handlePlayError);
      // 播到一半的报错不自动切,错误页上的「换个源」按钮还在,由人决定
      unawaited(_handlePlayError());
    }));
    _subs.add(_player.stream.completed.listen((done) {
      if (done) _onCompleted();
    }));
  }

  /// [forceStart] 是给换源用的显式起播位：新 upsert 的条目快照进度是 0，
  /// 只靠 resume 分支永远不会续播；显式位置直接进 mpv 的 start 属性
  /// （demuxer 级快速起播，不是「从头播再 seek」）。
  Future<void> _open(int i,
      {bool resume = true, Duration? forceStart, bool resetProfile = true}) async {
    if (i < 0 || i >= _items.length) return;
    final item = _items[i];

    setState(() {
      _index = i;
      _error = null;
      _position = Duration.zero;
      _duration = Duration.zero;
      _favOverride = null;
      // 切集 / 换源 / 重试 / 自动连播都走 _open：回到该集「原始地址」重新从
      // 主播放列表起播（ffmpeg 自己挑档），手动切过的档位状态在这里统一作废。
      _activeQualityUrl = null;
      _activeQualityLabel = null;
      // 请求头档位：正常路径每次起播都从 0 档重来；
      // 只有「换头重试」(_handlePlayError) 传 resetProfile:false 保留已升档的值。
      if (resetProfile) _headerProfile = 0;
      // 新的一集:片尾自动跳的守卫撤掉、下一集预热位撤掉
      _outroFiredFor = null;
      _warmedNext = false;
      _warmProxy?.stop();
      _warmProxy = null;
    });

    Duration? start = forceStart;
    if (start == null && resume && item.hasProgress && !item.isFinished) {
      final p = Duration(milliseconds: item.progressMs);
      final d = Duration(milliseconds: item.durationMs);
      final tail = Duration(seconds: _resumeThresholdSec);
      if (p > const Duration(seconds: 15) && (d - p) > tail) start = p;
    }

    // 跳过片头:从 0 开始的起播(新的一集 / 重看)直接从第 N 秒进。
    // 续播位置本来就在片头之后的不受影响(start 已非空);
    // 单文件(电影)不跳 —— 片头语义只在剧集列表里有。
    if (start == null && _introSkipSec > 0 && _items.length > 1) {
      start = Duration(seconds: _introSkipSec);
    }

    // 请求头按档位随 Media 传入(不用全局 mpv 属性):不同 CDN 脾气相反 ——
    // 有的见 libmpv UA 就 403,有的见浏览器 UA 就给 HTML 引导页。
    final headers = _playHeadersFor(item);

    // 边看边缓存:HLS 走本地代理 —— 分片先落盘再喂给 mpv,断网也能
    // 播已缓存的部分,后台顺手把整集提前拉完。非 HLS/关了开关/代理
    // 起不来,一律回落直连,绝不因缓存挡播放。
    final playUrl = await _proxyUrlFor(item.mediaUrl, headers);

    try {
      await _player.open(
        Media(playUrl, start: start, httpHeaders: headers),
        play: true,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _error = '无法打开：$e');
        // open 直接抛错(地址非法等)同样先试换头,再走换源兜底
        unawaited(_handlePlayError());
      }
      return;
    }

    if (!_subsEnabled) {
      // mpv 起播默认自动挑字幕轨;全局开关关闭时每次 open 后压掉。
      // 不靠 mpv 的 sid 选项跨 loadfile 持久 —— media_kit 的 stop/open
      // 链路对选项保留没有承诺,每集补一刀最稳。
      await _player.setSubtitleTrack(SubtitleTrack.no());
    }

    // 重开流后 mpv 会把 sub-delay 重置,按记住的值重放
    if (_subDelayMs != 0) unawaited(_applySubDelay());
    // speed 同理是逐文件属性:换集后重放记住的倍速
    if (_rate != 1.0) unawaited(_player.setRate(_rate));
    // AB 循环是逐文件属性:换集清空,别把上一集的循环段带过来
    unawaited(_clearAbLoop());

    await _repo.markPlaying(item.id);
    // 记住「这部剧最近用的源」:选集并集的默认线路 / 换源候选排序都认它
    final sid = item.sourceId;
    if (sid != null) {
      unawaited(_state.noteSeriesSource(normalizeSeriesKey(item.title), sid));
    }
    _restartSaveTimer();
    _scheduleHide();
  }

  /// 当前生效的播放请求头(条目自带头 + 当前档位头)。切清晰度重开流时复用它。
  Map<String, String>? _playHeaders;

  /// 请求头档位(按「起播命中率」从高到低排):
  /// 0 = 什么都不加(仅条目自带头,mpv 原始行为)—— 2026-12-15 14:00 的包
  ///     全靠这组播起了所有视频(用户次日再次确认「都能播」):绝大多数 CDN
  ///     对「无伪装的 mpv」最宽容,这是回归后的基准档;
  /// 1 = 浏览器 UA —— 治「见 libmpv UA 就 403」的 CDN(2026-12-15 15:46
  ///     加全局 UA 伪装想解决的那批 403);
  /// 2 = 浏览器 UA + 源站 Referer —— 治「UA、Referer 两道关都查」的 CDN。
  /// (浏览器 UA 起手曾造成 Failed to recognize file format 回归:防盗链常见
  /// 配置是 Referer 空放行、非空不在白名单就给 HTML 引导页,mpv 拿到网页
  /// 自然认不出格式。2026-12-15 的回归就是全局 UA/Referer 惹的。)
  /// 起播失败时由 [_handlePlayError] 逐档升级重试,三档覆盖三种 CDN 脾气。
  int _headerProfile = 0;

  static const _kBrowserUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  Map<String, String> _playHeadersFor(MediaItem item) {
    final referer = _sourceReferer(item.sourceId);
    final Map<String, String> profile;
    switch (_headerProfile) {
      case 1:
        profile = {'User-Agent': _kBrowserUa};
        break;
      case 2:
        profile = {
          'User-Agent': _kBrowserUa,
          if (referer != null) 'Referer': referer,
        };
        break;
      default:
        profile = const {};
    }
    final merged = <String, String>{...item.httpHeaders, ...profile};
    _playHeaders = merged.isEmpty ? null : merged;
    return _playHeaders ?? const {};
  }

  /// 条目所属源站的 origin,用作 Referer 档位。非 API 来源返回 null。
  String? _sourceReferer(String? sourceId) {
    if (sourceId == null) return null;
    for (final s in _apiSources) {
      if (s.id != sourceId) continue;
      try {
        return Uri.parse(s.location).origin;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// 起播报错的统一处理:先逐档降请求头重试(同一条目最多升两档),
  /// 三档都失败再交给 [_maybeAutoFailover] 去别的源找同一集。
  /// 只在「还没播出画面」(position==0)时自动折腾,播到一半的错交给人。
  Future<void> _handlePlayError() async {
    if (_switching || _items.isEmpty) return;
    if (_position != Duration.zero) return;

    if (_headerProfile < 2) {
      _headerProfile++;
      _showFlash('播放失败，换一组请求头重试…');
      // 给 mpv 收尾 + flash 显示的时间;期间用户手动操作了就别插手
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!mounted || _switching || _position != Duration.zero) return;
      await _open(_index, resetProfile: false);
      return;
    }
    await _maybeAutoFailover();
  }

  void _restartSaveTimer() {
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) => _save());
  }

  Future<void> _save() async {
    if (_items.isEmpty) return;
    final id = _current.id;
    final pos = _position.inMilliseconds;
    final d = _duration.inMilliseconds;
    if (d <= 0) return; // 直播流没有进度可存
    await _repo.saveProgress(id, pos, d);
    // 内存副本同步:选集墙的「看过/看到一半」标记读的是 _items,
    // 不同步的话本会话内重开选集墙看不到刚才的观看状态。
    _patchItemInPlace(id, pos, d);
    // 观看时长统计:播放中每 5 秒 +5(不依赖位置,seek 不虚增),
    // 内存攒着,每分钟和退出时落 kv 一次
    if (_playing && !_scrubbing) {
      _watchSecsBuffered += 5;
      if (_watchSecsBuffered >= 60) unawaited(_flushWatchSecs());
    }
  }

  // ------------------------------------------------------------ 观看统计

  /// 本会话攒的观看秒数(每 60 秒落一次盘)。
  int _watchSecsBuffered = 0;
  int? _watchTotalCache;
  int? _watchWeekCache;
  int? _watchWeekIdCache;

  /// kv 键:累计/本周观看秒数 + 本周编号(用 Gate 的周锚点,和门锁同界)。
  static const _kWatchTotal = 'watch_total_secs';
  static const _kWatchWeek = 'watch_week_secs';
  static const _kWatchWeekId = 'watch_week_id';

  Future<void> _flushWatchSecs() async {
    final add = _watchSecsBuffered;
    if (add <= 0) return;
    _watchSecsBuffered = 0;
    try {
      _watchTotalCache ??=
          int.tryParse(await _repo.getSetting(_kWatchTotal) ?? '') ?? 0;
      final weekId = Gate.weekIndex();
      if (_watchWeekIdCache != weekId) {
        // 跨周:本周计数清零重新攒
        _watchWeekIdCache = weekId;
        _watchWeekCache = 0;
      }
      _watchWeekCache ??=
          int.tryParse(await _repo.getSetting(_kWatchWeek) ?? '') ?? 0;
      _watchTotalCache = _watchTotalCache! + add;
      _watchWeekCache = _watchWeekCache! + add;
      await _repo.setSetting(_kWatchTotal, _watchTotalCache.toString());
      await _repo.setSetting(_kWatchWeek, _watchWeekCache.toString());
      await _repo.setSetting(_kWatchWeekId, weekId.toString());
    } catch (_) {
      // 统计失败不影响任何东西
    }
  }

  /// 只改内存里的那一条,不 setState(选集墙下次打开自然拿到新值)。
  void _patchItemInPlace(String id, int progressMs, int durationMs) {
    for (var i = 0; i < _items.length; i++) {
      if (_items[i].id != id) continue;
      final cur = _items[i];
      if (cur.progressMs == progressMs && cur.durationMs == durationMs) return;
      _items[i] = cur.copyWith(progressMs: progressMs, durationMs: durationMs);
      return;
    }
  }

  // ------------------------------------------------------- 本地视频首帧封面

  /// 本地视频首帧封面:起播约 1 秒后用 mpv 的 screenshot-to-file 截一帧,
  /// 落到 thumbs/ 并写回条目 —— 片库卡片 / 继续观看从此有真封面,
  /// 不再是首字色块。网络流不截(源站本来就给海报)。每条只截一次;
  /// 截不了(解码器不支持/命令失败)静默放弃,封面维持兜底。
  String? _thumbTriedId;

  Future<void> _maybeCaptureThumb() async {
    if (_items.isEmpty || _thumbTriedId == _current.id) return;
    final item = _current;
    final url = item.mediaUrl;
    if (url.startsWith('http://') || url.startsWith('https://')) return;
    _thumbTriedId = item.id;
    try {
      final platform = _player.platform;
      if (platform is! NativePlayer) return;
      final dir = Directory(
          p.join((await getApplicationSupportDirectory()).path, 'thumbs'));
      await dir.create(recursive: true);
      final f = File(p.join(dir.path, '${item.id}.jpg'));
      if (await f.exists() && await f.length() > 0) {
        // 已经截过:补一次落库(万一上次写库失败)
        await _repo.setItemPoster(item.id, f.path);
        return;
      }
      await platform.command(['screenshot-to-file', f.path, 'video']);
      if (!mounted) return;
      if (await f.exists() && await f.length() > 0) {
        await _repo.setItemPoster(item.id, f.path);
      }
    } catch (_) {
      // 截不了就算了,不影响播放
    }
  }

  Future<void> _onCompleted() async {
    if (_items.isEmpty) return;
    // 同一集的收尾只做一次:片尾自动跳和自然播完可能前后脚都到,
    // 先到的占住守卫(_open 换集时会清)。
    if (_outroFiredFor == _current.id) return;
    _outroFiredFor = _current.id;
    await _save();
    if (!mounted) return;
    // 存成「进度 == 时长」，不是 0。
    // 存 0 会让 hasProgress 变 false：列表里显示成「未开始」、还会掉进「未看」
    // 筛选里 —— 明明刚看完。存满则 isFinished 为 true，而 _open 的续播逻辑
    // 本来就会跳过 isFinished，所以下次照样从头播，同时列表正确显示「已看完」。
    final d = _duration.inMilliseconds;
    if (d > 0) await _repo.saveProgress(_current.id, d, d);
    if (!mounted) return;
    if (_autoplayNext && _index + 1 < _items.length) {
      _showFlash('下一集');
      await _open(_index + 1, resume: false);
    } else {
      setState(() => _controlsVisible = true);
    }
  }

  Future<void> _jumpTo(int i) async {
    if (i == _index) return;
    await _save();
    if (!mounted) return;
    await _open(i, resume: true);
  }

  void _togglePlay() {
    _player.playOrPause();
    _scheduleHide();
  }

  // ------------------------------------------------------------ AB 循环

  /// A/B 循环复读(学外语/学舞/反复看某一段):设 A 点、B 点,mpv 在
  /// 两点间循环;换集自动清空。位置存字段是为了按钮态显示。
  Duration? _abLoopA;
  Duration? _abLoopB;

  Future<void> _setAbLoop(String which) async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      if (which == 'A') {
        _abLoopA = _position;
        await platform.setProperty('ab-loop-a', _position.inSeconds.toString());
        _showFlash('A 点:${formatDuration(_position)}(再点 B 开始循环)');
      } else if (which == 'B') {
        final a = _abLoopA;
        if (a == null) {
          _showFlash('先设 A 点,再设 B 点');
          return;
        }
        if (_position <= a) {
          _showFlash('B 点要晚于 A 点');
          return;
        }
        _abLoopB = _position;
        await platform.setProperty('ab-loop-b', _position.inSeconds.toString());
        _showFlash('AB 循环:${formatDuration(a)} → ${formatDuration(_position)}');
      } else {
        await _clearAbLoop();
        _showFlash('AB 循环已清除');
      }
    } catch (_) {
      // 该 mpv 构建没有这些属性:静默
    }
    if (mounted) setState(() {});
  }

  Future<void> _clearAbLoop() async {
    _abLoopA = null;
    _abLoopB = null;
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('ab-loop-a', 'no');
      await platform.setProperty('ab-loop-b', 'no');
    } catch (_) {}
  }

  Future<void> _seekBy(Duration delta) async {
    // 时长未知不能一刀切当直播禁掉 seek：不少点播流（普通 m3u8 播放列表、
    // 元数据不全的 HLS）要播一阵才报出 duration，之前一律直接 return，
    // 表现就是「快进点了没啥用」。没有时长就基于当前位置相对跳；
    // 真是直播流，mpv 也只会在缓存范围内移动，无副作用。
    final hasDuration = _duration > Duration.zero;
    if (!hasDuration && _position == Duration.zero) return; // 还没起播，没得跳

    // Duration 没有 clamp —— 那是 num 上的方法。手动夹一下。
    var target = _position + delta;
    if (target < Duration.zero) target = Duration.zero;
    // 上限只在 duration 可信时夹：有的流报出的 duration 比实际播放位置还小，
    // 夹过去等于往回跳到片头 —— 「快进反而从头播」就是这么来的。
    if (hasDuration && _duration >= _position && target > _duration) {
      target = _duration;
    }
    await _player.seek(target);
    if (!mounted) return;
    setState(() => _position = target);
    _showFlash(delta.isNegative ? '-${delta.inSeconds.abs()}s' : '+${delta.inSeconds}s');
    _scheduleHide();
  }

  void _showFlash(String text) {
    if (!mounted) return;
    _flashTimer?.cancel();
    setState(() => _flash = text);
    _flashTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _flash = null);
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) {
      _scheduleHide();
    } else {
      _hideTimer?.cancel();
    }
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _playing && !_scrubbing) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  @override
  void dispose() {
    // 退出前把进度写回去。dispose 不能 await，但 sqflite 的写操作已经入队，
    // 加上播放中每 5 秒存一次，最多丢 5 秒。
    unawaited(_save());
    unawaited(_flushWatchSecs()); // 不足一分钟的尾数也记上
    _saveTimer?.cancel();
    _hideTimer?.cancel();
    _flashTimer?.cancel();
    _stallTimer?.cancel();
    _proxy?.stop();
    _warmProxy?.stop();
    for (final s in _subs) {
      s.cancel();
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    // 恢复 main.dart 设的竖屏锁定，别把方向放开的状态泄漏回列表页
    SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
    _player.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final items = _items;

    // 正常流程不会走到这里（openPlayer 只在非空列表上调用），但 _current 会
    // 直接下标越界，兜一层比崩溃强。
    if (items.isEmpty) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: TextButton.icon(
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.arrow_back, color: Colors.white70),
            label: const Text('没有可播放的条目', style: TextStyle(color: Colors.white70)),
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        autofocus: true,
        onKeyEvent: (_, e) {
          if (e is! KeyDownEvent) return KeyEventResult.ignored;
          switch (e.logicalKey) {
            case LogicalKeyboardKey.space:
            case LogicalKeyboardKey.keyK:
              _togglePlay();
              return KeyEventResult.handled;
            case LogicalKeyboardKey.arrowLeft:
              _seekBy(const Duration(seconds: -10));
              return KeyEventResult.handled;
            case LogicalKeyboardKey.arrowRight:
              _seekBy(const Duration(seconds: 10));
              return KeyEventResult.handled;
            case LogicalKeyboardKey.arrowUp:
              _setVolume((_volume + 5).clamp(0, 100));
              return KeyEventResult.handled;
            case LogicalKeyboardKey.arrowDown:
              _setVolume((_volume - 5).clamp(0, 100));
              return KeyEventResult.handled;
            case LogicalKeyboardKey.escape:
              Navigator.of(context).maybePop();
              return KeyEventResult.handled;
            default:
              return KeyEventResult.ignored;
          }
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            Video(
              controller: _controller,
              controls: NoVideoControls,
              fit: BoxFit.contain,
            ),

            // 手势层：放在控制条下面，保证按钮优先吃到点击。
            Positioned.fill(child: _gestureLayer()),

            if (_buffering && _error == null)
              const Center(
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70),
                ),
              ),

            if (_flash != null)
              Center(
                child: AnimatedOpacity(
                  opacity: 1,
                  duration: const Duration(milliseconds: 120),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(_flash!,
                        style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),

            // 换源/切清晰度进行中：盖一层半透明转圈，顺便挡住手势防重复触发。
            // 文案抽成 _switchingLabel —— 两条路径共用这层遮罩
            if (_switching)
              Container(
                color: Colors.black54,
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 34,
                      height: 34,
                      child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70),
                    ),
                    const SizedBox(height: 12),
                    Text(_switchingLabel ?? '',
                        style: const TextStyle(color: Colors.white70, fontSize: 13)),
                  ],
                ),
              ),

            _topBar(items),
            _centerControls(items),
            _bottomBar(items),

            if (_error != null) _errorOverlay(),
          ],
        ),
      ),
    );
  }

  Widget _gestureLayer() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleControls,
      onDoubleTapDown: (d) => _doubleTapAt = d.localPosition,
      onDoubleTap: () {
        final w = MediaQuery.of(context).size.width;
        final x = _doubleTapAt?.dx ?? w / 2;
        if (x < w * 0.33) {
          _seekBy(const Duration(seconds: -10));
        } else if (x > w * 0.67) {
          _seekBy(const Duration(seconds: 10));
        } else {
          _togglePlay();
        }
      },
      // 长按临时 2×:按住快看、松开回原速 —— 手机追剧最顺手的快进方式。
      // 松开恢复 _rate(用户自选的倍速),而不是硬回 1×。
      onLongPressStart: (_) {
        if (_items.isEmpty) return;
        setState(() => _speedHold = true);
        _player.setRate(2.0);
      },
      onLongPressEnd: (_) {
        if (!_speedHold) return;
        setState(() => _speedHold = false);
        _player.setRate(_rate);
      },
      onLongPressCancel: () {
        if (!_speedHold) return;
        setState(() => _speedHold = false);
        _player.setRate(_rate);
      },
      onVerticalDragUpdate: (d) {
        // 右半屏调音量，左半屏留给系统亮度（App 层改不了，就不抢这个手势了）
        final w = MediaQuery.of(context).size.width;
        if ((d.globalPosition.dx) > w / 2) {
          _setVolume((_volume - d.delta.dy * 0.4).clamp(0.0, 100.0));
        }
      },
    );
  }

  void _setVolume(double v) {
    setState(() => _volume = v);
    _player.setVolume(v);
    // 拖动时持续刷新音量值,松手 0.7 秒后消失 —— 沉浸模式下
    // 右半屏调音量也得看得见调到了哪
    _showFlash('音量 ${v.round()}');
  }

  /// 卡顿看门狗:播到一半开始转圈超过 12 秒且位置纹丝不动 → 弹一条
  /// 可点的「换源」提示条。不自动切 —— 播到一半的错交给人是既有红线,
  /// 但把按钮送到手指边,省得去顶栏找。
  /// (起播阶段的卡有 _handlePlayError 的换头/换源兜底,不归这里管。)
  Timer? _stallTimer;
  Duration _stallPosAtStart = Duration.zero;

  void _onBuffering(bool v) {
    if (!mounted) return;
    setState(() => _buffering = v);
    if (v && _position > Duration.zero && !_isLive) {
      _stallPosAtStart = _position;
      _stallTimer?.cancel();
      _stallTimer = Timer(const Duration(seconds: 12), () {
        if (!mounted || _switching || !_buffering) return;
        if (_position != _stallPosAtStart) return; // 又动起来了
        _showStallHint();
      });
    } else {
      _stallTimer?.cancel();
      _stallTimer = null;
    }
  }

  void _showStallHint() {
    // 播放走本地代理且上游正在失败 = 大概率「缓存播到头了」:
    // 断网时换源也没用,给对的提示而不是误导性的「换源」按钮
    final proxy = _proxy;
    if (proxy != null && proxy.upstreamFailing) {
      _showFlash('已播到缓存尽头,等网络恢复会自动续播');
      return;
    }
    if (!_canSwitch) {
      _showFlash('画面卡住了:等网络恢复,或退出重进这一集');
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('画面卡住超过 12 秒,换个源继续看这一集?'),
      duration: const Duration(seconds: 10),
      action: SnackBarAction(label: '换源', onPressed: _switchSource),
    ));
  }

  String _subDelayMsLabel() {
    final v = _subDelayMs / 1000;
    return '${v >= 0 ? '+' : ''}${v.toStringAsFixed(1)}s';
  }

  /// 字幕延迟微调:字幕快了点「延后」,慢了点「提前」。
  /// mpv 的 sub-delay 单位是秒;正=延后,负=提前。
  Future<void> _bumpSubDelay(int deltaMs) async {
    _subDelayMs += deltaMs;
    await _applySubDelay();
    if (!mounted) return;
    _showFlash(_subDelayMs == 0 ? '字幕延迟已重置' : '字幕延迟 ${_subDelayMsLabel()}');
  }

  Future<void> _applySubDelay() async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('sub-delay', (_subDelayMs / 1000).toString());
    } catch (_) {
      // 个别版本属性名不存在:静默,字幕照播,只是延迟调不动
    }
  }

  /// 字幕编码探测:严格 UTF-8 解不出来的(assrt 的 GBK 老文件是重灾区)
  /// 喂给 mpv 的 sub-codepage=gbk(mpv 自带转换);正常的恢复 auto。
  /// 每次挂字幕前都设,互不串扰。
  Future<void> _applySubtitleCodepage(String path) async {
    var gbk = false;
    try {
      final bytes = await File(path).readAsBytes();
      try {
        utf8.decode(bytes); // 严格模式:非法 UTF-8 序列会抛
      } on FormatException {
        gbk = true;
      }
    } catch (_) {
      return; // 读不了文件就算了,mpv 自己按 auto 探测
    }
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('sub-codepage', gbk ? 'gbk' : 'auto');
    } catch (_) {
      // 该 mpv 构建没有此属性:维持默认自动探测
    }
  }

  /// 从本地文件挂字幕(.srt/.ass/.ssa):和在线字幕同一条
  /// setSubtitleTrack(uri) 路径,挂上后仍可用「字幕轨」菜单切回内嵌轨。
  Future<void> _pickSubtitleFile() async {
    final r = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['srt', 'ass', 'ssa'],
    );
    final p = r?.files.single.path;
    if (p == null || !mounted) return;
    await _applySubtitleCodepage(p);
    try {
      await _player.setSubtitleTrack(SubtitleTrack.uri(p));
    } catch (_) {
      if (mounted) _showFlash('字幕加载失败');
      return;
    }
    // 手动挂字幕 = 想开字幕:同步全局开关,和在线字幕的口径一致
    if (!_subsEnabled) {
      if (mounted) setState(() => _subsEnabled = true);
      unawaited(_repo.setBool('subtitles_enabled', true));
    }
    if (mounted) _showFlash('已挂载本地字幕');
  }

  /// 全局字幕开关：立即生效并持久化（kv 'subtitles_enabled'），
  /// 之后的切集 / 自动连播 / 换源 / 切清晰度全部跟随（_open 里每次起播
  /// 会按这个开关压字幕轨）。
  Future<void> _toggleSubtitles() async {
    final v = !_subsEnabled;
    setState(() => _subsEnabled = v);
    unawaited(_repo.setBool('subtitles_enabled', v));
    await _player.setSubtitleTrack(v ? SubtitleTrack.auto() : SubtitleTrack.no());
    if (!mounted) return;
    _showFlash(v ? '字幕已开启' : '字幕已关闭');
  }

  /// 在线字幕入口。结构上刻意拆成两段：弹层（[_OnlineSubtitleSheet]）只负责
  /// 「搜索 + 选择」，pop 把选中的 [SubtitleResult] 传回来；下载 + 挂载字幕轨
  /// 全在主 State 里做 —— pop 之后弹层已经 dispose，不能再碰它的 context。
  ///
  /// 下载期间不盖全屏 _switching 遮罩：用户刚做完主动选择，flash 提示足够，
  /// 盖遮罩反而挡住视频让人以为卡了。
  Future<void> _onlineSubtitles() async {
    if (_items.isEmpty) return;
    final picked = await showModalBottomSheet<SubtitleResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kElevatedSurfaceColor,
      builder: (ctx) => _OnlineSubtitleSheet(
        repo: _repo,
        initialQuery: parseEpisode(_current.title)?.seriesName ?? _current.title,
      ),
    );
    if (picked == null || !mounted) return;

    _showFlash('正在下载字幕…');
    final token = (await _repo.getSetting('assrt_token') ?? '').trim();
    final path = await SubtitleRepo.download(picked, assrtToken: token);
    if (!mounted) return;
    if (path == null) {
      _showFlash('字幕下载失败');
      return;
    }

    // assrt 下来的老文件常是 GBK:先按内容设好 mpv 的 sub-codepage 再挂
    await _applySubtitleCodepage(path);

    try {
      // setSubtitleTrack(uri) 会把本地文件挂成「当前字幕轨」，与既有字幕轨
      // 菜单完全兼容：之后用户仍可用「字幕轨」切回内嵌轨或关闭
      await _player.setSubtitleTrack(SubtitleTrack.uri(path));
    } catch (_) {
      if (!mounted) return;
      _showFlash('字幕加载失败');
      return;
    }

    // 手动挂了在线字幕 = 想开字幕：同步全局开关并持久化，与 _pickTrack 里
    // 挑字幕轨的行为一致 —— 否则顶栏菜单显示「字幕：关」而画面里明明有字幕
    if (!_subsEnabled) {
      if (mounted) setState(() => _subsEnabled = true);
      unawaited(_repo.setBool('subtitles_enabled', true));
    }
    _showFlash('字幕已加载');
  }

  Widget _chrome({required Alignment align, required List<Color> colors, required Widget child}) {
    return AnimatedOpacity(
      opacity: _controlsVisible ? 1 : 0,
      duration: const Duration(milliseconds: 180),
      child: IgnorePointer(
        ignoring: !_controlsVisible,
        child: Align(
          alignment: align,
          child: DecoratedBox(
            decoration: BoxDecoration(
              // colors[0] 永远在上：顶部条传 [黑, 透明]，底部条传 [透明, 黑]。
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: colors,
              ),
            ),
            child: SafeArea(
              top: align == Alignment.topCenter,
              bottom: align == Alignment.bottomCenter,
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  Widget _topBar(List<MediaItem> items) {
    return _chrome(
      align: Alignment.topCenter,
      colors: const [Colors.black87, Colors.transparent],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Row(
          children: [
            IconButton(
              onPressed: () => Navigator.of(context).maybePop(),
              icon: const Icon(Icons.arrow_back, color: Colors.white),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _current.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  if (items.length > 1)
                    Text(
                      _sourceSuffix(items.length),
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                ],
              ),
            ),
            _iconButton(Icons.speed, () => _pickRate(), tooltip: '倍速 $_rate×'),
            PopupMenuButton<String>(
              tooltip: '轨道',
              color: const Color(0xFF1B1B22),
              icon: const Icon(Icons.subtitles_outlined, color: Colors.white),
              onSelected: (v) {
                // 不能写 `return _pickTrack(...)` —— onSelected 是 void 回调，
                // 从 void 闭包里 return 一个 Future<void> 是编译错误。
                if (v == 'toggle') {
                  _toggleSubtitles();
                } else if (v == 'sub') {
                  _pickTrack(isSubtitle: true);
                } else if (v == 'aud') {
                  _pickTrack(isSubtitle: false);
                } else if (v == 'online') {
                  _onlineSubtitles();
                } else if (v == 'file') {
                  _pickSubtitleFile();
                } else if (v == 'delay-') {
                  _bumpSubDelay(-500);
                } else if (v == 'delay+') {
                  _bumpSubDelay(500);
                } else if (v == 'delay0') {
                  _bumpSubDelay(-_subDelayMs);
                }
              },
              itemBuilder: (_) => [
                // 全局字幕开关放最上面：一键开/关是最高频操作，选轨是精细操作。
                // 非 const：文案跟着 _subsEnabled 变。
                PopupMenuItem(
                  value: 'toggle',
                  child: Text(
                    _subsEnabled ? '字幕：开（点击关闭）' : '字幕：关（点击打开）',
                    style: TextStyle(
                        color: _subsEnabled ? Colors.white : Colors.white38),
                  ),
                ),
                const PopupMenuItem(
                    value: 'sub', child: Text('字幕轨', style: TextStyle(color: Colors.white))),
                const PopupMenuItem(
                    value: 'aud', child: Text('音轨', style: TextStyle(color: Colors.white))),
                // 在线字幕是「搜索并挂载外挂字幕」的入口，频率低于切内嵌轨，排最后
                const PopupMenuItem(
                    value: 'online',
                    child: Text('在线字幕…', style: TextStyle(color: Colors.white))),
                const PopupMenuItem(
                    value: 'file',
                    child: Text('从文件挂字幕…', style: TextStyle(color: Colors.white))),
                // 字幕不同步是高频小痛点:±0.5s 微调,当前值跟在文案里
                PopupMenuItem(
                  value: 'delay-',
                  child: Text(
                      '字幕提前 0.5 秒${_subDelayMs != 0 ? '(当前 ${_subDelayMsLabel()})' : ''}',
                      style: const TextStyle(color: Colors.white)),
                ),
                PopupMenuItem(
                  value: 'delay+',
                  child: Text(
                      '字幕延后 0.5 秒${_subDelayMs != 0 ? '(当前 ${_subDelayMsLabel()})' : ''}',
                      style: const TextStyle(color: Colors.white)),
                ),
                if (_subDelayMs != 0)
                  const PopupMenuItem(
                      value: 'delay0',
                      child: Text('重置字幕延迟', style: TextStyle(color: Colors.white38))),
              ],
            ),
            // 清晰度：先探测当前流，多档 HLS 才弹选择。顶栏在 Stack 里排在
            // _switching 遮罩之上（遮罩挡不住它），所以这里必须显式禁用。
            IconButton(
              tooltip: _activeQualityLabel ?? '清晰度',
              onPressed: _switching ? null : _pickQuality,
              icon: const Icon(Icons.high_quality_outlined, color: Colors.white),
            ),
            IconButton(
              tooltip: _canSwitch ? '换源' : '没有其他 API 源可切换',
              onPressed: _canSwitch && !_switching ? _switchSource : null,
              icon: Icon(Icons.swap_horiz, color: _canSwitch ? Colors.white : Colors.white24),
            ),
            IconButton(
              tooltip: '选集',
              onPressed: items.length > 1 ? _showPlaylist : null,
              icon: Icon(Icons.playlist_play,
                  color: items.length > 1 ? Colors.white : Colors.white24),
            ),
          ],
        ),
      ),
    );
  }

  Widget _iconButton(IconData icon, VoidCallback onTap, {String? tooltip}) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onTap,
      icon: Icon(icon, color: Colors.white),
    );
  }

  /// AB 循环的 A/B/清除 按钮字母版(激活态亮绿)。
  Widget _abLoopButton(String label) {
    final active = label == 'A'
        ? _abLoopA != null
        : label == 'B'
            ? _abLoopB != null
            : false;
    return IconButton(
      tooltip: label == '×' ? '清除 AB 循环' : '设 $label 循环点',
      iconSize: 20,
      visualDensity: VisualDensity.compact,
      onPressed: () => unawaited(_setAbLoop(label)),
      icon: Text(
        label,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w700,
          color: active ? const Color(0xFF00CC36) : Colors.white70,
        ),
      ),
    );
  }

  Widget _centerControls(List<MediaItem> items) {
    return AnimatedOpacity(
      opacity: _controlsVisible ? 1 : 0,
      duration: const Duration(milliseconds: 180),
      child: IgnorePointer(
        ignoring: !_controlsVisible,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (items.length > 1)
                IconButton(
                  iconSize: 34,
                  color: Colors.white,
                  onPressed: _index > 0 ? () => _jumpTo(_index - 1) : null,
                  icon: const Icon(Icons.skip_previous_rounded),
                ),
              const SizedBox(width: 12),
              GestureDetector(
                onTap: _togglePlay,
                child: Container(
                  width: 66,
                  height: 66,
                  decoration: const BoxDecoration(color: Colors.black38, shape: BoxShape.circle),
                  child: Icon(
                    _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 40,
                    color: Colors.white,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              if (items.length > 1)
                IconButton(
                  iconSize: 34,
                  color: Colors.white,
                  onPressed: _index < items.length - 1 ? () => _jumpTo(_index + 1) : null,
                  icon: const Icon(Icons.skip_next_rounded),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bottomBar(List<MediaItem> items) {
    final maxMs = _duration.inMilliseconds.toDouble();
    final valueMs = (_scrubbing ? _scrubValue : _position.inMilliseconds.toDouble())
        .clamp(0.0, maxMs > 0 ? maxMs : 1.0);

    return _chrome(
      align: Alignment.bottomCenter,
      colors: const [Colors.transparent, Colors.black87],
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_isLive)
              const Row(
                children: [
                  Icon(Icons.fiber_manual_record, color: Color(0xFFFF5C5C), size: 12),
                  SizedBox(width: 6),
                  Text('直播 / 时长未知', style: TextStyle(color: Colors.white54, fontSize: 12)),
                ],
              )
            else
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 2.5,
                  activeTrackColor: const Color(0xFF00CC36),
                  inactiveTrackColor: Colors.white24,
                  thumbColor: Colors.white,
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                ),
                child: Slider(
                  value: valueMs,
                  max: maxMs > 0 ? maxMs : 1.0,
                  onChangeStart: (v) {
                    _hideTimer?.cancel();
                    setState(() {
                      _scrubbing = true;
                      _scrubValue = v;
                    });
                  },
                  onChanged: (v) => setState(() => _scrubValue = v),
                  onChangeEnd: (v) async {
                    final target = Duration(milliseconds: v.toInt());
                    setState(() => _scrubbing = false);
                    await _player.seek(target);
                    _scheduleHide();
                  },
                ),
              ),
            Row(
              children: [
                Text(
                  _isLive ? '--:--' : formatDuration(_scrubbing ? Duration(milliseconds: _scrubValue.toInt()) : _position),
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const Text(' / ', style: TextStyle(color: Colors.white38, fontSize: 12)),
                Text(
                  _isLive ? '直播' : formatDuration(_duration),
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '音量',
                  iconSize: 20,
                  onPressed: () => _setVolume(_volume > 0 ? 0 : 100),
                  icon: Icon(
                    _volume <= 0
                        ? Icons.volume_off
                        : _volume < 50
                            ? Icons.volume_down
                            : Icons.volume_up,
                    color: Colors.white,
                  ),
                ),
                IconButton(
                  tooltip: _isFav ? '取消收藏(整部剧)' : '收藏(整部剧)',
                  iconSize: 20,
                  onPressed: () async {
                    final wasFav = _isFav;
                    // 用 setFavorite 写目标值，不能用 toggleFavorite ——
                    // 后者基于传入 item 的 favorite 取反，而 _current 是快照，
                    // 第二次点击会拿旧值再取反，导致永远取消不掉收藏。
                    // setFavorite 现在挂剧:同剧名键的所有条目一起置位/清除。
                    await LibraryState.of(context, listen: false)
                        .setFavorite(_current.id, !wasFav);
                    if (!mounted) return;
                    setState(() => _favOverride = !wasFav);
                    _showFlash(wasFav ? '已取消收藏(整部剧)' : '已收藏(整部剧)');
                  },
                  icon: Icon(
                    _isFav ? Icons.favorite : Icons.favorite_border,
                    color: _isFav ? const Color(0xFFFF5C7A) : Colors.white,
                  ),
                ),
                _abLoopButton('A'),
                _abLoopButton('B'),
                if (_abLoopA != null || _abLoopB != null) _abLoopButton('×'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorOverlay() {
    return Container(
      color: Colors.black87,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, color: Color(0xFFFF6B6B), size: 44),
          const SizedBox(height: 14),
          const Text('播放失败', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Text(
            _error!,
            textAlign: TextAlign.center,
            maxLines: 6,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white54, fontSize: 12, height: 1.5),
          ),
          const SizedBox(height: 8),
          SelectableText(
            _current.mediaUrl,
            style: const TextStyle(color: Colors.white30, fontSize: 11),
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 10,
            children: [
              OutlinedButton.icon(
                onPressed: () => _open(_index, resume: false),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
              if (_canSwitch)
                OutlinedButton.icon(
                  onPressed: _switching ? null : _switchSource,
                  icon: const Icon(Icons.swap_horiz, size: 18),
                  label: const Text('换个源'),
                ),
              FilledButton.icon(
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.close, size: 18),
                label: const Text('返回'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ pickers

  /// media_kit 会在轨道列表头部塞 `auto` / `no` 两个伪轨道，
  /// 直接渲染出来会出现两个没意义的选项，这里过滤掉。
  ///
  /// 参数是 `List<dynamic>` 而不是泛型 `<T extends Track>`：当前 media_kit 里
  /// `SubtitleTrack` / `AudioTrack` 并不是公开 `Track` 类的子类型（列表元素实际是
  /// 一个私有的 `_Track`），写 `T extends Track` 会推断失败直接编译不过。
  List<dynamic> _realTracks(List<dynamic> all) => all.where((t) {
        final id = _trackId(t);
        return id != null && id != 'auto' && id != 'no';
      }).toList();

  // 下面三个访问器全部包 try：`id` 在 SubtitleTrack / AudioTrack 上确定存在，
  // 但 `title` / `language` 在不同版本里不一定有。取不到就退化成「轨道 N」，
  // 不该让整个选择菜单崩掉。
  static String? _trackId(dynamic t) {
    try {
      return t.id as String?;
    } catch (_) {
      return null;
    }
  }

  static String? _trackTitle(dynamic t) {
    try {
      return t.title as String?;
    } catch (_) {
      return null;
    }
  }

  static String? _trackLanguage(dynamic t) {
    try {
      return t.language as String?;
    } catch (_) {
      return null;
    }
  }

  static String _trackLabel(dynamic t, int i) {
    final title = _trackTitle(t);
    if (title != null && title.isNotEmpty) return title;
    final lang = _trackLanguage(t);
    if (lang != null && lang.isNotEmpty) return lang;
    return '轨道 ${i + 1}';
  }

  Future<void> _pickRate() async {
    const rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];
    // 不用 RadioListTile：它的 groupValue/onChanged 在新版 Flutter 里已废弃，
    // 换成 RadioGroup 才能消警告，这里直接用普通 ListTile 更省事。
    final v = await showModalBottomSheet<double>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('播放速度', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            ),
            for (final r in rates)
              ListTile(
                dense: true,
                title: Text('$r×',
                    style: TextStyle(
                      color: r == _rate ? const Color(0xFF00CC36) : Colors.white,
                      fontWeight: r == _rate ? FontWeight.w600 : FontWeight.normal,
                    )),
                trailing: r == _rate ? const Icon(Icons.check, size: 18, color: Color(0xFF00CC36)) : null,
                onTap: () => Navigator.of(ctx).pop(r),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (v == null) return;
    await _player.setRate(v);
    if (!mounted) return;
    setState(() => _rate = v);
    // 倍速记忆:存 kv,下次进播放页直接生效
    unawaited(_repo.setSetting('play_rate', v.toString()));
  }

  Future<void> _pickTrack({required bool isSubtitle}) async {
    final tracks = isSubtitle ? _realTracks(_tracks.subtitle) : _realTracks(_tracks.audio);
    final currentId = isSubtitle
        ? _trackId(_player.state.track.subtitle)
        : _trackId(_player.state.track.audio);

    // 先把每行要显示的东西算出来，免得在 build 里对同一个元素反复跑 try/catch。
    final rows = <_TrackRow>[
      for (var i = 0; i < tracks.length; i++)
        _TrackRow(
          id: _trackId(tracks[i]),
          label: _trackLabel(tracks[i], i),
          language: _trackLanguage(tracks[i]),
          active: _trackId(tracks[i]) != null && _trackId(tracks[i]) == currentId,
        ),
    ];

    final picked = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(14),
              child: Text(isSubtitle ? '字幕' : '音轨',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.tune, color: Colors.white54, size: 18),
              title: Text(isSubtitle ? '关闭字幕' : '自动选择',
                  style: const TextStyle(color: Colors.white70)),
              onTap: () => Navigator.of(ctx).pop(-1),
            ),
            if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('这个源没有内嵌的可选轨道',
                    style: TextStyle(color: Colors.white38, fontSize: 12)),
              ),
            for (var i = 0; i < rows.length; i++)
              ListTile(
                dense: true,
                leading: Icon(
                  rows[i].active ? Icons.radio_button_checked : Icons.radio_button_off,
                  size: 18,
                  color: rows[i].active ? const Color(0xFF00CC36) : Colors.white30,
                ),
                title: Text(
                  rows[i].label,
                  style: TextStyle(
                    color: rows[i].active ? const Color(0xFF00CC36) : Colors.white,
                    fontSize: 14,
                  ),
                ),
                subtitle: (rows[i].language ?? '').isEmpty
                    ? null
                    : Text(rows[i].language!,
                        style: const TextStyle(color: Colors.white38, fontSize: 11)),
                onTap: () => Navigator.of(ctx).pop(i),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );

    if (picked == null || !mounted) return;
    if (picked == -1) {
      if (isSubtitle) {
        await _player.setSubtitleTrack(SubtitleTrack.no());
        // 选轨菜单里「关闭字幕」= 把全局开关也关掉,两处 UI 状态保持一致,
        // 否则菜单显示「字幕:开」而实际没字幕
        if (mounted) setState(() => _subsEnabled = false);
        unawaited(_repo.setBool('subtitles_enabled', false));
      } else {
        await _player.setAudioTrack(AudioTrack.auto());
      }
      return;
    }

    final raw = rows[picked].id;
    final uri = (raw == null || raw.isEmpty) ? (picked + 1).toString() : raw;
    if (isSubtitle) {
      await _player.setSubtitleTrack(SubtitleTrack.uri(uri));
      // 手动挑了字幕轨说明想开字幕,同步全局开关(持久化,下集不用再挑)
      if (!_subsEnabled) {
        if (mounted) setState(() => _subsEnabled = true);
        unawaited(_repo.setBool('subtitles_enabled', true));
      }
    } else {
      await _player.setAudioTrack(AudioTrack.uri(uri));
    }
  }

  /// 选集 chip 的标签：能解析出集数就只显示集数（一屏放更多），
  /// 有季号就带上，否则多季会撞成一堆重复数字；解析不出来就截断标题。
  static String _epLabel(MediaItem it, int i) {
    final info = parseEpisode(it.title);
    final ep = info?.episode;
    if (ep != null) {
      final s = info!.season;
      return s != null ? 'S$s E$ep' : '$ep';
    }
    final t = it.title;
    return t.length > 10 ? '${t.substring(0, 10)}…' : t.isEmpty ? '${i + 1}' : t;
  }

  void _showPlaylist() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.all(14),
                child: Text('选集', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              ),
              // 跳集输入:上百集的剧滚半天太累,输入集数回车直达
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText: '跳到第几集,输数字后按回车',
                          hintStyle: TextStyle(color: Colors.white24, fontSize: 12.5),
                        ),
                        keyboardType: TextInputType.number,
                        onSubmitted: (v) {
                          final n = int.tryParse(v.trim());
                          if (n == null) return;
                          Navigator.of(ctx).pop();
                          _jumpTo((n - 1).clamp(0, _items.length - 1));
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Icon(Icons.format_list_numbered, size: 18, color: Colors.white24),
                  ],
                ),
              ),
              Expanded(
                // 爱奇艺式选集：chip 墙而不是长列表，一屏能扫到十几集。
                // 看过的集带状态标:看完 = 绿勾,看了一半 = 半透明绿点
                //(进度由 _save 每 5 秒同步进 _items,追剧时墙是活的)。
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < _items.length; i++)
                        Builder(builder: (_) {
                          final it = _items[i];
                          final finished = it.isFinished;
                          final partial = !finished && it.hasProgress;
                          return ChoiceChip(
                            selected: i == _index,
                            showCheckmark: false,
                            label: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (finished)
                                  const Icon(Icons.check_circle,
                                      size: 13, color: Color(0xFF86E086))
                                else if (partial)
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: const BoxDecoration(
                                        color: Color(0x6686E086), shape: BoxShape.circle),
                                  ),
                                if (finished || partial) const SizedBox(width: 5),
                                Text(
                                  _epLabel(it, i),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: i == _index
                                        ? Colors.black
                                        : finished
                                            ? Colors.white38
                                            : Colors.white70,
                                  ),
                                ),
                              ],
                            ),
                            selectedColor: const Color(0xFF00CC36),
                            backgroundColor: kElevatedSurfaceColor,
                            side: BorderSide.none,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            onSelected: (_) {
                              Navigator.of(ctx).pop();
                              _jumpTo(i);
                            },
                          );
                        }),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------ 清晰度

  /// 点「清晰度」按钮的完整流程：探测当前流 -> 弹档位选择 -> 切档。
  ///
  /// 关键不变量（别破坏）：
  /// - 切档不碰 _items/_index、不调 markPlaying —— 进度仍由 _save 每 5 秒
  ///   记在 _current.id 上（_save 逻辑完全不变），切档不算「开始播放新条目」；
  /// - _onCompleted / 上下一集 / 自动连播 / 换源都走 _open()，会回到该集
  ///   原始地址重新从主播放列表起播（ffmpeg 自己挑最高档），这是预期行为；
  /// - 直播（_isLive，时长未知）也允许切档，但 start 必须传 null。
  Future<void> _pickQuality() async {
    if (_switching || _items.isEmpty) return;

    // 探测是一次最多 8s 的网络请求：盖转圈层给反馈，顺便挡手势防重复触发
    setState(() {
      _switching = true;
      _switchingLabel = '正在探测清晰度…';
    });
    // 探测用「当前生效的播放请求头」:能播起来的那组头,探测才探得准
    final pl = await StreamQuality.probe(
        _current.mediaUrl, headers: _playHeaders ?? _current.httpHeaders);
    if (!mounted) return;
    setState(() {
      _switching = false;
      _switchingLabel = null;
    });

    if (pl == null) {
      // probe 把超时 / 非 200 / 没有 #EXTM3U 头统一吞成 null，不抛
      _showFlash('这条流不是 HLS 或探测失败');
      return;
    }
    if (!pl.canSwitchQuality) {
      // isMaster==false（媒体播放列表，单清晰度）或只有一档，没得切
      _showFlash('这条流只有一档清晰度');
      return;
    }

    final picked = await _showQualitySheet(pl);
    if (picked == null || !mounted) return;
    // 弹层已关（pop(v) 就是关闭），这里只管切
    await _switchQuality(picked);
  }

  /// 档位选择弹层。样式对齐 _showPlaylist：SafeArea + kElevatedSurfaceColor
  /// 背景 + 标题行；行 = 大字档位名 + 小字参数，当前档位行尾打勾。
  Future<HlsVariant?> _showQualitySheet(HlsPlaylist pl) {
    // 「当前档位」判定：切过档按 _activeQualityUrl 匹配 url；没切过时播的是
    // 原始主列表地址，ffmpeg 默认挑最高档，所以拿 best 的 url 匹配。
    final activeUrl = _activeQualityUrl ?? pl.best?.url;

    return showModalBottomSheet<HlsVariant>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kElevatedSurfaceColor,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('清晰度',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            ),
            for (final v in pl.variants) _qualityTile(ctx, v, v.url == activeUrl),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// 弹层里的一行档位。小字只算一次，别在 build 里对同一档位重复拼串。
  Widget _qualityTile(BuildContext ctx, HlsVariant v, bool active) {
    final meta = _variantMeta(v);
    return ListTile(
      dense: true,
      title: Text(
        v.qualityLabel,
        style: TextStyle(
          color: active ? const Color(0xFF00CC36) : Colors.white,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: meta.isEmpty
          ? null
          : Text(meta, style: const TextStyle(color: Colors.white38, fontSize: 11)),
      trailing:
          active ? const Icon(Icons.check_circle, size: 20, color: Color(0xFF00CC36)) : null,
      onTap: () => Navigator.of(ctx).pop(v),
    );
  }

  /// 档位小字：'1920x1080 · 带宽 4.5 Mbps'。
  /// 带宽 ~/100000/10 = 截到一位小数的 Mbps（4500000 -> 4.5）；
  /// bandwidth 缺席省略带宽段，纯音频档没有分辨率也省略。
  static String _variantMeta(HlsVariant v) {
    // 先落局部变量再判空：跨库的 public 字段不吃类型提升，
    // 直接 `if (v.width != null)` 之后再插值 v.width 仍是 int?
    final w = v.width;
    final h = v.height;
    final b = v.bandwidth;
    final parts = <String>[
      if (w != null && h != null) '${w}x$h',
      if (b != null) '带宽 ${(b ~/ 100000) / 10} Mbps',
    ];
    return parts.join(' · ');
  }

  /// 执行切档：重开选中档位的地址，位置和播放态手动带过去。
  /// 只是「同一条流换一档」：不动 _items/_index、不碰 markPlaying，
  /// _save 继续把进度记在 _current.id 上。
  Future<void> _switchQuality(HlsVariant v) async {
    // 重开流会把 _position/_duration 冲掉，先存「现场」。isLive 也要此刻
    // 定格：失败的 open 可能把 duration 打回 0，兜底时再读 _isLive 会把
    // 点播误判成直播、丢掉续播位置。
    final pos = _position;
    final wasPlaying = _playing;
    final isLive = _isLive;

    setState(() {
      _switching = true;
      _switchingLabel = '正在探测清晰度…';
    });
    try {
      // 直播没有可续的时间轴，start 传 null；点播用 demuxer 级 start 直接
      // 落在原位置（同 _open 里 Media 的用法，不是「从头播再 seek」）。
      // 档位地址同样走边看边缓存代理(和该档位分片共享磁盘缓存)。
      final vUrl =
          await _proxyUrlFor(v.url, _playHeaders ?? _current.httpHeaders);
      await _player.open(
        Media(vUrl, start: isLive ? null : pos,
            httpHeaders: _playHeaders ?? _current.httpHeaders),
        play: wasPlaying,
      );
      // 重开流后 mpv 会重新自动挑字幕轨，全局开关关着就再压一次
      if (!_subsEnabled) await _player.setSubtitleTrack(SubtitleTrack.no());
      if (!mounted) return;
      setState(() {
        _activeQualityUrl = v.url;
        _activeQualityLabel = v.qualityLabel;
      });
      _showFlash('已切到 ${v.qualityLabel}');
    } catch (_) {
      if (!mounted) return;
      // 切档失败：档位状态作废 —— 下面回到原始地址，档位重新由 ffmpeg 挑
      setState(() {
        _activeQualityUrl = null;
        _activeQualityLabel = null;
      });
      _showFlash('切换清晰度失败');
      // 兜底重开条目原始地址：宁可档位回到默认，也别停在黑屏
      try {
        final backUrl =
            await _proxyUrlFor(_current.mediaUrl, _playHeaders ?? _current.httpHeaders);
        await _player.open(
          Media(backUrl, start: isLive ? null : pos,
              httpHeaders: _playHeaders ?? _current.httpHeaders),
          play: wasPlaying,
        );
        if (!_subsEnabled) await _player.setSubtitleTrack(SubtitleTrack.no());
      } catch (_) {
        // 兜底也失败就不再折腾：mpv 的错误会经 stream.error 走现有 _error 层
      }
    } finally {
      if (mounted) {
        setState(() {
          _switching = false;
          _switchingLabel = null;
        });
      }
    }
  }

  // ------------------------------------------------------------ 换源

  /// 存在「当前条目所属源之外」的 API 源才可切换。当前条目来自
  /// m3u / 本地文件（sourceId 不在 apiSources 里）时也允许 —— 按标题
  /// 去 API 源里找同名影片是合理的。
  bool get _canSwitch {
    if (_apiSources.isEmpty || _items.isEmpty) return false;
    final cur = _current.sourceId;
    return _apiSources.any((s) => s.id != cur);
  }

  /// 顶栏副标题「3 / 12 · 源A」：当前条目属于某个 API 源时带上源名。
  String _sourceSuffix(int n) {
    final base = '${_index + 1} / $n';
    final id = _current.sourceId;
    if (id == null) return base;
    for (final s in _apiSources) {
      if (s.id == id) return '$base · ${s.name}';
    }
    return base;
  }

  /// 到其它 API 源里找同一部剧的同一集：搜索 -> 候选列表 -> 用户挑源 ->
  /// （必要时）补详情 -> 集数对齐 -> 落库 -> 带进度切换。
  // ------------------------------------------------------------ 自动换源

  /// 自动换源已尝试过的源 id(API 源)。会话级记忆:防止在坏源之间来回弹,
  /// 也避免一个源对这部剧全坏时反复撞墙。手动换源不受它限制。
  final Set<String> _autoTriedSources = {};

  /// 已为哪条条目自动换过源(一次),防止同一条目的多个报错事件触发连环切换。
  String? _autoTriedKey;

  /// 本次会话是否已试过「重解析本源」。播放页一次 —— 重解析拿到新地址后,
  /// 新条目如果再失败会自然走「换其它源」的兜底,不会绕回来死循环。
  bool _autoReResolved = false;

  /// 播放失败时的自动兜底,按成本从低到高:
  ///
  /// ① 重解析本源(_handlePlayError 换完请求头之后才到这)—— 大量
  ///    "Failed to recognize file format / 403" 的真实原因是播放地址
  ///    过期(采集站链接常带时效签名),源本身还活着。按剧名回本源搜
  ///    一次拿新地址,拿到就原源重开;单源用户也能受益;
  /// ② 换其它源找同一集(老逻辑)。
  /// 触发条件(全部满足才动):
  /// - 不在切换中、位置还是 0(= 起播就没成功;播到一半的错交给人);
  /// - ②还要求:当前是 API 来源、还有别的源可试、这条条目没自动试过。
  /// 选择策略:排除试过的源,集数匹配置信度高的优先;拿不准集数时绝不瞎猜
  /// (中止自动流程,回到错误页让人手动选),这是沿用 [Aggregator.matchEpisode]
  /// 的既有红线。
  Future<void> _maybeAutoFailover() async {
    if (_switching || _items.isEmpty) return;
    if (_position != Duration.zero) return; // 已经播起来了,不折腾

    // ① 先重解析本源(比换源便宜,而且保住「本源优先」的线路习惯)
    if (!_autoReResolved && _current.sourceId != null) {
      _autoReResolved = true;
      _showFlash('播放失败，尝试重新解析地址…');
      // 给 mpv 一点收尾时间,flash 也得以显示;期间用户手动操作了就不插手
      await Future<void>.delayed(const Duration(milliseconds: 700));
      if (!mounted || _error == null || _switching || _position != Duration.zero) return;
      if (await _reResolveCurrentSource()) return; // 已切到新地址重开
    }

    if (_current.sourceId == null || _apiSources.length <= 1) return;
    final key = _current.id;
    if (_autoTriedKey == key) return;
    _autoTriedKey = key;
    _autoTriedSources.add(_current.sourceId!);

    _showFlash('播放失败，自动尝试其它源…');
    // 给 mpv 一点收尾时间,flash 也得以显示;期间用户手动操作了就不插手
    await Future<void>.delayed(const Duration(milliseconds: 900));
    if (!mounted || _error == null || _switching || _position != Duration.zero) return;

    await _switchSource(auto: true);
  }

  /// 「重解析本源」:播放地址可能只是过期了 —— 按剧名回当前源搜一遍,
  /// 集数对得上的候选走 [_switchTo](集数对齐/进度迁移/重开一条龙)。
  /// 地址没变化、搜不到或集数对不上时返回 false,继续走换其它源的兜底。
  Future<bool> _reResolveCurrentSource() async {
    final sourceId = _current.sourceId;
    if (sourceId == null) return false;
    Source? src;
    for (final s in _apiSources) {
      if (s.id == sourceId) src = s;
    }
    if (src == null) return false;

    // 和换源同一条搜索路径:剥掉「 · 」线路后缀,拿剧名搜
    final info = parseEpisode(_current.title);
    final query = ((info?.seriesName ?? _current.title))
        .replaceAll('·', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (query.isEmpty) return false;

    List<SourceOutcome> outcomes;
    try {
      // 单源搜索,超时比聚合宽一点(它一个人扛全部等待时间)
      outcomes = await Aggregator.searchAll([src], query)
          .timeout(Aggregator.searchTimeout + const Duration(seconds: 3));
    } catch (_) {
      return false;
    }
    if (!mounted) return false;

    final cands = Aggregator.sameSeries(outcomes, _current.title);
    if (cands.isEmpty) return false;

    // 集数对得上的候选里挑置信度最高的;none 一律不碰 —— 重解析也绝不猜集
    SourcedMedia? best;
    PlayMatch? bestMatch;
    for (final c in cands) {
      final m = Aggregator.matchEpisode(
        currentTitle: _current.title,
        currentIndex: _index,
        currentListLen: _items.length,
        candidate: c.media,
      );
      if (m.confidence == MatchConfidence.none) continue;
      // enum 顺序 high(0) > medium(1) > none(2),数值小 = 置信度高
      if (bestMatch == null || m.confidence.index < bestMatch.confidence.index) {
        best = c;
        bestMatch = m;
        if (m.confidence == MatchConfidence.high) break;
      }
    }
    if (best == null || bestMatch == null) return false;

    // 新旧地址必须真的不一样 —— 一样说明不是过期问题,原地重开毫无意义
    if (bestMatch.index < 0 || bestMatch.index >= best.media.plays.length) return false;
    if (best.media.plays[bestMatch.index].url == _current.mediaUrl) return false;

    await _switchTo(best, auto: true);
    return true;
  }

  Future<void> _switchSource({bool auto = false}) async {
    if (_switching || _items.isEmpty) return;
    // 候选先全量筛出来,按健康度排好序再截 maxSwitchSources 个 ——
    // 不排序直接 take 的话,排在配置前面的死源会把名额全吃掉。
    final idx = <String, int>{
      for (var i = 0; i < _apiSources.length; i++) _apiSources[i].id: i,
    };
    double rateOf(Source s) {
      final h = _health[s.id];
      return h == null ? 0.5 : h.okRate; // 没数据 = 未知,排在好坏之间
    }

    final pool = _apiSources
        .where((s) =>
            s.id != _current.sourceId &&
            (!auto || !_autoTriedSources.contains(s.id)))
        .toList()
      ..sort((a, b) {
        // ① 这部剧上次用的源最优先:追剧的人想沿用熟悉的线路
        final remembered = _state.lastSourceForSeries(normalizeSeriesKey(_current.title));
        final ra = remembered != null && a.id == remembered ? 1 : 0;
        final rb = remembered != null && b.id == remembered ? 1 : 0;
        final c0 = rb.compareTo(ra);
        if (c0 != 0) return c0;
        final c = rateOf(b).compareTo(rateOf(a)); // ② 成功率降序
        if (c != 0) return c;
        final ma = _health[a.id]?.avgMs ?? 1 << 30;
        final mb = _health[b.id]?.avgMs ?? 1 << 30;
        final c2 = ma.compareTo(mb); // ③ 平手比平均延迟
        if (c2 != 0) return c2;
        return (idx[a.id] ?? 0).compareTo((idx[b.id] ?? 0)); // ④ 再平手保持配置顺序
      });
    final others = pool.take(Aggregator.maxSwitchSources).toList();
    if (others.isEmpty) {
      if (!auto) _showFlash('没有其他源');
      return;
    }
    final messenger = ScaffoldMessenger.of(context);

    // toPlayerItems 拼的标题带「 · 」分隔符，剧名里可能粘着它，搜之前剥掉
    final info = parseEpisode(_current.title);
    final query = ((info?.seriesName ?? _current.title))
        .replaceAll('·', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (query.isEmpty) return;

    // 先把当前源的进度落盘：切走之后想切回来，还能停在原位置
    await _save();
    if (!mounted) return;

    setState(() { _switching = true; _switchingLabel = '正在其他源查找同一集…'; });
    final outcomes = await Aggregator.searchAll(others, query);
    final cands = Aggregator.sameSeries(outcomes, _current.title);
    if (!mounted) return;
    setState(() { _switching = false; _switchingLabel = null; });

    if (cands.isEmpty) {
      if (auto) {
        _showFlash('其它源没找到同一集，请手动换源');
        return;
      }
      final failed = outcomes.where((o) => !o.ok).length;
      messenger.showSnackBar(SnackBar(
        content: Text(failed == outcomes.length && outcomes.isNotEmpty
            ? '其它源都没响应，暂时换不了'
            : '没在其它源找到「$query」的同一集'),
        duration: const Duration(seconds: 4),
      ));
      return;
    }

    SourcedMedia? picked;
    if (auto) {
      // 自动模式:不弹选择层。排除已试过的源,按「集数匹配置信度」排序
      // (high > medium > none/无plays),拿第一个。confidence 用
      // matchEpisode 现算 —— 换源的核心红线是绝不猜错集。
      final fresh =
          cands.where((c) => !_autoTriedSources.contains(c.source.id)).toList();
      if (fresh.isEmpty) {
        _showFlash('其它源都自动试过了，请手动换源');
        return;
      }
      int score(SourcedMedia c) {
        if (!c.media.hasPlays) return 0;
        final m = Aggregator.matchEpisode(
          currentTitle: _current.title,
          currentIndex: _index,
          currentListLen: _items.length,
          candidate: c.media,
        );
        return m.confidence == MatchConfidence.high
            ? 3
            : (m.confidence == MatchConfidence.medium ? 2 : 1);
      }
      fresh.sort((a, b) => score(b).compareTo(score(a)));
      picked = fresh.first;
      _autoTriedSources.add(picked.source.id);
    } else {
      picked = await _showSourceSheet(cands);
    }
    if (picked == null || !mounted) return;
    await _switchTo(picked, auto: auto);
  }

  Future<SourcedMedia?> _showSourceSheet(List<SourcedMedia> cands) {
    return showModalBottomSheet<SourcedMedia>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.all(14),
                child: Text('选择线路',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              ),
              Expanded(
                child: ListView(
                  children: [
                    for (final c in cands)
                      ListTile(
                        leading:
                            const Icon(Icons.cloud_outlined, color: Colors.white54, size: 20),
                        title: Text(c.source.name,
                            style: const TextStyle(color: Colors.white, fontSize: 14)),
                        subtitle: Text(
                          c.media.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white38, fontSize: 11),
                        ),
                        trailing: c.media.plays.length > 1
                            ? Text('${c.media.plays.length} 集',
                                style: const TextStyle(color: Colors.white38, fontSize: 11))
                            : null,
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
  }

  /// 执行切换：补详情（如需）-> 集数对齐 -> 落库 -> 迁移进度 -> 重新起播。
  /// [auto] = 自动换源路径:拿不准集数时直接放弃(回到错误页),
  /// 不弹选集层 —— 那是人工介入才该出现的 UI。
  Future<void> _switchTo(SourcedMedia sm, {bool auto = false}) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() { _switching = true; _switchingLabel = '正在其他源查找同一集…'; });

    var media = sm.media;
    if (!media.hasPlays) {
      try {
        media = await ApiClient.detail(
          ApiSourceConfig.decode(sm.source.configJson),
          sm.source.location,
          media,
          sourceName: sm.source.name,
        ).timeout(Aggregator.detailTimeout);
      } catch (_) {
        // 详情失败按「没拿到播放地址」统一处理，下面有提示
      }
    }
    if (!mounted) return;

    if (!media.hasPlays) {
      setState(() { _switching = false; _switchingLabel = null; });
      messenger.showSnackBar(const SnackBar(content: Text('这个源没拿到播放地址')));
      return;
    }

    final match = Aggregator.matchEpisode(
      currentTitle: _current.title,
      currentIndex: _index,
      currentListLen: _items.length,
      candidate: media,
    );

    var idx = match.index;
    if (match.confidence == MatchConfidence.none && media.plays.length > 1) {
      if (auto) {
        // 自动模式绝不瞎猜集数:放弃切换,错误页上的手动换源/选集还在
        setState(() { _switching = false; _switchingLabel = null; });
        _showFlash('自动换源对不上集数，请手动换源');
        return;
      }
      // 匹配拿不准 → 绝不自动猜，弹选集让用户自己点
      setState(() { _switching = false; _switchingLabel = null; });
      final picked = await _showPlayPicker(media);
      if (picked == null || !mounted) return;
      idx = picked;
      setState(() { _switching = true; _switchingLabel = '正在其他源查找同一集…'; });
    }

    // 位置优先用「当前播放位置」;起播阶段换源(手动点得早、或起播失败
    // 的自动换源/重解析)播放位置还是 0,回落到 DB 里存的进度 ——
    // 看过的集换源也必须从原进度续,不能一换源就从头播。
    // 看完的(isFinished)除外:那是「想重看」,从头播是本意。
    var pos = _position;
    var dur = _duration;
    if (pos == Duration.zero && _current.hasProgress && !_current.isFinished) {
      pos = Duration(milliseconds: _current.progressMs);
      dur = Duration(milliseconds: _current.durationMs);
    }
    final items = media.toPlayerItems(
      sourceKey: 'api:${sm.source.id}',
      sourceName: sm.source.name,
      sourceId: sm.source.id,
    );
    if (items.isEmpty) {
      if (!mounted) return;
      setState(() { _switching = false; _switchingLabel = null; });
      return;
    }
    idx = idx.clamp(0, items.length - 1);

    await _repo.upsertItems(items);
    // 新条目快照进度是 0，必须把当前位置显式搬过去 ——
    // 这样「继续观看」和下次从这个源打开都能续上。
    final resumePos = (dur > Duration.zero && pos > Duration.zero) ? pos : null;
    if (resumePos != null) {
      await _repo.saveProgress(items[idx].id, pos.inMilliseconds, dur.inMilliseconds);
    }
    if (!mounted) return;

    setState(() {
      _switching = false;
      _switchingLabel = null;
      _items = items;
      _index = idx; // 先夹好，避免 build 在 _open 之前用旧下标越界
      _error = null;
    });
    _showFlash(auto ? '已自动切到 ${sm.source.name}' : '已切到 ${sm.source.name}');
    await _open(idx, resume: false, forceStart: resumePos);
  }

  /// 集数对不上时的手动兜底：把这个源的线路列出来让用户自己点。
  Future<int?> _showPlayPicker(UnifiedMedia media) {
    return showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.6,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Text('「${media.title}」没能自动对上集数，请手动选择',
                    style: const TextStyle(
                        color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14)),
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
                          label: Text(media.plays[i].label,
                              style: const TextStyle(fontSize: 12, color: Colors.white70)),
                          backgroundColor: kElevatedSurfaceColor,
                          side: BorderSide.none,
                          shape:
                              RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          onSelected: (_) => Navigator.of(ctx).pop(i),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 轨道选择菜单里的一行。提前算好，避免在 build 期间反复跑动态成员访问。
class _TrackRow {
  const _TrackRow({
    required this.id,
    required this.label,
    required this.language,
    required this.active,
  });

  final String? id;
  final String label;
  final String? language;
  final bool active;
}

/// 在线字幕搜索弹层：一个小型搜索页（搜索行 + 数据源状态 + 结果列表）。
///
/// 只做「搜索 + 选择」：点结果行 pop(SubtitleResult)，下载和挂载字幕轨由
/// _PlayerScreenState._onlineSubtitles 负责 —— 弹层 pop 后就 dispose 了，
/// 不能再用它的 context 做异步后续。所有 await 之后都查 mounted。
class _OnlineSubtitleSheet extends StatefulWidget {
  const _OnlineSubtitleSheet({required this.repo, required this.initialQuery});

  final Repository repo;

  /// 预填的搜索词（调用方用 parseEpisode 取过剧名）。
  final String initialQuery;

  @override
  State<_OnlineSubtitleSheet> createState() => _OnlineSubtitleSheetState();
}

class _OnlineSubtitleSheetState extends State<_OnlineSubtitleSheet> {
  late final TextEditingController _input =
      TextEditingController(text: widget.initialQuery);

  bool _searching = false;

  /// 是否已经搜过至少一次：区分「还没搜」和「搜了没结果」两种空态文案。
  bool _searched = false;

  /// AI 译名请求在飞：等待中按钮换转圈，防连点发重复请求。
  bool _translating = false;

  List<SubtitleResult> _results = const [];
  String? _error;

  /// assrt token（kv 'assrt_token'）。为空则只搜 OpenSubtitles。
  String _assrtToken = '';

  /// AI 译名的系统提示词：只要英文原名本身。即便如此模型偶尔仍会带
  /// 引号/句号，回来后本地再剥一层（见 [_translate]）。
  static const _kTranslateSystem =
      '你是片名翻译引擎。把用户给的影视片名翻译成最通行的英文原名，只输出英文名本身，不要任何解释、标点或引号。';

  @override
  void initState() {
    super.initState();
    // initState 不能 await：首帧后先读 assrt token 再自动搜一次 ——
    // 顺序不能反，否则首搜赶不上 assrt 源
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bootstrap();
    });
  }

  Future<void> _bootstrap() async {
    final token = (await widget.repo.getSetting('assrt_token') ?? '').trim();
    if (!mounted) return;
    setState(() => _assrtToken = token);
    await _runSearch();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ 搜索 / 翻译

  Future<void> _runSearch() async {
    final q = _input.text.trim();
    if (q.isEmpty || _searching) return;
    setState(() {
      _searching = true;
      _error = null;
    });
    final res = await SubtitleRepo.search(q, assrtToken: _assrtToken);
    if (!mounted) return;
    setState(() {
      _searching = false;
      _searched = true;
      _results = res.items;
      // 有结果时部分源挂了不打扰用户；全空才把错误原因亮出来
      _error = res.items.isEmpty ? res.error : null;
    });
  }

  /// AI 译名：OpenSubtitles 的全文索引建在英文字段上，中文片名几乎搜不到；
  /// 用用户配置的大模型（llm_* kv,空回落 LlmDefaults）
  /// 把当前搜索词翻成英文通行名，填回搜索框并自动重搜。
  Future<void> _translate() async {
    final q = _input.text.trim();
    if (q.isEmpty || _translating || _searching) return;
    setState(() {
      _translating = true;
      _error = null;
    });
    try {
      final cfg = await Future.wait([
        widget.repo.getSetting('llm_endpoint'),
        widget.repo.getSetting('llm_key'),
        widget.repo.getSetting('llm_model'),
        widget.repo.getSetting('llm_protocol'),
      ]);
      if (!mounted) return;
      final endpoint = (cfg[0] ?? '').trim();
      final key = (cfg[1] ?? '').trim();
      final model = (cfg[2] ?? '').trim();

      final reply = await LlmChat.send(
        endpoint: endpoint.isNotEmpty ? endpoint : LlmDefaults.endpoint,
        apiKey: key.isNotEmpty ? key : LlmDefaults.apiKey,
        model: model.isNotEmpty ? model : LlmDefaults.model,
        protocol: LlmMapper.parseProtocol(cfg[3]),
        system: _kTranslateSystem,
        messages: [ChatMessage(role: 'user', content: q)],
        maxTokens: 100, // 片名翻译不需要长文，小上限省时省 token
      );
      if (!mounted) return;

      // 剥掉模型偶尔仍然带上的引号 / 书名号 / 句读
      final name = reply
          .trim()
          .replaceAll(RegExp(r'''^["'“”‘’《》\s]+'''), '')
          .replaceAll(RegExp(r'''["'“”‘’《》\s。.]+$'''), '');
      if (name.isEmpty) {
        setState(() {
          _translating = false;
          _error = 'AI 翻译失败：模型没返回有效内容';
        });
        return;
      }
      _input.text = name;
      setState(() => _translating = false);
      await _runSearch(); // 翻译成功自动用英文名重搜
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _translating = false;
        _error = 'AI 翻译失败：${_briefError(e)}';
      });
    }
  }

  /// 配置 / 清除 assrt token（kv 'assrt_token'）。留空保存即清除。
  Future<void> _configureAssrtToken() async {
    final ctrl = TextEditingController(text: _assrtToken);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('assrt 字幕源'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: const InputDecoration(
                isDense: true,
                hintText: 'API token（留空保存 = 清除）',
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'assrt.net 免费注册即可拿到 token，中文/国产剧字幕覆盖最好；'
              '留空则只用 OpenSubtitles。token 只存本机数据库。',
              style: TextStyle(color: Colors.white38, fontSize: 12, height: 1.5),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('保存')),
        ],
      ),
    );
    final v = ctrl.text.trim();
    ctrl.dispose();
    if (ok != true || !mounted) return;
    setState(() => _assrtToken = v);
    await widget.repo.setSetting('assrt_token', v);
  }

  /// 异常 toString 自带「HttpException: 」这类前缀，用户只需要看人话部分。
  static String _briefError(Object e) {
    var s = e.toString();
    final colon = s.indexOf(': ');
    if (colon > 0 && colon <= 32) s = s.substring(colon + 2);
    return s.length > 80 ? '${s.substring(0, 80)}…' : s;
  }

  // -------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.7,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text('在线字幕',
                  style: TextStyle(
                      color: Colors.white, fontWeight: FontWeight.w600, fontSize: 15)),
            ),
            _searchRow(),
            _sourceRow(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Text(_error!,
                    style: const TextStyle(
                        color: Color(0xFFFF6B6B), fontSize: 11.5, height: 1.4)),
              ),
            Expanded(child: _resultArea()),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _searchRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _input,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _runSearch(),
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: const InputDecoration(
                isDense: true,
                hintText: '片名（英文原名命中率更高）',
                hintStyle: TextStyle(color: Colors.white30, fontSize: 13),
                contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              ),
            ),
          ),
          IconButton(
            tooltip: '搜索',
            onPressed: _searching ? null : _runSearch,
            icon: const Icon(Icons.search, color: Colors.white),
          ),
          // AI 译名：OpenSubtitles 索引是英文字段，中文片名搜不到时用大模型
          // 翻译成英文原名重搜。等待中换转圈防连点（转圈防连点的同款模式）
          if (_translating)
            const SizedBox(
              width: 48,
              height: 48,
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Color(0xFF00CC36)),
                ),
              ),
            )
          else
            IconButton(
              tooltip: 'AI 译名：中文片名在 OpenSubtitles 搜不到时，用大模型翻译成英文原名重搜',
              onPressed: _translate,
              icon: const Icon(Icons.translate, color: Colors.white),
            ),
        ],
      ),
    );
  }

  Widget _sourceRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 6, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _assrtToken.isEmpty
                  ? 'OpenSubtitles · assrt 未配 token'
                  : 'OpenSubtitles + assrt',
              style: const TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
          IconButton(
            tooltip: '配置 assrt token',
            iconSize: 16,
            visualDensity: VisualDensity.compact,
            onPressed: _configureAssrtToken,
            icon: const Icon(Icons.settings_outlined, color: Colors.white54),
          ),
        ],
      ),
    );
  }

  Widget _resultArea() {
    if (_searching) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white54),
        ),
      );
    }
    if (_results.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Text(
            _searched
                ? '没搜到。中文片名在 OpenSubtitles 命中率低，试试「AI 译名」或配置 assrt token'
                : '输入片名开始搜索',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white38, fontSize: 12.5, height: 1.6),
          ),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
      itemCount: _results.length,
      itemBuilder: (context, i) => _resultTile(_results[i]),
    );
  }

  /// 结果行：文件名/片名（白 14）+ 第二行小字元信息（白38 11）。
  /// 点击即 pop 把结果传回主页面，下载在那边做（行内不留异步状态）。
  Widget _resultTile(SubtitleResult r) {
    return ListTile(
      dense: true,
      title: Text(
        r.fileName.isEmpty ? '(未命名字幕) #${r.id}' : r.fileName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white, fontSize: 14),
      ),
      subtitle: Text(
        _meta(r),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white38, fontSize: 11),
      ),
      onTap: () => Navigator.of(context).pop(r),
    );
  }

  /// 第二行小字：来源 · 格式 · 语言 · 下载次数 · 评分 · 年份 · 字幕组，有啥拼啥。
  static String _meta(SubtitleResult r) {
    final rating = r.rating;
    final year = r.year;
    final extra = r.extra;
    final parts = <String>[
      r.provider == 'assrt' ? 'assrt' : 'OS',
      r.format,
      if (r.language.isNotEmpty) r.language,
      if (r.provider == 'os') '${r.downloads} 次下载',
      if (rating != null && rating > 0) '评分 ${rating.toStringAsFixed(1)}',
      if (year != null && year.isNotEmpty) year,
      if (extra != null && extra.isNotEmpty) extra,
    ];
    return parts.join(' · ');
  }
}
