import 'package:flutter/material.dart';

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
      home: const ShellScreen(),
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
