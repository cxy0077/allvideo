import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/nav.dart' show pickAndAddLocalVideos;
import '../core/theme.dart';
import '../data/downloader.dart';
import '../data/poster_cache.dart';
import '../data/update_check.dart';
import '../screens/api_log_screen.dart';
import '../screens/sources_screen.dart';
import '../state/library_state.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('我的')),
      body: _SettingsBody(state: LibraryState.of(context)),
    );
  }
}

class _SettingsBody extends StatelessWidget {
  const _SettingsBody({required this.state});
  final LibraryState state;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        _SectionLabel('播放'),
        _Card(
          children: [
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              value: state.autoplayNext,
              onChanged: state.setAutoplayNext,
              title: const Text('自动连播', style: _titleStyle),
              subtitle: const Text('一集放完自动接下一集', style: _subtitleStyle),
            ),
            const Divider(height: 1, color: Colors.white10),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              title: const Text('续播判定', style: _titleStyle),
              subtitle: Text('离结尾不足 ${state.resumeThresholdSec} 秒时视为看完，下次从头播',
                  style: _subtitleStyle),
              trailing: SizedBox(
                width: 140,
                child: Slider(
                  value: state.resumeThresholdSec.toDouble(),
                  min: 10,
                  max: 300,
                  divisions: 29,
                  label: '${state.resumeThresholdSec}s',
                  onChanged: (v) => state.setResumeThreshold(v.round()),
                ),
              ),
            ),
          ],
        ),

        const SizedBox(height: 20),
        _SectionLabel('视频源'),
        _Card(
          children: [
            // 「添加本地视频」从收藏页右上角的小图标升级成显式入口(用户要求优化):
            // 这里一排动作区放「加本地视频」,管理类的留在「源管理」。
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.video_file_outlined, color: Colors.white54),
              title: const Text('添加本地视频', style: _titleStyle),
              subtitle: const Text('选手机里的视频文件直接加进片库播放', style: _subtitleStyle),
              onTap: () => pickAndAddLocalVideos(context),
            ),
            const Divider(height: 1, color: Colors.white10),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              value: state.autoScanFolders,
              onChanged: state.setAutoScanFolders,
              title: const Text('自动同步本地文件夹', style: _titleStyle),
              subtitle: const Text('每次启动重扫绑定的文件夹源,新放进去的视频自动出现',
                  style: _subtitleStyle),
            ),
            const Divider(height: 1, color: Colors.white10),
            // 6 tab 改版后「源」不再是底栏一级 tab,管理入口收进「我的」;
            // API 源的增删改在「分类」tab 右上角 tune 按钮里也有一份(搜索场景就近管理)。
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.source_outlined, color: Colors.white54),
              title: const Text('源管理', style: _titleStyle),
              subtitle: const Text('M3U 播放列表 / 本地文件夹 / API 源的导入、刷新与删除',
                  style: _subtitleStyle),
              trailing: const Icon(Icons.chevron_right, color: Colors.white24),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SourcesScreen()),
              ),
            ),
          ],
        ),

        const SizedBox(height: 20),
        _SectionLabel('数据'),
        _Card(
          children: [
            _StatRow(label: '条目', value: '${state.items.length}'),
            const Divider(height: 1, color: Colors.white10),
            _StatRow(label: '源', value: '${state.sources.length}'),
            const Divider(height: 1, color: Colors.white10),
            _StatRow(
              label: '已收藏',
              value: '${state.items.where((e) => e.favorite).length}',
            ),
            const Divider(height: 1, color: Colors.white10),
            _StatRow(
              label: '看过',
              value: '${state.items.where((e) => e.lastPlayedAt != null).length}',
            ),
          ],
        ),

        const SizedBox(height: 12),
        _Card(
          children: [
            _StorageRow(state: state),
          ],
        ),

        const SizedBox(height: 12),
        _Card(
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.delete_forever, color: Color(0xFFFF6B6B)),
              title: const Text('清除全部数据',
                  style: TextStyle(color: Color(0xFFFF6B6B), fontSize: 15)),
              // 保留源:重新攒一套源很麻烦,条目/进度/收藏是可再生数据
              subtitle: const Text('删掉所有条目、收藏和观看进度(保留已配置的源)',
                  style: _subtitleStyle),
              onTap: () => _confirmWipe(context),
            ),
          ],
        ),

        const SizedBox(height: 20),
        _SectionLabel('调试'),
        _Card(
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.bug_report_outlined, color: Colors.white54),
              title: const Text('接口调试日志', style: _titleStyle),
              subtitle: const Text('本 App 发出的请求、状态码、耗时和原始返回。纯内存，杀进程即清空',
                  style: _subtitleStyle),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const ApiLogScreen()),
              ),
            ),
          ],
        ),

        const SizedBox(height: 20),
        _SectionLabel('关于'),
        _Card(
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.system_update_outlined, color: Colors.white54),
              title: const Text('检查更新', style: _titleStyle),
              subtitle: const Text('查云端最新构建,复制下载链接用浏览器下载;覆盖安装保留数据',
                  style: _subtitleStyle),
              onTap: () => _checkUpdate(context),
            ),
            const Divider(height: 1, color: Colors.white10),
            ListTile(
              contentPadding: EdgeInsets.symmetric(horizontal: 16),
              title: Text('AllVideo', style: _titleStyle),
              subtitle: Text(
                'v0.1.0\n\n'
                '本地优先的视频播放器。没有账号体系，没有后端服务器，'
                '不采集也不上传任何用户数据 —— 库、收藏、观看进度全部只存在这台设备的一个 '
                'SQLite 文件里，卸载即清空。\n\n'
                '播放内核是 mpv（libmpv），支持 HLS / DASH / MKV / 多音轨 / 内挂字幕。\n\n'
                '请只播放你有权访问的内容。',
                style: TextStyle(color: Colors.white38, fontSize: 12.5, height: 1.7),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// 检查更新:读 latest Release(update_check.dart),和打进包里的
  /// BUILD_SHA 比对。给「复制下载链接」而不是自动下载 —— 交给手机
  /// 浏览器下,App 保持零后台行为。
  Future<void> _checkUpdate(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(
      content: Text('正在检查更新…'),
      duration: Duration(seconds: 15),
    ));
    final r = await AppUpdate.fetchLatest();
    messenger.hideCurrentSnackBar();
    if (!context.mounted) return;
    if (r == null) {
      messenger.showSnackBar(const SnackBar(
        content: Text('检查失败:网络不通,或云端还没有出过包'),
        duration: Duration(seconds: 5),
      ));
      return;
    }

    // 优先推 arm64 包(绝大多数手机),没有就通用包,再没有随便一个
    ReleaseAsset? asset;
    for (final a in r.assets) {
      if (a.name.contains('arm64-v8a')) {
        asset = a;
        break;
      }
    }
    asset ??= r.assets.isEmpty ? null : r.assets.first;

    final same = r.sameAsBuild;
    final local = AppUpdate.buildSha.isEmpty;
    final sha = r.sha.length >= 7 ? r.sha.substring(0, 7) : r.sha;
    final message = same
        ? '已是最新构建($sha)。'
        : local
            ? '本地构建无法自动比对。云端构建:$sha,'
              '${asset == null ? '但没有可下载的 APK' : '可下载后覆盖安装'}。'
            : '有新构建($sha)。下载后覆盖安装,源/收藏/进度全保留。';

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('检查更新'),
        content: Text(
          '$message\n\n'
          '${asset == null ? '' : '包:${asset.name}(${(asset.size / 1048576).toStringAsFixed(1)} MB)\n链接已复制即可粘贴到浏览器。'}',
          style: const TextStyle(color: Colors.white54, height: 1.6, fontSize: 13),
        ),
        actions: [
          if (asset != null && !same)
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: asset!.url));
                Navigator.of(ctx).pop();
                messenger.showSnackBar(
                    const SnackBar(content: Text('下载链接已复制,浏览器粘贴打开')));
              },
              child: const Text('复制下载链接'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmWipe(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('清除全部数据？'),
        content: const Text('所有条目、收藏和观看进度都会被删除,已配置的源保留。无法恢复。',
            style: TextStyle(color: Colors.white54, height: 1.6)),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF5C5C)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('全部删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await state.wipeLibrary();
    messenger.showSnackBar(const SnackBar(content: Text('已清空(源保留)')));
  }
}

