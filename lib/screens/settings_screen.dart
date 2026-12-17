import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/format.dart';
import '../core/nav.dart' show pickAndAddLocalVideos;
import '../core/theme.dart';
import '../data/downloader.dart';
import '../data/poster_cache.dart';
import '../data/repository.dart';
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
            const Divider(height: 1, color: Colors.white10),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              title: const Text('跳过片头', style: _titleStyle),
              subtitle: Text(
                  state.introSkipSec == 0 ? '关(每集从第 0 秒播)' : '每集起播直接从第 ${state.introSkipSec} 秒开始',
                  style: _subtitleStyle),
              trailing: SizedBox(
                width: 140,
                child: Slider(
                  value: state.introSkipSec.toDouble().clamp(0, 300),
                  min: 0,
                  max: 300,
                  divisions: 60,
                  label: state.introSkipSec == 0 ? '关' : '${state.introSkipSec}s',
                  onChanged: (v) => state.setIntroSkip(v.round()),
                ),
              ),
            ),
            const Divider(height: 1, color: Colors.white10),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              title: const Text('跳过片尾', style: _titleStyle),
              subtitle: Text(
                  state.outroSkipSec == 0
                      ? '关(播到最后一秒)'
                      : '距结尾 ${state.outroSkipSec} 秒时自动收尾'
                          '(自动连播开着则直接进下一集)',
                  style: _subtitleStyle),
              trailing: SizedBox(
                width: 140,
                child: Slider(
                  value: state.outroSkipSec.toDouble().clamp(0, 300),
                  min: 0,
                  max: 300,
                  divisions: 60,
                  label: state.outroSkipSec == 0 ? '关' : '${state.outroSkipSec}s',
                  onChanged: (v) => state.setOutroSkip(v.round()),
                ),
              ),
            ),
            const Divider(height: 1, color: Colors.white10),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              value: state.prefetchEnabled,
              onChanged: state.setPrefetchEnabled,
              title: const Text('边看边缓存', style: _titleStyle),
              subtitle: const Text(
                  '在线视频(m3u8)播放时先落盘再看:断网也能播已缓存的部分,'
                  '后台顺手把整集提前拉完;重看不耗流量',
                  style: _subtitleStyle),
            ),
            if (state.prefetchEnabled) ...[
              const Divider(height: 1, color: Colors.white10),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                title: const Text('缓存上限', style: _titleStyle),
                subtitle: Text(
                    state.prefetchCapMb == 0
                        ? '不限(小存储手机慎用)'
                        : '预缓存到 ${_capLabel(state.prefetchCapMb)} 停止提前囤'
                            '(播放不受影响,只缓存正在播的这一集)',
                    style: _subtitleStyle),
                trailing: SizedBox(
                  width: 140,
                  child: Slider(
                    value: state.prefetchCapMb.toDouble().clamp(0, 8192),
                    min: 0,
                    max: 8192,
                    divisions: 16,
                    label: state.prefetchCapMb == 0
                        ? '不限'
                        : _capLabel(state.prefetchCapMb),
                    onChanged: (v) => state.setPrefetchCapMb(v.round()),
                  ),
                ),
              ),
            ],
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
            const Divider(height: 1, color: Colors.white10),
            _WatchStatRow(repo: state.repository),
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
            _CrashRow(repo: state.repository),
          ],
        ),

        const SizedBox(height: 20),
        _SectionLabel('关于'),
        _Card(
          children: [
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              value: state.amoledTheme,
              onChanged: state.setAmoledTheme,
              title: const Text('纯黑背景 (AMOLED)', style: _titleStyle),
              subtitle: const Text('OLED 屏更省电;表面用近黑,层次保持可读',
                  style: _subtitleStyle),
            ),
            const Divider(height: 1, color: Colors.white10),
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
                'v0.1.0 · 构建 ${AppUpdate.buildLabel}\n\n'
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

    // 包选择:默认「上次选过的」(比如一直用通用包 app-release.apk 的人),
    // 没记过就 arm64(绝大多数手机),再没有取第一个。选了会记住。
    final apks = [
      for (final a in r.assets)
        if (a.name.toLowerCase().endsWith('.apk')) a,
    ];
    final remembered =
        await state.repository.getSetting('update_asset_name');
    ReleaseAsset? selected;
    if (remembered != null) {
      for (final a in apks) {
        if (a.name == remembered) selected = a;
      }
    }
    if (selected == null) {
      for (final a in apks) {
        if (a.name.contains('arm64-v8a')) {
          selected = a;
          break;
        }
      }
    }
    selected ??= apks.isEmpty ? null : apks.first;

    final same = r.sameAsBuild;
    final local = AppUpdate.buildSha.isEmpty && AppUpdate.buildNumber.isEmpty;
    final remoteTag = r.runNumber != null
        ? '#${r.runNumber}'
        : (r.sha.length >= 7 ? r.sha.substring(0, 7) : r.sha);
    final message = same
        ? '已是最新构建($remoteTag)。'
        : local
            ? '本机是 ${AppUpdate.buildLabel},无法自动比对。云端构建:$remoteTag,'
              '${selected == null ? '但没有可下载的 APK' : '可下载后覆盖安装'}。'
            : '本机 ${AppUpdate.buildLabel} → 云端 $remoteTag。'
              '下载后覆盖安装,源/收藏/进度全保留。';

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
          backgroundColor: kElevatedSurfaceColor,
          title: const Text('检查更新'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(message,
                      style: const TextStyle(
                          color: Colors.white54, height: 1.6, fontSize: 13)),
                  if (apks.length > 1) ...[
                    const SizedBox(height: 10),
                    const Text('下载哪个包(选择会记住):',
                        style: TextStyle(color: Colors.white38, fontSize: 12)),
                    // 不用 RadioListTile:groupValue/onChanged 在新版 Flutter
                    // 已废弃(和 _pickRate 同一条注意事项),ListTile 自己画勾。
                    for (final a in apks)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(a.name,
                            style: TextStyle(
                                color: a.name == selected?.name
                                    ? const Color(0xFF00CC36)
                                    : Colors.white70,
                                fontSize: 12.5,
                                fontWeight: a.name == selected?.name
                                    ? FontWeight.w600
                                    : FontWeight.normal)),
                        subtitle: Text(
                            '${(a.size / 1048576).toStringAsFixed(1)} MB · '
                            '${a.name.contains('arm64-v8a') ? '绝大多数手机' : a.name.contains('release') ? '通用包,全架构' : a.name.contains('x86') ? '模拟器' : '老 32 位设备'}',
                            style: const TextStyle(
                                color: Colors.white38, fontSize: 11)),
                        trailing: a.name == selected?.name
                            ? const Icon(Icons.check,
                                size: 18, color: Color(0xFF00CC36))
                            : null,
                        onTap: () {
                          setDialog(() {
                            selected = a;
                          });
                        },
                      ),
                  ] else if (selected != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                          '包:${selected!.name}'
                          '(${(selected!.size / 1048576).toStringAsFixed(1)} MB)',
                          style: const TextStyle(
                              color: Colors.white38, fontSize: 12)),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            if (selected != null && !same)
              TextButton(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: selected!.url));
                  // 记住这次的包选择,下次默认就是它
                  unawaited(state.repository
                      .setSetting('update_asset_name', selected!.name));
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

