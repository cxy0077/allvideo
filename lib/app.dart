import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'core/gate.dart';
import 'core/theme.dart';
import 'screens/browse_screen.dart';
import 'screens/discovery_home.dart';
import 'screens/favorites_screen.dart';
import 'screens/local_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/web_screen.dart';
import 'state/library_state.dart';

class AllVideoApp extends StatelessWidget {
  const AllVideoApp({super.key});

  @override
  Widget build(BuildContext context) {
    // listen:AMOLED 开关切换时整树重主题(getter 表面色跟着换)
    final amoled = LibraryState.of(context).amoledTheme;
    return MaterialApp(
      title: 'AllVideo',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(amoled: amoled),
      // 每周验证码门锁:未验证先看 _GateScreen,通过后才进主界面。
      home: const _GateRoot(child: ShellScreen()),
    );
  }
}

/// 门锁包装:从 kv 读「放行截止时间」,过期/没有就挡在 [_GateScreen] 外。
/// 只在解锁瞬间写一次 kv,验证本身纯本地整数计算,不联网。
class _GateRoot extends StatefulWidget {
  const _GateRoot({required this.child});

  final Widget child;

  @override
  State<_GateRoot> createState() => _GateRootState();
}

class _GateRootState extends State<_GateRoot> {
  /// null = kv 还没读完;true/false = 是否放行。
  bool? _unlocked;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final repo = LibraryState.of(context, listen: false).repository;
    final until = int.tryParse(await repo.getSetting(Gate.kvUnlockedUntil) ?? '') ?? 0;
    if (!mounted) return;
    setState(() => _unlocked = until > DateTime.now().millisecondsSinceEpoch);
  }

  Future<void> _onUnlocked() async {
    final repo = LibraryState.of(context, listen: false).repository;
    // 放行到本周结束(下周一 00:00)而不是「验证时刻+7天」:
    // 新码下发的瞬间,旧验证状态同时失效,每周一都要输一次新码。
    await repo.setSetting(Gate.kvUnlockedUntil, Gate.weekEndMs().toString());
    if (!mounted) return;
    setState(() => _unlocked = true);
  }

  @override
  Widget build(BuildContext context) {
    final u = _unlocked;
    if (u == null) {
      // 读 kv 的一瞬间,和系统启动屏视觉上融为一体
      return const Scaffold(
        backgroundColor: Color(0xFF0E0E12),
        body: Center(child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white38)),
      );
    }
    return u ? widget.child : _GateScreen(onUnlocked: _onUnlocked);
  }
}

/// 验证码输入页。验证码由 gate-mail.yml 每周一发到所有者邮箱;
/// 只认当周(新码下发 = 旧码作废),不留宽限 —— 见 [Gate.verify]。
class _GateScreen extends StatefulWidget {
  const _GateScreen({required this.onUnlocked});

  final Future<void> Function() onUnlocked;

  @override
  State<_GateScreen> createState() => _GateScreenState();
}

class _GateScreenState extends State<_GateScreen> {
  final TextEditingController _code = TextEditingController();

