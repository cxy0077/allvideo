import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../core/episode.dart';
import '../core/format.dart';
import '../core/theme.dart';
import '../data/aggregator.dart';
import '../data/api_client.dart';
import '../data/repository.dart';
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
  late bool _autoplayNext;
  late int _resumeThresholdSec;

  /// widget.items 的 State 内可变副本。换源会整体替换这份列表 ——
  /// 选集墙 / 上下一集 / 自动连播读的都是它，替换后自动落到新源上。
  late List<MediaItem> _items;

  /// 进页时的 API 源快照（listen:false，沿用 repo/autoplayNext 的模式）。
  /// 换源只在这个列表里找候选，播放中增删源不会半途改变行为。
  late List<Source> _apiSources;

  /// 换源搜索/切换进行中，盖一层转圈防重复触发。
  bool _switching = false;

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
  String? _error;
  String? _flash;
  Offset? _doubleTapAt;

  MediaItem get _current => _items[_index];
  bool get _isLive => _duration <= Duration.zero;

  /// 收藏状态以本地覆盖为准 —— `widget.items` 是进播放页时的快照，
  /// 直接读 `_current.favorite` 会一直是旧值，图标点了不变。
  bool? _favOverride;
  bool get _isFav => _favOverride ?? _current.favorite;

  @override
  void initState() {
    super.initState();

    _items = List.of(widget.items);
    final n = _items.length;
    // items 为空时 clamp(0, -1) 会抛 ArgumentError，先兜住。
    _index = n == 0 ? 0 : widget.initialIndex.clamp(0, n - 1);

    final state = LibraryState.of(context, listen: false);
    _repo = state.repository;
    _autoplayNext = state.autoplayNext;
    _resumeThresholdSec = state.resumeThresholdSec;
    _apiSources = state.apiSources;

    _controller = VideoController(_player);
    _bind();

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    // main.dart 把方向锁死在竖屏了，播放页必须放开，否则横屏视频永远是竖的
    // —— 那句「播放页里 SystemChrome 会自己放开方向」的注释靠的就是这一行。
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);

    // 放到首帧之后再 open：_open 里有 setState，在 initState 里同步调用不安全。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _open(_index, resume: true);
      _scheduleHide();
    });
  }

  void _bind() {
    _subs.add(_player.stream.position.listen((p) {
      if (_scrubbing || !mounted) return;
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
    _subs.add(_player.stream.buffering.listen((v) {
      if (!mounted) return;
      setState(() => _buffering = v);
    }));
    _subs.add(_player.stream.tracks.listen((t) {
      if (!mounted) return;
      setState(() => _tracks = t);
    }));
    _subs.add(_player.stream.error.listen((e) {
      if (!mounted || e.isEmpty) return;
      setState(() => _error = e);
    }));
    _subs.add(_player.stream.completed.listen((done) {
      if (done) _onCompleted();
    }));
  }

  /// [forceStart] 是给换源用的显式起播位：新 upsert 的条目快照进度是 0，
  /// 只靠 resume 分支永远不会续播；显式位置直接进 mpv 的 start 属性
  /// （demuxer 级快速起播，不是「从头播再 seek」）。
  Future<void> _open(int i, {bool resume = true, Duration? forceStart}) async {
    if (i < 0 || i >= _items.length) return;
    final item = _items[i];

    setState(() {
      _index = i;
      _error = null;
      _position = Duration.zero;
      _duration = Duration.zero;
      _favOverride = null;
    });

    Duration? start = forceStart;
    if (start == null && resume && item.hasProgress && !item.isFinished) {
      final p = Duration(milliseconds: item.progressMs);
      final d = Duration(milliseconds: item.durationMs);
      final tail = Duration(seconds: _resumeThresholdSec);
      if (p > const Duration(seconds: 15) && (d - p) > tail) start = p;
    }

    try {
      await _player.open(
        Media(item.mediaUrl, start: start, httpHeaders: item.httpHeaders),
        play: true,
      );
    } catch (e) {
      if (mounted) setState(() => _error = '无法打开：$e');
      return;
    }

    await _repo.markPlaying(item.id);
    _restartSaveTimer();
    _scheduleHide();
  }

  void _restartSaveTimer() {
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) => _save());
  }

  Future<void> _save() async {
    if (_items.isEmpty) return;
    final id = _current.id;
    final p = _position.inMilliseconds;
    final d = _duration.inMilliseconds;
    if (d <= 0) return; // 直播流没有进度可存
    await _repo.saveProgress(id, p, d);
  }

  Future<void> _onCompleted() async {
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

  Future<void> _seekBy(Duration delta) async {
    if (_isLive) return;
    // Duration 没有 clamp —— 那是 num 上的方法。手动夹一下。
    var target = _position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (target > _duration) target = _duration;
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
    _saveTimer?.cancel();
    _hideTimer?.cancel();
    _flashTimer?.cancel();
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

            // 换源进行中：盖一层半透明转圈，顺便挡住手势防重复触发
            if (_switching)
              Container(
                color: Colors.black54,
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: const [
                    SizedBox(
                      width: 34,
                      height: 34,
                      child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70),
                    ),
                    SizedBox(height: 12),
                    Text('正在其他源查找同一集…',
                        style: TextStyle(color: Colors.white70, fontSize: 13)),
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
                if (v == 'sub') {
                  _pickTrack(isSubtitle: true);
                } else if (v == 'aud') {
                  _pickTrack(isSubtitle: false);
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'sub', child: Text('字幕轨', style: TextStyle(color: Colors.white))),
                PopupMenuItem(value: 'aud', child: Text('音轨', style: TextStyle(color: Colors.white))),
              ],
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
                  tooltip: _isFav ? '取消收藏' : '收藏',
                  iconSize: 20,
                  onPressed: () async {
                    final wasFav = _isFav;
                    // 用 setFavorite 写目标值，不能用 toggleFavorite ——
                    // 后者基于传入 item 的 favorite 取反，而 _current 是快照，
                    // 第二次点击会拿旧值再取反，导致永远取消不掉收藏。
                    await LibraryState.of(context, listen: false)
                        .setFavorite(_current.id, !wasFav);
                    if (!mounted) return;
                    setState(() => _favOverride = !wasFav);
                    _showFlash(wasFav ? '已取消收藏' : '已收藏');
                  },
                  icon: Icon(
                    _isFav ? Icons.favorite : Icons.favorite_border,
                    color: _isFav ? const Color(0xFFFF5C7A) : Colors.white,
                  ),
                ),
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
                title: Text('${r}×',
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
      } else {
        await _player.setAudioTrack(AudioTrack.auto());
      }
      return;
    }

    final raw = rows[picked].id;
    final uri = (raw == null || raw.isEmpty) ? (picked + 1).toString() : raw;
    if (isSubtitle) {
      await _player.setSubtitleTrack(SubtitleTrack.uri(uri));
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
              Expanded(
                // 爱奇艺式选集：chip 墙而不是长列表，一屏能扫到十几集
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < _items.length; i++)
                        ChoiceChip(
                          selected: i == _index,
                          showCheckmark: false,
                          label: Text(
                            _epLabel(_items[i], i),
                            style: TextStyle(
                              fontSize: 12,
                              color: i == _index ? Colors.black : Colors.white70,
                            ),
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
  Future<void> _switchSource() async {
    if (_switching || _items.isEmpty) return;
    final others =
        _apiSources.where((s) => s.id != _current.sourceId).take(Aggregator.maxSwitchSources).toList();
    if (others.isEmpty) {
      _showFlash('没有其他源');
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

    setState(() => _switching = true);
    final outcomes = await Aggregator.searchAll(others, query);
    final cands = Aggregator.sameSeries(outcomes, _current.title);
    if (!mounted) return;
    setState(() => _switching = false);

    if (cands.isEmpty) {
      final failed = outcomes.where((o) => !o.ok).length;
      messenger.showSnackBar(SnackBar(
        content: Text(failed == outcomes.length && outcomes.isNotEmpty
            ? '其它源都没响应，暂时换不了'
            : '没在其它源找到「$query」的同一集'),
        duration: const Duration(seconds: 4),
      ));
      return;
    }

    final picked = await _showSourceSheet(cands);
    if (picked == null || !mounted) return;
    await _switchTo(picked);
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
  Future<void> _switchTo(SourcedMedia sm) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _switching = true);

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
      setState(() => _switching = false);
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
      // 匹配拿不准 → 绝不自动猜，弹选集让用户自己点
      setState(() => _switching = false);
      final picked = await _showPlayPicker(media);
      if (picked == null || !mounted) return;
      idx = picked;
      setState(() => _switching = true);
    }

    final pos = _position;
    final dur = _duration;
    final items = media.toPlayerItems(
      sourceKey: 'api:${sm.source.id}',
      sourceName: sm.source.name,
      sourceId: sm.source.id,
    );
    if (items.isEmpty) {
      if (!mounted) return;
      setState(() => _switching = false);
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
      _items = items;
      _index = idx; // 先夹好，避免 build 在 _open 之前用旧下标越界
      _error = null;
    });
    _showFlash('已切到 ${sm.source.name}');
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