/// 缓存上限的人话标签(MB → GB)。
String _capLabel(int mb) => mb >= 1024
    ? '${(mb / 1024).toStringAsFixed(mb % 1024 == 0 ? 0 : 1)} GB'
    : '$mb MB';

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

/// 存储管理:体积一览 + 显式的清理按钮(用户要求:「我的」tab 下要有
/// 一个清空视频缓存的按钮,别藏在菜单里)。进页面异步量一次
/// (目录递归统计有成本,不做 build 里)。
class _StorageRow extends StatefulWidget {
  const _StorageRow({required this.state});
  final LibraryState state;

  @override
  State<_StorageRow> createState() => _StorageRowState();
}

class _StorageRowState extends State<_StorageRow> {
  int? _cacheBytes; // 整个 downloads/(含播放预缓存)
  int? _prefetchBytes; // 其中的播放预缓存部分
  int? _posterBytes;

  @override
  void initState() {
    super.initState();
    unawaited(_measure());
  }

  Future<void> _measure() async {
    final results = await Future.wait([
      DownloadManager.cacheSizeBytes(),
      DownloadManager.prefetchSizeBytes(),
      PosterCache.sizeBytes(),
    ]);
    if (!mounted) return;
    setState(() {
      _cacheBytes = results[0];
      _prefetchBytes = results[1];
      _posterBytes = results[2];
    });
  }

  static String _mb(int? bytes) =>
      bytes == null ? '统计中…' : '${(bytes / 1048576).toStringAsFixed(1)} MB';

