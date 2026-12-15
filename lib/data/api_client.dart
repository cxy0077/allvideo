import 'dart:convert';
import 'dart:io';

import '../models/api_source.dart';
import 'api_log.dart';
import 'schema_sniffer.dart';

class ApiResult {
  const ApiResult(this.items, {this.error});
  final List<UnifiedMedia> items;
  final String? error;
  bool get ok => error == null;
}

class _Fetched {
  const _Fetched({
    required this.json,
    required this.raw,
    required this.text,
    required this.statusCode,
    required this.truncated,
  });
  final Object? json;

  /// 截断副本（最多 [ApiLog.maxBodyChars] 字符），只用于日志展示。
  final String raw;

  /// 完整响应文本。任何要「解析内容」的调用方都必须用这个。
  final String text;
  final int statusCode;
  final bool truncated;
}

/// 自定义 API 源的 HTTP 层。
///
/// 不做任何站点特化：只负责「把响应拿回来、解成 JSON、交给 [SchemaSniffer] 猜」。
/// 每次请求都会记进 [ApiLog]（设置里的「接口调试日志」能看到原始返回），
/// 方便配源时对着响应填手动映射。
class ApiClient {
  static const _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  static Future<_Fetched> _fetch(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kUa);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
      req.followRedirects = true;
      req.maxRedirects = 5;
      final res = await req.close();
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      final truncated = text.length > ApiLog.maxBodyChars;
      // 存截断副本用于展示，解码用全文 —— 截断处很可能砍在 token 中间
      final raw = truncated ? '${text.substring(0, ApiLog.maxBodyChars)}\n…（已截断）' : text;
      return _Fetched(
        json: jsonDecode(_normalize(text)),
        raw: raw,
        text: text,
        statusCode: res.statusCode,
        truncated: truncated,
      );
    } finally {
      client.close(force: true);
    }
  }

  /// 去掉 BOM / 首尾空白，并把 JSONP（`cb({...})`）剥成纯 JSON。
  static String _normalize(String raw) {
    var t = raw.trim();
    if (t.startsWith('﻿')) t = t.substring(1);
    if (t.startsWith('{') || t.startsWith('[')) return t;

    final m = RegExp(r'^[A-Za-z_$][\w$]*\s*\(').firstMatch(t);
    if (m != null) {
      t = t.substring(m.end).trim();
      if (t.endsWith(';')) t = t.substring(0, t.length - 1).trim();
      if (t.endsWith(')')) t = t.substring(0, t.length - 1).trim();
      return t;
    }
    return t;
  }

  /// 取完整响应文本，用于「智能映射」喂大模型、订阅导入等需要全文的场景。
  /// 注意不能返回 [ApiLog] 用的截断副本 —— TVBox 配置动辄超过 20KB，
  /// 截断的 JSON 解析必然失败。失败返回 null。
  ///
  /// 整体超时 25s：_fetch 只有「连接」超时，慢响应体会把调用方无限挂住
  /// （订阅拉取卡住表现为 SnackBar 一直转圈不结束）。
  static Future<String?> fetchRaw(String url) async {
    try {
      final f = await _fetch(url).timeout(const Duration(seconds: 25));
      return f.text;
    } catch (_) {
      return null;
    }
  }

  static String _messageFor(Object e) {
    if (e is FormatException) {
      return '接口返回的不是 JSON（可能是 HTML 页面或 XML）。这个引擎只认 JSON。';
    }
    if (e is SocketException) return '网络不可达：${e.message}';
    if (e is HttpException) return '请求失败：${e.message}';
    return '请求失败：$e';
  }

  /// 搜索。返回统一模型列表；认不出来就给一条能指导下一步的错误。
  static Future<ApiResult> search(
    ApiSourceConfig cfg,
    String baseUrl,
    String query, {
    String? sourceName,
  }) async {
    final url = cfg.buildSearchUrl(baseUrl, query);
    final sw = Stopwatch()..start();

    _Fetched? fetched;
    Object? caught;
    try {
      fetched = await _fetch(url);
    } catch (e) {
      caught = e;
    }
    sw.stop();

    if (caught != null) {
      ApiLog.instance.add(ApiLogEntry(
        at: DateTime.now(),
        url: url,
        purpose: ApiLogPurpose.search,
        sourceName: sourceName,
        elapsed: sw.elapsed,
        error: '$caught',
      ));
      return ApiResult(const [], error: _messageFor(caught));
    }

    final f = fetched!;
    final items = SchemaSniffer.findItems(f.json);
    final unified = <UnifiedMedia>[];
    for (var i = 0; i < items.length; i++) {
      final u = SchemaSniffer.toUnified(items[i], config: cfg, index: i);
      if (u != null) unified.add(u);
    }

    ApiLog.instance.add(ApiLogEntry(
      at: DateTime.now(),
      url: url,
      purpose: ApiLogPurpose.search,
      sourceName: sourceName,
      statusCode: f.statusCode,
      elapsed: sw.elapsed,
      rawBody: f.raw,
      truncated: f.truncated,
      itemsFound: unified.length,
      titles: unified.take(10).map((e) => e.title).toList(),
    ));

    if (unified.isEmpty) {
      return ApiResult(
        const [],
        error: '接口有响应，但没认出一条媒体条目。返回结构可能太特殊，'
            '去源配置里用「手动映射」指定 title / plays 字段。'
            '原始返回在 设置 → 接口调试日志 里看。',
      );
    }
    return ApiResult(unified);
  }

  /// 搜索结果没带播放地址时，用详情接口再取一次并合并进来。
  /// 任何一步失败都原样返回 [m]，让用户至少能看到标题。
  static Future<UnifiedMedia> detail(
    ApiSourceConfig cfg,
    String baseUrl,
    UnifiedMedia m, {
    String? sourceName,
  }) async {
    if (m.hasPlays) return m;
    final url = cfg.buildDetailUrl(baseUrl, m.id);
    if (url == null) return m;

    final sw = Stopwatch()..start();
    _Fetched? fetched;
    Object? caught;
    try {
      fetched = await _fetch(url);
    } catch (e) {
      caught = e;
    }
    sw.stop();

    if (caught != null) {
      ApiLog.instance.add(ApiLogEntry(
        at: DateTime.now(),
        url: url,
        purpose: ApiLogPurpose.detail,
        sourceName: sourceName,
        elapsed: sw.elapsed,
        error: '$caught',
      ));
      return m;
    }

    final f = fetched!;
    final item = SchemaSniffer.firstItemLike(f.json);
    final u = item == null ? null : SchemaSniffer.toUnified(item, config: cfg);

    ApiLog.instance.add(ApiLogEntry(
      at: DateTime.now(),
      url: url,
      purpose: ApiLogPurpose.detail,
      sourceName: sourceName,
      statusCode: f.statusCode,
      elapsed: sw.elapsed,
      rawBody: f.raw,
      truncated: f.truncated,
      itemsFound: u != null && u.hasPlays ? u.plays.length : 0,
      titles: u != null && u.hasPlays ? u.plays.map((e) => e.label).toList() : const [],
    ));

    if (u == null || !u.hasPlays) return m;

    return m.copyWith(
      plays: u.plays,
      poster: u.poster ?? m.poster,
      group: u.group ?? m.group,
    );
  }
}
