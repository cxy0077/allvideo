import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/episode.dart';
import '../core/nav.dart';
import '../core/theme.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

/// 内置浏览器：把任意网址以「它自己的样子」装进 App。
///
/// 行为边界（油猴式找资源，2026-12 按用户要求修订口径）：
/// - 不去广告、不改写/拦截任何响应、不注入改变页面内容或行为的脚本；
/// - 唯一注入物是右下角一个与页面无关的「🎬 找资源」悬浮角标；
/// - 仅在用户主动点击时读取一次页面标题 / <video> 地址 / 资源记录里的
///   m3u8、mp4，全部只在本地使用（聚合搜索 / 直接播放），不上传任何数据；
/// - webview_flutter 没有 Windows / Linux / macOS 实现，桌面端此页为占位
///   （controller 不构造，避免 initState 即抛把整个 tab 打成 ErrorWidget）。
class WebScreen extends StatefulWidget {
  /// IndexedStack 会一直保活所有 tab。非当前 tab 时必须把返回键交还系统，
  /// 否则在别的 tab 上按返回会被这里的网页历史劫持。
  const WebScreen({super.key, this.isActive = true});

  final bool isActive;

  @override
  State<WebScreen> createState() => _WebScreenState();
}

class _WebScreenState extends State<WebScreen> {
  final TextEditingController _url = TextEditingController();

  // webview_flutter 只有 Android / iOS(/Web) 实现,三个桌面平台都要排除,
  // 否则 macOS 上构造 controller 会直接抛 UnimplementedError
  static bool get _supported =>
      !Platform.isWindows && !Platform.isLinux && !Platform.isMacOS;

  WebViewController? _controller;
  bool _loading = false;

  /// 注入页面的悬浮按钮。只加一个 fixed 定位的角标，不碰页面内容；
  /// 带 id 判重，同一页反复触发 onPageFinished 也不会叠加第二个。
  static const String _fabJs = '''(function(){
  if (document.getElementById('allvideo-fab')) return;
  var b = document.createElement('div');
  b.id = 'allvideo-fab';
  b.textContent = '🎬 找资源';
  b.setAttribute('style', 'position:fixed;right:14px;bottom:96px;z-index:2147483647;background:#00CC36;color:#000;font:600 13px sans-serif;padding:9px 13px;border-radius:22px;box-shadow:0 2px 10px rgba(0,0,0,.55);opacity:.95;');
  b.onclick = function(){ window.AllVideoBridge.postMessage('find'); };
  (document.body || document.documentElement).appendChild(b);
})();''';

  /// 用户点「找资源」时执行一次的只读快照：标题 / video 地址 / 资源记录里的流。
  /// 永远 JSON.stringify 后再回传 —— runJavaScriptReturningResult 的返回类型
  /// 各平台不一致，统一成字符串由 Dart 侧 jsonDecode。
  /// performance 资源表每类最多 250 条且页面可自行清空，所以点开即取、多取几条。
  static const String _extractJs = r'''(function(){
  var out = {t: document.title || '', v: '', h: []};
  try {
    var v = document.querySelector('video');
    out.v = v ? (v.currentSrc || v.src || '') : '';
  } catch (e) {}
  try {
    var rs = performance.getEntriesByType('resource');
    for (var i = 0; i < rs.length && out.h.length < 10; i++) {
      if (/\.(m3u8|mp4)(\?|#|$)/i.test(rs[i].name)) out.h.push(rs[i].name);
    }
  } catch (e) {}
  return JSON.stringify(out);
})();''';