const _titleStyle = TextStyle(color: Colors.white, fontSize: 15);
const _subtitleStyle = TextStyle(color: Colors.white38, fontSize: 12.5);

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 0, 8),
        child: Text(text.toUpperCase(),
            style: const TextStyle(
              color: Color(0xFF86E086),
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.2,
            )),
      );
}

class _Card extends StatelessWidget {
  const _Card({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(color: kSurfaceColor, borderRadius: kCardRadius),
        child: Column(children: children),
      );
}

class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            Text(label, style: _titleStyle),
            const Spacer(),
            Text(value,
                style: const TextStyle(
                    color: Colors.white54, fontSize: 14, fontFeatures: [FontFeature.tabularFigures()])),
          ],
        ),
      );
}

/// 存储占用:离线缓存 + 海报缓存的大小、一键清理。
/// 进页面异步量一次(目录递归统计有成本,不做 build 里)。
class _StorageRow extends StatefulWidget {
  const _StorageRow({required this.state});
  final LibraryState state;

  @override
  State<_StorageRow> createState() => _StorageRowState();
}

class _StorageRowState extends State<_StorageRow> {
  int? _cacheBytes;
  int? _posterBytes;

  @override
  void initState() {
    super.initState();
    unawaited(_measure());
  }

  Future<void> _measure() async {
    final results = await Future.wait([
      DownloadManager.cacheSizeBytes(),
      PosterCache.sizeBytes(),
    ]);
    if (!mounted) return;
    setState(() {
      _cacheBytes = results[0] as int;
      _posterBytes = results[1] as int;
    });
  }

