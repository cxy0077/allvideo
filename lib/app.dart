import 'package:flutter/material.dart';

import 'core/gate.dart';
import 'core/theme.dart';
import 'screens/ai_screen.dart';
import 'screens/browse_screen.dart';
import 'screens/discovery_home.dart';
import 'screens/favorites_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/web_screen.dart';
import 'state/library_state.dart';

class AllVideoApp extends StatelessWidget {
  const AllVideoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AllVideo',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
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
    final until = DateTime.now()
        .add(const Duration(days: 7))
        .millisecondsSinceEpoch;
    await repo.setSetting(Gate.kvUnlockedUntil, until.toString());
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
/// 宽限逻辑在 [Gate.verify] 里(上周的码也认),防止换周把自己锁在门外。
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
      setState(() => _error = '验证码不对:只有当周或上周的码有效');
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
                  '验证码每周一发送到你的邮箱(163),\n'
                  '验证一次管用 7 天;换周的过渡期,上周的码也可用。',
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

/// 底部六个 tab 的外壳。用 IndexedStack 保住各页的滚动位置和输入状态。
///
/// 顺序与 [LibraryState.requestBrowseSearch] 里写死的跳转索引耦合:
/// 0 首页(发现/热榜) / 1 分类(搜索+CMS分类) / 2 收藏(片库) / 3 AI / 4 网页 / 5 我的。
/// 改顺序必须同步改 library_state.dart 里的 _pendingTab。
class ShellScreen extends StatefulWidget {
  const ShellScreen({super.key});

  @override
  State<ShellScreen> createState() => _ShellScreenState();
}

class _ShellScreenState extends State<ShellScreen> {
  int _tab = 0;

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
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        // 不是 const 列表:WebScreen 要拿当前 tab 索引来决定返回键归属
        children: [
          const DiscoveryHomeScreen(),
          const BrowseScreen(),
          const FavoritesScreen(),
          const AiScreen(),
          WebScreen(isActive: _tab == 4),
          const SettingsScreen(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: '首页',
          ),
          NavigationDestination(
            icon: Icon(Icons.video_library_outlined),
            selectedIcon: Icon(Icons.video_library),
            label: '分类',
          ),
          NavigationDestination(
            icon: Icon(Icons.favorite_border),
            selectedIcon: Icon(Icons.favorite),
            label: '收藏',
          ),
          NavigationDestination(
            icon: Icon(Icons.forum_outlined),
            selectedIcon: Icon(Icons.forum),
            label: 'AI',
          ),
          NavigationDestination(
            icon: Icon(Icons.public_outlined),
            selectedIcon: Icon(Icons.public),
            label: '网页',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: '我的',
          ),
        ],
      ),
    );
  }
}