  @override
  void initState() {
    super.initState();
    if (!_supported) return;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      // JS 通道必须在首次 loadRequest 之前注册：文档明确「加载后再加的
      // 通道要等下一页才生效」，放这里一次注册好。
      ..addJavaScriptChannel('AllVideoBridge', onMessageReceived: (_) => _findResources())
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          if (mounted) setState(() => _loading = true);
        },
        onPageFinished: (url) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _url.text = url;
          });
          // 注入悬浮按钮；页面 CSP 管不到 runJavaScript（等同 DevTools 求值），
          // 失败也不影响浏览，静默吞掉。
          _controller?.runJavaScript(_fabJs).catchError((Object _) {});
        },
        onWebResourceError: (_) {
          if (mounted) setState(() => _loading = false);
        },
      ));
  }

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  void _go(String raw) {
    final c = _controller;
    if (c == null) return;
    var u = raw.trim();
    if (u.isEmpty) return;
    if (!u.startsWith('http://') && !u.startsWith('https://')) u = 'https://$u';
    final uri = Uri.tryParse(u);
    if (uri == null || !uri.hasAuthority) return;
    FocusScope.of(context).unfocus();
    c.loadRequest(uri);
  }

  Future<void> _back() async {
    final c = _controller;
    if (c == null) return;
    if (await c.canGoBack()) {
      await c.goBack();
    }
  }

  // ------------------------------------------------------------- 找资源

  /// document.title → 聚合搜索词：先按常见分隔符截掉站点名后缀，
  /// 再用 parseEpisode 剥掉集数只留剧名（搜剧名才能命中整部剧）。
  String _cleanQuery(String rawTitle) {
    var t = rawTitle.trim();
    if (t.isEmpty) return '';
    final parts =
        t.split(RegExp(r'[-_|–—丨]')).where((s) => s.trim().isNotEmpty).toList();
    if (parts.isNotEmpty) t = parts.first.trim();
    final info = parseEpisode(t);
    final q = (info?.seriesName ?? t)
        .replaceAll('·', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return q.isEmpty ? t : q;
  }

  Future<void> _findResources() async {
    final c = _controller;
    if (c == null) return;

    Object? raw;
    try {
      raw = await c.runJavaScriptReturningResult(_extractJs);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('读取页面信息失败')));
      }
      return;
    }
    if (!mounted) return;

    Map<String, dynamic> info = const {};
    try {
      final s = (raw is String ? raw : raw.toString()).trim();
      var d = jsonDecode(s);
      if (d is String) d = jsonDecode(d); // 个别内核会再包一层字符串
      if (d is Map) info = d.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      // 解析失败就按「什么都没读到」处理，下面有兜底提示
    }

    final query = _cleanQuery((info['t'] as String?) ?? '');
    final videoSrc = ((info['v'] as String?) ?? '').trim();
    final streams = <String>[];
    for (final h in (info['h'] as List? ?? const [])) {
      final u = '$h'.trim();
      // blob: 是 hls.js/MSE 站点的假地址，喂不了 mpv，过滤掉
      if (u.startsWith('http') && !streams.contains(u)) streams.add(u);
    }
    final playable = <String>[
      if (videoSrc.startsWith('http')) videoSrc,
      ...streams.where((u) => u != videoSrc),
    ];

    if (query.isEmpty && playable.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这个页面没读到标题或视频流')),
      );
      return;
    }

    await _showFindSheet(query, playable);
  }

  Future<void> _showFindSheet(String query, List<String> playable) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.55,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 6),
                child: Text(
                  query.isEmpty ? '页面上嗅到了视频流' : '识别到：《$query》',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  playable.isEmpty
                      ? '没嗅到直链流：blob 地址 / 跨域 iframe 里的播放器内核看不见'
                      : '嗅到 ${playable.length} 条可播放地址',
                  style: const TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ),
              Expanded(
                child: ListView(
                  children: [
                    if (query.isNotEmpty)
                      ListTile(
                        leading: const Icon(Icons.travel_explore, color: Color(0xFF00CC36)),
                        title: const Text('全网搜索这部剧（聚合）',
                            style: TextStyle(color: Colors.white)),
                        subtitle: const Text('跳到浏览页，并行搜索所有 API 源',
                            style: TextStyle(color: Colors.white38, fontSize: 11)),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          LibraryState.of(context, listen: false)
                              .requestBrowseSearch(query);
                        },
                      ),
                    for (final u in playable.take(5))
                      ListTile(
                        leading:
                            const Icon(Icons.play_circle_outline, color: Colors.white70),
                        title: const Text('直接播放这条流',
                            style: TextStyle(color: Colors.white, fontSize: 14)),
                        subtitle: Text(u,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                const TextStyle(color: Colors.white30, fontSize: 11)),
                        trailing: IconButton(
                          tooltip: '复制地址',
                          icon: const Icon(Icons.link, size: 18, color: Colors.white38),
                          onPressed: () async {
                            await Clipboard.setData(ClipboardData(text: u));
                            if (!ctx.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('地址已复制')));
                          },
                        ),
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _playDirect(query.isEmpty ? u : query, u);
                        },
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

  /// 把嗅到的直链加进媒体库再播 —— 进度、收藏从此都能记上。
  Future<void> _playDirect(String title, String url) async {
    final state = LibraryState.of(context, listen: false);
    final item = await state.repository.addDirectUrl(title, url);
    await state.reloadItems();
    if (!mounted) return;
    await openPlayer(context, [item], 0);
  }

  // ------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final controller = _controller;

    return PopScope(
      // 系统返回键：先退网页历史，退无可退才离开 App。
      // 只在当前 tab 生效，否则别的 tab 的返回键会被网页历史劫持
      canPop: !widget.isActive,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || !widget.isActive) return;
        if (controller != null && await controller.canGoBack()) {
          await controller.goBack();
        } else if (context.mounted) {
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: Padding(
            padding: const EdgeInsets.only(right: 4),
            child: TextField(
              controller: _url,
              textInputAction: TextInputAction.go,
              onSubmitted: _go,
              keyboardType: TextInputType.url,
              style: const TextStyle(fontSize: 13, color: Colors.white),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: kElevatedSurfaceColor,
                hintText: '输入网址，回车打开',
                hintStyle: const TextStyle(color: Colors.white30, fontSize: 13),
                contentPadding: const EdgeInsets.symmetric(vertical: 9, horizontal: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(20),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          actions: [
            if (controller != null)
              IconButton(
                tooltip: '找本页资源',
                icon: const Icon(Icons.travel_explore, size: 20),
                onPressed: _findResources,
              ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(14),
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white54),
                ),
              )
            else
              IconButton(
                tooltip: '刷新',
                icon: const Icon(Icons.refresh, size: 20),
                onPressed: () => _controller?.reload(),
              ),
            PopupMenuButton<String>(
              color: kElevatedSurfaceColor,
              icon: const Icon(Icons.more_vert, size: 20, color: Colors.white70),
              onSelected: (v) async {
                if (v == 'forward') {
                  final c = _controller;
                  if (c != null && await c.canGoForward()) await c.goForward();
                } else if (v == 'back') {
                  await _back();
                } else if (v == 'copy') {
                  await Clipboard.setData(ClipboardData(text: _url.text));
                  if (!mounted) return;
                  ScaffoldMessenger.of(context)
                      .showSnackBar(const SnackBar(content: Text('地址已复制')));
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'back', child: _MenuRow(Icons.arrow_back, '后退')),
                PopupMenuItem(value: 'forward', child: _MenuRow(Icons.arrow_forward, '前进')),
                PopupMenuItem(value: 'copy', child: _MenuRow(Icons.link, '复制当前地址')),
              ],
            ),
          ],
        ),
        body: controller != null
            ? WebViewWidget(controller: controller)
            : const EmptyState(
                icon: Icons.public_off,
                title: '此平台不支持内置浏览器',
                hint: 'webview_flutter 只有 Android / iOS / macOS 实现。\n桌面端请直接用系统浏览器打开网址。',
              ),
      ),
    );
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      Icon(icon, size: 18, color: Colors.white),
      const SizedBox(width: 12),
      Text(text, style: const TextStyle(color: Colors.white)),
    ]);
  }
}