  int? get _manualBytes {
    final c = _cacheBytes;
    final pf = _prefetchBytes;
    if (c == null || pf == null) return null;
    final v = c - pf;
    return v < 0 ? 0 : v;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const Icon(Icons.sd_storage_outlined, color: Colors.white54),
          title: const Text('存储占用', style: _titleStyle),
          subtitle: Text(
              '离线缓存 ${_mb(_manualBytes)} · 播放缓存 ${_mb(_prefetchBytes)} · 海报 ${_mb(_posterBytes)}',
              style: _subtitleStyle),
        ),
        const Divider(height: 1, color: Colors.white10),
        // 视频缓存清了就没了(要重新下载)—— 确认框;海报缓存随时
        // 可再生,直接清。
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const Icon(Icons.delete_sweep_outlined, color: Color(0xFFFF6B6B)),
          title: const Text('清空视频缓存',
              style: TextStyle(color: Color(0xFFFF6B6B), fontSize: 15)),
          subtitle: const Text('播放预缓存 + 手动下载的离线缓存,含库里的「离线缓存」条目',
              style: _subtitleStyle),
          onTap: () => unawaited(_clearVideoCache()),
        ),
        const Divider(height: 1, color: Colors.white10),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: const Icon(Icons.image_not_supported_outlined, color: Colors.white54),
          title: const Text('清空海报缓存', style: _titleStyle),
          subtitle: const Text('封面图缓存,清了下次加载自动重下', style: _subtitleStyle),
          onTap: () => unawaited(_clearPosters()),
        ),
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

  Future<void> _clearVideoCache() async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('清空视频缓存?'),
        content: Text(
            '正在播的这一集的预缓存(${_mb(_prefetchBytes)})、手动下载的离线缓存'
            '(${_mb(_manualBytes)})和库里的「离线缓存」条目会一起删除,'
            '想再看需要重新下载/重新缓存。收藏、观看进度和在线播放不受影响。',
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
    messenger.showSnackBar(const SnackBar(content: Text('视频缓存已清空')));
  }
}

/// 观看时长统计(kv 里的累计/本周秒数,播放页每分钟落一次)。
/// 异步读一次,不做 build 里。
class _WatchStatRow extends StatefulWidget {
  const _WatchStatRow({required this.repo});
  final Repository repo;

  @override
  State<_WatchStatRow> createState() => _WatchStatRowState();
}

class _WatchStatRowState extends State<_WatchStatRow> {
  int? _totalSecs;
  int? _weekSecs;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final t = int.tryParse(await widget.repo.getSetting('watch_total_secs') ?? '') ?? 0;
    final w = int.tryParse(await widget.repo.getSetting('watch_week_secs') ?? '') ?? 0;
    if (!mounted) return;
    setState(() {
      _totalSecs = t;
      _weekSecs = w;
    });
  }

  @override
  Widget build(BuildContext context) {
    final total = _totalSecs;
    final week = _weekSecs;
    final value = total == null
        ? '统计中…'
        : '累计 ${formatDuration(Duration(seconds: total))}'
            '(本周 ${formatDuration(Duration(seconds: week ?? 0))})';
    return _StatRow(label: '观看时长', value: value);
  }
}

/// 上次崩溃/异常(仅 kv 里最近一条):点开看全文,可复制给排障。
class _CrashRow extends StatefulWidget {
  const _CrashRow({required this.repo});
  final Repository repo;

  @override
  State<_CrashRow> createState() => _CrashRowState();
}

class _CrashRowState extends State<_CrashRow> {
  String? _crash;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final v = await widget.repo.getSetting('last_crash');
    if (!mounted) return;
    setState(() => _crash = (v == null || v.isEmpty) ? null : v);
  }

  @override
  Widget build(BuildContext context) {
    final c = _crash;
    if (c == null) return const SizedBox.shrink();
    final firstLine = c.split('\n').first;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      leading: const Icon(Icons.warning_amber_rounded, color: Color(0xFFFFB86B)),
      title: const Text('上次异常', style: _titleStyle),
      subtitle: Text(firstLine, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: _subtitleStyle),
      onTap: () async {
        // messenger 先取好:对话框 await 之后原 context 不保证还有效
        final messenger = ScaffoldMessenger.of(context);
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
            backgroundColor: kElevatedSurfaceColor,
            title: const Text('上次异常'),
            content: SingleChildScrollView(
              child: Text(c, style: const TextStyle(color: Colors.white54, fontSize: 12, height: 1.5)),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: c));
                  Navigator.of(ctx).pop();
                  messenger.showSnackBar(
                      const SnackBar(content: Text('已复制,发给排障的人')));
                },
                child: const Text('复制全文'),
              ),
              TextButton(
                onPressed: () async {
                  await widget.repo.setSetting('last_crash', '');
                  Navigator.of(ctx).pop();
                  await _load();
                },
                child: const Text('清除'),
              ),
            ],
          ),
        );
      },
    );
  }
}
