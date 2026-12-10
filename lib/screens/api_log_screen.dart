import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme.dart';
import '../data/api_log.dart';
import '../widgets/media_card.dart';

/// 接口调试日志（vConsole 的等价物）。
///
/// 只展示本 App 自己发出的请求：URL、状态码、耗时、sniffer 认出了几条、
/// 以及原始响应体。配源时对着它填「手动映射」的两个路径。
class ApiLogScreen extends StatelessWidget {
  const ApiLogScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('接口调试日志'),
        actions: [
          IconButton(
            tooltip: '清空',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () => ApiLog.instance.clear(),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: ApiLog.instance,
        builder: (context, _) {
          final entries = ApiLog.instance.entries;
          if (entries.isEmpty) {
            return const EmptyState(
              icon: Icons.bug_report_outlined,
              title: '还没有请求记录',
              hint: '去「浏览」页搜一次，这里的每一条请求都会留下\nURL、状态码、耗时和原始返回',
            );
          }
          return ListView.separated(
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: entries.length,
            separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white10, indent: 62),
            itemBuilder: (_, i) {
              final e = entries[i];
              return ListTile(
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => _ApiLogDetail(entry: e)),
                ),
                leading: Icon(
                  e.ok
                      ? (e.purpose == ApiLogPurpose.search ? Icons.search : Icons.article_outlined)
                      : Icons.error_outline,
                  color: e.ok ? Colors.white54 : const Color(0xFFFF6B6B),
                ),
                title: Text(
                  e.sourceName ?? Uri.tryParse(e.url)?.host ?? e.url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
                subtitle: Text(
                  e.ok
                      ? '${_hhmmss(e.at)} · ${e.elapsed.inMilliseconds}ms · '
                          'HTTP ${e.statusCode} · 认出 ${e.itemsFound} 条'
                      : '${_hhmmss(e.at)} · ${e.error}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: e.ok ? Colors.white38 : const Color(0xFFFF8A8A),
                  ),
                ),
                trailing: e.ok
                    ? Text('${e.itemsFound}',
                        style: const TextStyle(color: Color(0xFF9C8FFF), fontSize: 15, fontWeight: FontWeight.w700))
                    : null,
              );
            },
          );
        },
      ),
    );
  }

  static String _hhmmss(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
}

class _ApiLogDetail extends StatelessWidget {
  const _ApiLogDetail({required this.entry});
  final ApiLogEntry entry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          entry.purpose == ApiLogPurpose.search ? '搜索请求' : '详情请求',
          style: const TextStyle(fontSize: 17),
        ),
        actions: [
          if (entry.rawBody != null)
            IconButton(
              tooltip: '复制原始返回',
              icon: const Icon(Icons.copy_all_outlined),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: entry.rawBody!));
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制')));
              },
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          _label('URL'),
          SelectableText(entry.url, style: const TextStyle(color: Colors.white70, fontSize: 12, height: 1.5)),
          const SizedBox(height: 14),
          _label('状态'),
          Text(
            entry.ok
                ? 'HTTP ${entry.statusCode} · ${entry.elapsed.inMilliseconds}ms'
                    '${entry.truncated ? ' · 响应体过大已截断' : ''}'
                : '失败：${entry.error}',
            style: TextStyle(
              color: entry.ok ? Colors.white70 : const Color(0xFFFF8A8A),
              fontSize: 12.5,
            ),
          ),
          if (entry.titles.isNotEmpty) ...[
            const SizedBox(height: 14),
            _label('识别出的${entry.purpose == ApiLogPurpose.search ? '条目' : '播放地址'}（前 ${entry.titles.length} 条）'),
            for (final t in entry.titles)
              Padding(
                padding: const EdgeInsets.only(left: 8, bottom: 2),
                child: Text('· $t', style: const TextStyle(color: Colors.white54, fontSize: 12)),
              ),
          ],
          if (entry.rawBody != null) ...[
            const SizedBox(height: 14),
            _label('原始返回'),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: kElevatedSurfaceColor, borderRadius: kCardRadius),
              child: SelectableText(
                _pretty(entry.rawBody!),
                style: const TextStyle(color: Colors.white70, fontSize: 11, height: 1.45, fontFamily: 'monospace'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _label(String s) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(s.toUpperCase(),
            style: const TextStyle(color: Color(0xFF9C8FFF), fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 1.1)),
      );

  /// 能解成 JSON 就缩进美化，解不成（截断了 / 不是 JSON）就原样给。
  static String _pretty(String raw) {
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } catch (_) {
      return raw;
    }
  }
}
