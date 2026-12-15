import 'package:flutter/material.dart';

import '../core/llm_defaults.dart';
import '../core/theme.dart';
import '../data/llm_mapper.dart';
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
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.delete_forever, color: Color(0xFFFF6B6B)),
              title: const Text('清除全部数据',
                  style: TextStyle(color: Color(0xFFFF6B6B), fontSize: 15)),
              subtitle: const Text('删掉所有源、条目、收藏和观看进度', style: _subtitleStyle),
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
            const Divider(height: 1, color: Colors.white10),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.auto_awesome_outlined, color: Colors.white54),
              title: const Text('大模型映射（可选）', style: _titleStyle),
              subtitle: const Text('填你自己的接口 / 密钥 / 模型，源配置里就能一键猜字段路径',
                  style: _subtitleStyle),
              onTap: () => _llmConfig(context),
            ),
          ],
        ),

        const SizedBox(height: 20),
        _SectionLabel('关于'),
        _Card(
          children: const [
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

  /// 大模型映射的配置项，存本地 kv 表。密钥只落在这台设备的数据库里，
  /// 不进仓库、不进安装包。
  Future<void> _llmConfig(BuildContext context) async {
    final state = LibraryState.of(context, listen: false);
    final storedEndpoint = (await state.repository.getSetting('llm_endpoint') ?? '').trim();
    final storedKey = (await state.repository.getSetting('llm_key') ?? '').trim();
    final storedModel = (await state.repository.getSetting('llm_model') ?? '').trim();

    // 对话框显示「当前生效值」：kv 填过用 kv，没填回落到编译内置值
    final endpoint = TextEditingController(
        text: storedEndpoint.isNotEmpty ? storedEndpoint : LlmDefaults.endpoint);
    final key = TextEditingController(text: storedKey.isNotEmpty ? storedKey : LlmDefaults.apiKey);
    final model = TextEditingController(text: storedModel.isNotEmpty ? storedModel : LlmDefaults.model);
    var proto = LlmMapper.parseProtocol(await state.repository.getSetting('llm_protocol'));

    if (!context.mounted) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
          backgroundColor: kElevatedSurfaceColor,
          title: const Text('大模型映射'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<LlmProtocol>(
                value: proto,
                dropdownColor: kElevatedSurfaceColor,
                style: const TextStyle(color: Colors.white, fontSize: 14),
                decoration: const InputDecoration(labelText: '协议'),
                items: const [
                  DropdownMenuItem(value: LlmProtocol.auto, child: Text('自动（按地址判断）')),
                  DropdownMenuItem(value: LlmProtocol.openai, child: Text('OpenAI 兼容')),
                  DropdownMenuItem(value: LlmProtocol.anthropic, child: Text('Anthropic 兼容')),
                ],
                onChanged: (v) => setDialogState(() => proto = v ?? LlmProtocol.auto),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: endpoint,
                style: const TextStyle(color: Colors.white),
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  hintText: '接口地址',
                  helperText: 'OpenAI 填 …/chat/completions；Anthropic 填 base url，App 自己拼 /v1/messages',
                  helperMaxLines: 2,
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: key,
                obscureText: true,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(
                  hintText: 'API Key',
                  helperText: '只存本机数据库，不进源码和安装包',
                  helperMaxLines: 2,
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                controller: model,
                style: const TextStyle(color: Colors.white),
                decoration: const InputDecoration(hintText: '模型名'),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('保存')),
          ],
        ),
      ),
    );

    // 先取值再 dispose
    final e = endpoint.text.trim();
    final k = key.text.trim();
    final m = model.text.trim();
    final p = proto;
    endpoint.dispose();
    key.dispose();
    model.dispose();

    if (ok != true) return;
    await state.repository.setSetting('llm_endpoint', e);
    await state.repository.setSetting('llm_key', k);
    await state.repository.setSetting('llm_model', m);
    await state.repository.setSetting('llm_protocol', LlmMapper.protocolKey(p));
  }

  Future<void> _confirmWipe(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: kDialogRadius),
        backgroundColor: kElevatedSurfaceColor,
        title: const Text('清除全部数据？'),
        content: const Text('所有源、条目、收藏和观看进度都会被删除，无法恢复。',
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
    await state.wipeAll();
    messenger.showSnackBar(const SnackBar(content: Text('已清空')));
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
