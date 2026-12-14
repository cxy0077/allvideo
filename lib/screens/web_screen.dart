import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/theme.dart';
import '../widgets/media_card.dart';

/// 内置浏览器：把任意网址以「它自己的样子」装进 App。
///
/// 刻意不做的事：**不注入 CSS/JS、不去广告、不改写任何响应、不扒接口**。
/// 这一页只是一个带原生外壳的浏览器 —— 返回键先退网页历史、cookie 持久化
/// （保住你在该站的登录态）、视频全屏、地址栏 + 前进/刷新/复制。
/// 站点怎么呈现、放不放广告，由站点自己决定。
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

  /// webview_flutter 只有 Android / iOS / macOS 实现。Windows / Linux 上
  /// WebViewPlatform.instance 为 null，构造 WebViewController() 会直接抛 ——
  /// 而这一页被 IndexedStack 常驻保活，initState 开机就跑，不做这个判定
  /// 整个「网页」tab 在桌面端就是一块 ErrorWidget（build 里再判已经晚了）。
  static bool get _supported => !Platform.isWindows && !Platform.isLinux;

  WebViewController? _controller;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    if (!_supported) return;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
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
