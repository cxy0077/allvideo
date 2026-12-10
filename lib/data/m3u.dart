/// M3U / M3U8 / 纯 URL 列表解析器。
///
/// 支持的语法：
/// ```
/// #EXTM3U
/// #EXTINF:-1 tvg-id="cctv1" tvg-logo="https://x/logo.png" group-title="央视",CCTV-1 综合
/// #EXTVLCOPT:http-user-agent=Mozilla/5.0
/// #EXTVLCOPT:http-referrer=https://x.com
/// https://x.com/stream.m3u8
/// ```
/// 也支持没有任何 `#EXTINF` 的裸 URL 列表（一行一个），标题从文件名推。
library;

import '../core/format.dart';
import '../models/models.dart';

/// 解析出来的一条记录。还没落库，所以不带 id。
class ParsedEntry {
  const ParsedEntry({
    required this.url,
    required this.title,
    this.logo,
    this.group,
    this.durationHint = -1,
    this.headers = const {},
  });

  final String url;
  final String title;
  final String? logo;
  final String? group;
  final int durationHint;
  final Map<String, String> headers;
}

class M3uParseResult {
  const M3uParseResult(this.entries, {this.skipped = 0});
  final List<ParsedEntry> entries;
  final int skipped;
}

/// `key="value"` 形式的属性对。
final RegExp _attrRe = RegExp(r'([\w\-\.]+)\s*=\s*"([^"]*)"');

/// `#EXTVLCOPT:` / `#KODIPROP:` 里的 `http-xxx=yyy`。
final RegExp _optRe = RegExp(r'^(http-[\w\-]+)\s*=\s*(.*)$');

M3uParseResult parseM3u(String content) {
  final entries = <ParsedEntry>[];
  var skipped = 0;

  // 归一化换行，再按行扫。有些源用 \r\n，有些甚至只有 \r。
  final lines = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');

  String? pendingTitle;
  String? pendingLogo;
  String? pendingGroup;
  int pendingDuration = -1;
  Map<String, String> pendingHeaders = {};

  void resetPending() {
    pendingTitle = null;
    pendingLogo = null;
    pendingGroup = null;
    pendingDuration = -1;
    pendingHeaders = {};
  }

  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;

    if (line.startsWith('#')) {
      if (line.startsWith('#EXTINF:')) {
        final body = line.substring('#EXTINF:'.length);
        // 不能用 lastIndexOf(',') —— 标题里带逗号是常事（"第一季, 第二集"），
        // 也不能用 split(',') —— 属性值里带逗号同样常见（group-title="A,B"）。
        // 必须找第一个不在引号里的逗号。
        final comma = indexOfUnquotedComma(body);

        String attrsPart;
        String titlePart;
        if (comma >= 0) {
          attrsPart = body.substring(0, comma);
          titlePart = body.substring(comma + 1).trim();
        } else {
          attrsPart = body;
          titlePart = '';
        }

        pendingDuration = int.tryParse(attrsPart.split(' ').first) ?? -1;
        for (final m in _attrRe.allMatches(attrsPart)) {
          final key = m.group(1)!.toLowerCase();
          final value = m.group(2)!;
          switch (key) {
            case 'tvg-logo':
            case 'tvg-icon':
            case 'logo':
              if (value.isNotEmpty) pendingLogo = value;
              break;
            case 'group-title':
            case 'tvg-group':
              if (value.isNotEmpty) pendingGroup = value;
              break;
            case 'tvg-name':
              if (titlePart.isEmpty && value.isNotEmpty) pendingTitle = value;
              break;
          }
        }
        if (titlePart.isNotEmpty) pendingTitle = titlePart;
        continue;
      }

      if (line.startsWith('#EXTVLCOPT:') || line.startsWith('#KODIPROP:inputstream.')) {
        final colon = line.indexOf(':');
        final opt = line.substring(colon + 1).trim();
        final m = _optRe.firstMatch(opt);
        if (m != null) {
          pendingHeaders = {...pendingHeaders, _normalizeHeader(m.group(1)!): m.group(2)!.trim()};
        }
        continue;
      }

      // #EXTM3U / #EXTGRP / #EXT-X-* / 注释，全部忽略
      continue;
    }

    // 非注释行就是媒体地址
    if (!_looksLikeUri(line)) {
      skipped++;
      resetPending();
      continue;
    }

    final title = (pendingTitle != null && pendingTitle!.isNotEmpty)
        ? pendingTitle!
        : prettyTitle(line);

    entries.add(ParsedEntry(
      url: line,
      title: title,
      logo: pendingLogo,
      group: pendingGroup,
      durationHint: pendingDuration,
      headers: pendingHeaders.isEmpty ? const {} : Map.unmodifiable(pendingHeaders),
    ));
    resetPending();
  }

  return M3uParseResult(entries, skipped: skipped);
}

bool _looksLikeUri(String s) {
  if (s.contains('://')) return true;
  if (s.startsWith('/')) return true; // 本地绝对路径
  if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(s)) return true; // Windows 盘符
  return false;
}

/// `http-user-agent` -> `user-agent`，`http-referrer` -> `referrer`。
/// mpv 认的是后者这种写法。
String _normalizeHeader(String key) {
  var k = key.toLowerCase();
  if (k.startsWith('http-')) k = k.substring(5);
  if (k == 'referer') k = 'referrer';
  return k;
}
