import 'dart:convert';
import 'dart:io';

import '../models/api_source.dart';
import 'schema_sniffer.dart';

class ApiResult {
  const ApiResult(this.items, {this.error});
  final List<UnifiedMedia> items;
  final String? error;
  bool get ok => error == null;
}

/// 自定义 API 源的 HTTP 层。
///
/// 这里刻意不做任何站点特化：只负责「把响应拿回来、解成 JSON、交给
/// [SchemaSniffer] 猜」。响应是 JSONP、带 BOM、或者前后有空白都尽量兼容，
/// 因为用户填进来的接口质量参差不齐。
class ApiClient {
  static const _kUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';

  /// GET 一个接口并解码成 JSON 结构。失败直接抛，调用方负责转成错误文案。
  static Future<Object?> fetchJson(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kUa);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
      req.followRedirects = true;
      req.maxRedirects = 5;
      final res = await req.close();
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      return jsonDecode(_normalize(text));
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

  /// 搜索。返回统一模型列表；认不出来就给一条能指导下一步的错误。
  static Future<ApiResult> search(ApiSourceConfig cfg, String baseUrl, String query) async {
    final url = cfg.buildSearchUrl(baseUrl, query);
    Object? json;
    try {
      json = await fetchJson(url);
    } on FormatException {
      return ApiResult(const [], error: '接口返回的不是 JSON（可能是 HTML 页面或 XML）。这个引擎只认 JSON。');
    } on SocketException catch (e) {
      return ApiResult(const [], error: '网络不可达：${e.message}');
    } on HttpException catch (e) {
      return ApiResult(const [], error: '请求失败：${e.message}');
    } catch (e) {
      return ApiResult(const [], error: '请求失败：$e');
    }

    final items = SchemaSniffer.findItems(json);
    final unified = <UnifiedMedia>[];
    for (var i = 0; i < items.length; i++) {
      final u = SchemaSniffer.toUnified(items[i], config: cfg, index: i);
      if (u != null) unified.add(u);
    }

    if (unified.isEmpty) {
      return ApiResult(
        const [],
        error: '接口有响应，但没认出一条媒体条目。'
            '返回结构可能太特殊，去源配置里用「手动映射」指定 title / plays 字段。',
      );
    }
    return ApiResult(unified);
  }

  /// 搜索结果没带播放地址时，用详情接口再取一次并合并进来。
  /// 任何一步失败都原样返回 [m]，让用户至少能看到标题。
  static Future<UnifiedMedia> detail(ApiSourceConfig cfg, String baseUrl, UnifiedMedia m) async {
    if (m.hasPlays) return m;
    final url = cfg.buildDetailUrl(baseUrl, m.id);
    if (url == null) return m;

    Object? json;
    try {
      json = await fetchJson(url);
    } catch (_) {
      return m;
    }

    final item = SchemaSniffer.firstItemLike(json);
    if (item == null) return m;

    final u = SchemaSniffer.toUnified(item, config: cfg);
    if (u == null || !u.hasPlays) return m;

    return m.copyWith(
      plays: u.plays,
      poster: u.poster ?? m.poster,
      group: u.group ?? m.group,
    );
  }
}