  String? _error;

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  void _submit() {
    FocusScope.of(context).unfocus();
    final c = _code.text;
    if (c.trim().length != 6) {
      setState(() => _error = '验证码是 6 位数字');
      return;
    }
    if (Gate.verify(c)) {
      // onUnlocked 落 kv 并切页;此处不再 setState,避免页面在替换瞬间重建
      widget.onUnlocked();
    } else {
      setState(() => _error = '验证码不对:只认本周的码,查最新一封推送');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0E0E12),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Icon(Icons.lock_outline_rounded, color: Color(0xFF00CC36), size: 56),
                const SizedBox(height: 18),
                const Text(
                  '每周验证',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                const Text(
                  '验证码每周一发送到你的邮箱,\n'
                  '当周有效:新码下发的瞬间旧码作废,\n'
                  '一次验证管到本周结束(下周一 00:00)。\n'
                  '没收到当周推送时,输入永久主密钥也可以解锁。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white38, fontSize: 12.5, height: 1.6),
                ),
                const SizedBox(height: 26),
                TextField(
                  controller: _code,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 24, letterSpacing: 10),
                  decoration: InputDecoration(
                    counterText: '',
                    hintText: '6 位验证码',
                    hintStyle: const TextStyle(color: Colors.white24, letterSpacing: 4),
                    errorText: _error,
                  ),
                  onSubmitted: (_) => _submit(),
                ),
                const SizedBox(height: 18),
                FilledButton(
                  onPressed: _submit,
                  child: const Text('解锁'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部 tab 的外壳。用 IndexedStack 保住各页的滚动位置和输入状态。
///
/// 顺序与 [LibraryState.requestBrowseSearch]/[LibraryState.kTabLocal] 等
/// 写死的跳转索引耦合:
/// 0 首页(发现/热榜) / 1 分类(搜索+CMS分类) / 2 收藏(片库) / 3 本地 /
/// 4 网页(仅移动端,webview 不支持桌面;桌面端此 tab 不出现) / 5 我的。
/// 改顺序必须同步改 library_state.dart 里的索引。
class ShellScreen extends StatefulWidget {
  const ShellScreen({super.key});

  @override
  State<ShellScreen> createState() => _ShellScreenState();
}

class _ShellScreenState extends State<ShellScreen> {
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    // 首次启动的功能速览(只弹一次):功能密度高但都藏在菜单里,
    // 一张卡把「都在哪」讲清楚,比让人自己摸半天强。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_maybeShowIntro());
    });
  }

  Future<void> _maybeShowIntro() async {
    final state = LibraryState.of(context, listen: false);
    if (await state.repository.getBool('intro_shown', fallback: false)) return;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('功能速览'),
        content: const SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _IntroRow(Icons.search, '分类页搜索会并行打你配的所有源,同一部剧并成一张卡(「N 源」角标)'),
              _IntroRow(Icons.swap_horiz, '播放页顶栏「换源」:自动找其它源的同一集,带进度续播'),
              _IntroRow(Icons.subtitles_outlined, '播放页「轨道」菜单:在线搜字幕 / 挂本地 .srt / ±0.5s 调延迟'),
              _IntroRow(Icons.download_for_offline_outlined, '在线视频边看边缓存:断网也能播已缓存部分(设置里可关/限容量)'),
              _IntroRow(Icons.touch_app_outlined, '长按画面 2× 临时倍速;双击两侧快进退;选集弹层可输集数跳转'),
              _IntroRow(Icons.system_update_outlined, '「我的 → 检查更新」拿新包,直接覆盖安装,数据全保留'),
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('开始用'),
          ),
        ],
      ),
    );
    await state.repository.setBool('intro_shown', true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 网页 tab「找资源」、首页热榜卡片等场景会调 LibraryState.requestBrowseSearch()
    // 请求编程切页。InheritedNotifier 的通知会让本页重建,这里消费一次切页请求。
    // didChangeDependencies 之后必然紧跟 build,直接赋值即可,不用 setState。
    final t = LibraryState.of(context).consumePendingTab();
    if (t != null && t != _tab) _tab = t;
  }

  @override
  Widget build(BuildContext context) {
    // 网页 tab 只在移动端挂上(webview_flutter 不支持桌面)。
    // 注意索引:kTabLocal=3 在两端都成立;「我的」在移动端是 5、桌面是 4,
    // 没有代码按绝对索引跳「我的」,安全。
    final mobileWeb = Platform.isAndroid || Platform.isIOS;
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          const DiscoveryHomeScreen(),
          const BrowseScreen(),
          const FavoritesScreen(),
          const LocalScreen(),
          if (mobileWeb) const WebScreen(),
          const SettingsScreen(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: '首页',
          ),
          const NavigationDestination(
            icon: Icon(Icons.video_library_outlined),
            selectedIcon: Icon(Icons.video_library),
            label: '分类',
          ),
          const NavigationDestination(
            icon: Icon(Icons.favorite_border),
            selectedIcon: Icon(Icons.favorite),
            label: '收藏',
          ),
          const NavigationDestination(
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder),
            label: '本地',
          ),
          if (mobileWeb)
            const NavigationDestination(
              icon: Icon(Icons.language_outlined),
              selectedIcon: Icon(Icons.language),
              label: '网页',
            ),
          const NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: '我的',
          ),
        ],
      ),
    );
  }
}

/// 功能速览的一行(图标 + 说明)。
class _IntroRow extends StatelessWidget {
  const _IntroRow(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: const Color(0xFF86E086)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(text,
                  style: const TextStyle(color: Colors.white70, fontSize: 13, height: 1.5)),
            ),
          ],
        ),
      );
}
