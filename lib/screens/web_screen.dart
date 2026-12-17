import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/theme.dart';
import '../widgets/media_card.dart' show EmptyState;

/// 内嵌网页:地址栏输链接,页面直接在 App 里看 —— 看发布页/找资源/
/// 查订阅来源都比跳系统浏览器顺。历史(前进/后退)由 WebView 自己记,
/// 切 tab 不丢(IndexedStack 常驻)。
///
/// 只在 Android/iOS 生效(webview_flutter 不支持桌面):桌面端显示占位。
/// 刻意不注入任何脚本、不拦截改写任何响应 —— 纯壳子 + 地址栏。
class WebScreen extends StatefulWidget {
  const WebScreen({super.key});

  @override
  State<WebScreen> createState() => _WebScreenState();
}

class _WebScreenState extends State<WebScreen> {
  final _urlCtrl = TextEditingController();
  WebViewController? _web;

  /// 0..100;100 = 加载完成(不显示进度条)。
  int _progress = 100;
  bool _canBack = false;
  bool _canForward = false;
  String? _currentUrl;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid || Platform.isIOS) {
      final c = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setNavigationDelegate(NavigationDelegate(
          onProgress: (v) {
            if (mounted) setState(() => _progress = v);
          },
          onPageStarted: (url) {
            if (mounted) setState(() => _progress = 0);
          },
          onPageFinished: (url) async {
            _currentUrl = url;
            _urlCtrl.text = url;
            if (!mounted) return;
            final back = await _web!.canGoBack();
            final fwd = await _web!.canGoForward();
            if (!mounted) return;
            setState(() {
              _progress = 100;
              _canBack = back;
              _canForward = fwd;
            });
          },
        ));
      _web = c;
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  /// 跳转:没带协议的自动补 https://;解析不出的提示而不是白屏。
  void _go(String input) {
    final c = _web;
    if (c == null) return;
    var t = input.trim();
    if (t.isEmpty) return;
    if (!t.startsWith('http://') && !t.startsWith('https://')) {
      t = 'https://$t';
    }
    final uri = Uri.tryParse(t);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('这不是一个能打开的链接')));
      return;
    }
    FocusScope.of(context).unfocus();
    c.loadRequest(uri);
  }

  Future<void> _pasteAndGo() async {
    final data = await Clipboard.getData('text/plain');
    final t = data?.text?.trim() ?? '';
    if (t.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('剪贴板是空的')));
      return;
    }
    _urlCtrl.text = t;
    _go(t);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('网页'),
        actions: [
          IconButton(
            tooltip: '后退',
            onPressed: _canBack
                ? () {
                    _web!.goBack();
                  }
                : null,
            icon: Icon(Icons.arrow_back_ios_new,
                size: 18, color: _canBack ? Colors.white : Colors.white24),
          ),
          IconButton(
            tooltip: '前进',
            onPressed: _canForward
                ? () {
                    _web!.goForward();
                  }
                : null,
            icon: Icon(Icons.arrow_forward_ios_new,
                size: 18, color: _canForward ? Colors.white : Colors.white24),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: _currentUrl == null
                ? null
                : () {
                    _web!.reload();
                  },
            icon: const Icon(Icons.refresh, size: 20, color: Colors.white),
          ),
        ],
      ),
      body: (_web == null)
          ? const EmptyState(
              icon: Icons.language,
              title: '桌面版没有内置网页',
              hint: 'webview 只在手机上可用;桌面请用系统浏览器打开链接。',
            )
          : Column(
              children: [
                // 地址栏:回车跳转;粘贴按钮一步到位(复制了链接直接点它)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _urlCtrl,
                          style: const TextStyle(color: Colors.white, fontSize: 13.5),
                          textInputAction: TextInputAction.go,
                          onSubmitted: _go,
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: '输入链接,回车打开',
                            hintStyle:
                                const TextStyle(color: Colors.white24, fontSize: 13),
                            prefixIcon: const Icon(Icons.link,
                                size: 18, color: Colors.white38),
                            suffixIcon: IconButton(
                              tooltip: '粘贴并打开',
                              icon: const Icon(Icons.content_paste,
                                  size: 18, color: Colors.white54),
                              onPressed: () {
                                _pasteAndGo();
                              },
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: () => _go(_urlCtrl.text),
                        style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 42),
                            visualDensity: VisualDensity.compact),
                        child: const Text('打开'),
                      ),
                    ],
                  ),
                ),
                if (_progress < 100)
                  LinearProgressIndicator(
                    value: _progress / 100,
                    minHeight: 2,
                    backgroundColor: Colors.white10,
                    color: const Color(0xFF00CC36),
                  ),
                Expanded(
                  child: _currentUrl == null
                      ? EmptyState(
                          icon: Icons.language_outlined,
                          title: '输入一个链接开始浏览',
                          hint: '支持 http/https;没写协议的自动按 https 补。\n'
                              '看发布页、找资源、查订阅来源都行,\n'
                              '页面历史(前进/后退)由顶栏按钮控制。',
                        )
                      : WebViewWidget(controller: _web!),
                ),
              ],
            ),
    );
  }
}