  static String _mb(int? bytes) =>
      bytes == null ? '统计中…' : '${(bytes / 1048576).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final cache = _cacheBytes;
    return Column(
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const Icon(Icons.sd_storage_outlined, color: Colors.white54),
          title: const Text('存储占用', style: _titleStyle),
          subtitle: Text(
              '离线缓存 ${_mb(_cacheBytes)} · 海报缓存 ${_mb(_posterBytes)}',
              style: _subtitleStyle),
          // 离线缓存清了就没了(要重新下载),海报缓存随时可再生 ——
          // 小动作直接做,大动作给确认框。
          trailing: PopupMenuButton<String>(
            color: kElevatedSurfaceColor,
            icon: const Icon(Icons.more_vert, color: Colors.white38),
            onSelected: (v) {
              if (v == 'poster') unawaited(_clearPosters());
              if (v == 'cache') unawaited(_clearCache());
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                  value: 'poster',
                  child: _MenuRow(Icons.image_outlined, '清海报缓存(可再生)')),
              PopupMenuItem(
                  value: 'cache',
                  child: _MenuRow(Icons.download_done_outlined, '清离线缓存(重新下)')),
            ],
          ),
        ),
        if (cache != null && cache > 0)
          const Divider(height: 1, color: Colors.white10),
      ],
    );
  }

  Future<void> _clearPosters() async {
    await PosterCache.clear();
    await _measure();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('海报缓存已清空,下次加载重新下载')));
  }

  Future<void> _clearCache() async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('清空离线缓存?'),
        content: Text(
            '已缓存的视频文件(${_mb(_cacheBytes)})和库里的「离线缓存」条目会一起删除,'
            '想再看需要重新下载。收藏和在线观看不受影响。',
            style: const TextStyle(color: Colors.white54, height: 1.6)),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFFF5C5C)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await DownloadManager.clearCacheDir();
    await widget.state.repository.deleteCacheItems();
    await widget.state.reloadItems();
    await _measure();
    if (!mounted) return;
    messenger.showSnackBar(const SnackBar(content: Text('离线缓存已清空')));
  }
}

/// 设置页弹层菜单的一行(图标 + 文字)。
class _MenuRow extends StatelessWidget {
  const _MenuRow(this.icon, this.text, {this.danger = false});
  final IconData icon;
  final String text;
  final bool danger;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Icon(icon, size: 18, color: danger ? const Color(0xFFFF6B6B) : Colors.white70),
          const SizedBox(width: 10),
          Text(text,
              style: TextStyle(
                  fontSize: 13.5, color: danger ? const Color(0xFFFF6B6B) : Colors.white)),
        ],
      );
}
