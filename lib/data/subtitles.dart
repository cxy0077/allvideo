/// 在线字幕：按片名搜索（OpenSubtitles 免 key + assrt 可选 token）、
/// 下载到本地 subs/ 目录，交给播放页 setSubtitleTrack 加载进 mpv。
///
/// === 实测接口事实（2026-12-15 大陆企业网 curl 实测）===
///
/// 【OpenSubtitles 旧版 REST —— 免 key，首选】
/// - 搜索: GET https://rest.opensubtitles.org/search/query-<URL编码关键词>/sublanguageid-chi
///   - 必须 follow 302（query 会被服务端规范化成小写+加号后跳转，
///     Dart HttpClient 默认跟随重定向，别关）。普通浏览器 UA 即可，无鉴权头。
///   - 响应 = JSON 数组，每项字段全是字符串：IDSubtitleFile（下载用）、
///     SubFileName、SubFormat（srt/ass/ssa）、SubLanguageID（chi）、
///     SubDownloadsCnt、SubRating、MovieName、MovieYear、MovieReleaseName、
///     SubBad（'0' = 正常）。
///   - 实测大坑：中文关键词几乎搜不到（全文索引建在英文字段上），
///     必须英文片名/拼音 —— 这就是播放页「AI 译名」按钮存在的理由。
/// - 下载: GET https://dl.opensubtitles.org/en/download/subencodingutf8/file/<IDSubtitleFile>
///   - 直链、无鉴权；返回 UTF-8（带 BOM）的单文件 .srt/.ass 文本，
///     不是 zip 也不是 gzip，直接落盘即可。别用不带 subencodingutf8 的
///     老路径（可能返回 gzip）。
///
/// 【assrt —— 可选，用户自填免费 token，中文/国产剧覆盖最好】
/// - token 存 kv 'assrt_token'（为空则整个 assrt 源不参与搜索）。
/// - 搜索: GET https://api.assrt.net/v1/sub/search?token=TOKEN&q=<关键词>&cnt=15&pos=0
///   - q 最短 3 字符，不足则跳过 assrt。响应 sub.subs[] 每项：id、
///     native_name（片名）、videoname、subtype（如 'Subrip(srt)'）、
///     lang.desc / lang.langlist（语言）、upload_time、vote_score、
///     release_site（字幕组）。
///   - 无 token 返回 {status:20001}；超限 30900（20 次/分钟）——
///     错误码要认出来翻译成可读提示。
/// - 详情+下载: GET https://api.assrt.net/v1/sub/detail?token=TOKEN&id=ID
///   → subs[0].filelist[] {f: 文件名, s: 大小, url: onthefly 单文件直链}。
///   onthefly 是服务端已解包的直链，优先用它避开 rar；filelist 为空或
///   没有可用单文件（后缀不是 srt/ass/ssa）时跳过该条 —— rar 纯 Dart
///   解不了，项目又禁止新增依赖。下载 url 有时效，拿到立即下载别缓存。
///   - assrt 文件可能是 GBK 编码：这里不转码原样落盘，mpv 的
///     --sub-codepage 默认自动探测；个别乱码属可接受的已知限制。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 一条在线字幕搜索结果。
class SubtitleResult {
  const SubtitleResult({
    required this.provider,
    required this.id,
    required this.fileName,
    required this.format,
    required this.language,
    required this.downloads,
    this.rating,
    this.year,
    this.extra,
  });

  /// 数据源：'os' = OpenSubtitles，'assrt' = assrt.net。
  final String provider;

  /// 源内用于下载/查详情的 id：OS 是 IDSubtitleFile，assrt 是 sub id。
  final String id;

  /// 展示用文件名。OS 是 SubFileName；assrt 搜索阶段拿不到真实文件名，
  /// 先用 native_name（片名），下载时再从 detail 的 filelist 里取。
  final String fileName;

  /// srt / ass / ssa / unknown（unknown 落盘时按 srt 兜底）。
  final String format;

  /// 语言描述：OS 是 SubLanguageID（chi/zho），assrt 是 lang.desc（简体中文…）。
  final String language;

  /// OS 下载次数；assrt 没有该字段，恒 0（排序用 [rating] 即 vote_score）。
  final int downloads;

  /// OS 是 SubRating，assrt 是 vote_score。拿不到 / 为 0 时是 null。
  final double? rating;

  /// 年份（OS 的 MovieYear），assrt 搜索结果里没有，为 null。
  final String? year;

  /// 补充展示信息：OS 是 MovieReleaseName；assrt 是「字幕组 · videoname」。
  final String? extra;
}

/// 搜索/解析的返回值：结果 + 可选的可读错误。
///
/// 双数据源各自失败互不连坐：一边挂了另一边照常返回，error 只是把出了
/// 什么问题带出来；全部为空时 UI 靠 error 区分「真没结果」和「网络挂了」。
class SubtitleSearchResult {
  const SubtitleSearchResult({this.items = const [], this.error});

  final List<SubtitleResult> items;
  final String? error;
}

/// assrt 详情里的一个可用「单文件字幕」（onthefly 直链，服务端已解包）。
class AssrtFile {
  const AssrtFile({required this.url, required this.fileName});

  final String url;
  final String fileName;
}

/// 落盘文件名（不含扩展名）的最大长度，超长标题截断，防路径超限。
const int kMaxSubtitleFileNameLength = 80;

/// 认得的字幕格式。不在这个集合里的一律按 unknown 处理，落盘用 srt 兜底
/// —— mpv 实际按内容识别格式，扩展名只是提示。
const Set<String> _kSubFormats = {'srt', 'ass', 'ssa'};

/// 在线字幕搜索 / 下载。全静态、无实例状态，播放页直接调用。
class SubtitleRepo {
  SubtitleRepo._();

  /// 单次 HTTP 超时。字幕接口都是小响应，15s 足够且不至于卡死 UI。
  static const kTimeout = Duration(seconds: 15);

  /// 普通浏览器 UA 即可（实测 OS 旧 REST 无鉴权头要求）。
  static const _kUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36';

  static const _kOsSearchBase = 'https://rest.opensubtitles.org/search';
  static const _kOsDownloadBase =
      'https://dl.opensubtitles.org/en/download/subencodingutf8/file';
  static const _kAssrtApiBase = 'https://api.assrt.net/v1/sub';

  /// 按片名搜索字幕。
  ///
  /// - OS 必搜；[assrtToken] 非空且 query >= 3 字符时并发搜 assrt
  ///   （assrt 的 q 最短 3 字符，更短必被拒，不发无谓请求）。
  /// - 两边各自 catch，一边挂不影响另一边。
  /// - 合并顺序：OS 在前（按 downloads 降序）、assrt 在后（按 vote_score 降序），
  ///   各自内部已排好。
  static Future<SubtitleSearchResult> search(String query, {String? assrtToken}) async {
    final q = query.trim();
    if (q.isEmpty) return const SubtitleSearchResult();

    final token = (assrtToken ?? '').trim();
    final useAssrt = token.isNotEmpty && q.length >= 3;

    final results = await Future.wait([
      _searchOs(q),
      if (useAssrt) _searchAssrt(q, token) else Future.value(const SubtitleSearchResult()),
    ]);
    final os = results[0];
    final ar = results[1];

    final errors = <String>[
      if (os.error != null) os.error!,
      if (ar.error != null) ar.error!,
    ];
    return SubtitleSearchResult(
      items: [...os.items, ...ar.items],
      error: errors.isEmpty ? null : errors.join('；'),
    );
  }

  /// 下载字幕写入本地字幕目录，返回绝对路径；任何失败返回 null，不抛。
  ///
  /// 目录 = getApplicationSupportDirectory()/subs/（不存在就建）；
  /// 文件名 = provider_id_净化后的原名.ext（[sanitizeFileName] 净化，
  /// ext 取 format 或从文件名尾部解析，认不出默认 srt）。
  static Future<String?> download(SubtitleResult r, {String? assrtToken}) async {
    try {
      List<int>? bytes;
      var nameHint = r.fileName;

      if (r.provider == 'assrt') {
        final token = (assrtToken ?? '').trim();
        if (token.isEmpty) return null;
        final detail = await _getText('$_kAssrtApiBase/detail'
            '?token=${Uri.encodeComponent(token)}&id=${Uri.encodeComponent(r.id)}');
        if (detail == null) return null;
        // filelist 为空或只有 rar 等压缩包时拿不到可用单文件：
        // 纯 Dart 解不了 rar（项目禁止新增解压依赖），只能跳过
        final file = parseAssrtDetail(detail);
        if (file == null) return null;
        // onthefly 直链有时效：拿到立即下载，绝不缓存 url
        bytes = await _getBytes(file.url);
        if (file.fileName.isNotEmpty) nameHint = file.fileName;
      } else {
        // subencodingutf8 路径返回的是 UTF-8（带 BOM）纯文本，
        // 不是 gzip/zip，字节原样落盘即可
        bytes = await _getBytes('$_kOsDownloadBase/${Uri.encodeComponent(r.id)}');
      }
      if (bytes == null || bytes.isEmpty) return null;

      final dir = Directory(p.join((await getApplicationSupportDirectory()).path, 'subs'));
      await dir.create(recursive: true);
      final ext = _extensionFor(r.format, nameHint);
      final base = sanitizeFileName('${r.provider}_${r.id}_${_stripExtension(nameHint)}');
      final dest = p.join(dir.path, '$base.$ext');
      // 同名直接覆盖：同一 provider+id 的内容不会变，覆盖还能自然去重
      await File(dest).writeAsBytes(bytes, flush: true);
      return dest;
    } catch (_) {
      // 网络异常 / 磁盘满 / 目录不可用统一当失败，UI 提示即可
      return null;
    }
  }

  // ------------------------------------------------------------------ HTTP

  /// GET 拉文本（UTF-8，坏字节容忍）。超时 / 非 200 / 网络异常返回 null。
  static Future<String?> _getText(String url) async {
    final bytes = await _getBytes(url);
    if (bytes == null) return null;
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// GET 拉字节的唯一通道：带浏览器 UA、15s 超时、跟随重定向
  /// （OS 搜索会 302 到「小写+加号」规范化地址，必须跟随），非 200 当失败。
  static Future<List<int>?> _getBytes(String url) async {
    final client = HttpClient()..connectionTimeout = kTimeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, _kUa);
      req.followRedirects = true;
      req.maxRedirects = 5;
      final res = await req.close().timeout(kTimeout);
      if (res.statusCode != 200) return null;
      final out = <int>[];
      await for (final chunk in res) {
        out.addAll(chunk);
      }
      return out;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<SubtitleSearchResult> _searchOs(String q) async {
    try {
      // query 编进 path（旧 REST 的怪癖）；302 交给 _getBytes 默认跟随
      final body = await _getText(
          '$_kOsSearchBase/query-${Uri.encodeComponent(q)}/sublanguageid-chi');
      if (body == null) {
        return const SubtitleSearchResult(error: 'OpenSubtitles：请求失败或超时');
      }
      return SubtitleSearchResult(items: parseOsSearch(body));
    } catch (_) {
      return const SubtitleSearchResult(error: 'OpenSubtitles：请求异常');
    }
  }

  static Future<SubtitleSearchResult> _searchAssrt(String q, String token) async {
    try {
      final body = await _getText('$_kAssrtApiBase/search'
          '?token=${Uri.encodeComponent(token)}'
          '&q=${Uri.encodeComponent(q)}&cnt=15&pos=0');
      if (body == null) {
        return const SubtitleSearchResult(error: 'assrt：请求失败或超时');
      }
      return parseAssrtSearch(body);
    } catch (_) {
      return const SubtitleSearchResult(error: 'assrt：请求异常');
    }
  }
}

// ------------------------------------------------------------------ 纯解析
// 下面全是无副作用的纯函数，独立公开方便单测（test/subtitles_test.dart）。

/// 解析 OS 旧 REST 搜索响应（JSON 数组，字段全是字符串）。
///
/// 过滤 SubBad != '0'（被标记的坏字幕）和非中文（SubLanguageID 不以
/// chi/zho 开头）的条目，按 SubDownloadsCnt 降序（坏值当 0，沉底不丢）。
/// 坏 JSON / 形状不对返回空列表，不抛。
List<SubtitleResult> parseOsSearch(String body) {
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return const [];
  }
  if (decoded is! List) return const [];

  final out = <SubtitleResult>[];
  for (final e in decoded) {
    if (e is! Map) continue;
    if ((e['SubBad'] ?? '0').toString() != '0') continue;
    final langId = (e['SubLanguageID'] ?? '').toString().trim();
    final lang = langId.toLowerCase();
    if (!lang.startsWith('chi') && !lang.startsWith('zho')) continue;

    final id = (e['IDSubtitleFile'] ?? '').toString().trim();
    if (id.isEmpty) continue; // 没 id 下载不了，不如不展示

    final year = (e['MovieYear'] ?? '').toString().trim();
    final extra = (e['MovieReleaseName'] ?? '').toString().trim();
    out.add(SubtitleResult(
      provider: 'os',
      id: id,
      fileName: (e['SubFileName'] ?? '').toString().trim(),
      format: _knownFormat((e['SubFormat'] ?? '').toString()),
      language: langId,
      downloads: int.tryParse((e['SubDownloadsCnt'] ?? '').toString()) ?? 0,
      rating: double.tryParse((e['SubRating'] ?? '').toString()),
      year: year.isEmpty ? null : year,
      extra: extra.isEmpty ? null : extra,
    ));
  }
  out.sort((a, b) => b.downloads.compareTo(a.downloads));
  return out;
}

/// 解析 assrt 搜索响应。
///
/// status != 200 时翻译成可读错误：20001 = token 缺失/无效，
/// 30900 = 触发频率限制（20 次/分钟）。正常时过滤语言（desc 含
/// 简/中/繁/双语，或 langlist 含 chi/zh 前缀），按 vote_score 降序。
SubtitleSearchResult parseAssrtSearch(String body) {
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return const SubtitleSearchResult(error: 'assrt：响应不是 JSON');
  }
  if (decoded is! Map) {
    return const SubtitleSearchResult(error: 'assrt：响应形状不对');
  }

  final status = _toInt(decoded['status']);
  if (status != null && status != 200) {
    if (status == 20001) {
      return const SubtitleSearchResult(error: 'assrt：token 未配置或无效');
    }
    if (status == 30900) {
      return const SubtitleSearchResult(error: 'assrt：请求太频繁（20 次/分钟），稍后再试');
    }
    return SubtitleSearchResult(error: 'assrt：接口返回状态 $status');
  }

  final sub = decoded['sub'];
  final subs = sub is Map ? sub['subs'] : null;
  if (subs is! List) return const SubtitleSearchResult();

  final out = <SubtitleResult>[];
  for (final e in subs) {
    if (e is! Map) continue;
    final id = (e['id'] ?? '').toString().trim();
    if (id.isEmpty) continue;
    if (!_assrtLangOk(e['lang'])) continue;

    final native = (e['native_name'] ?? '').toString().trim();
    final videoname = (e['videoname'] ?? '').toString().trim();
    final site = (e['release_site'] ?? '').toString().trim();
    final vote = _toDouble(e['vote_score']);
    final lang = e['lang'];
    final desc = lang is Map ? (lang['desc'] ?? '').toString().trim() : '';
    final extraParts = <String>[
      if (site.isNotEmpty) site,
      if (videoname.isNotEmpty) videoname,
    ];

    out.add(SubtitleResult(
      provider: 'assrt',
      id: id,
      fileName: native.isNotEmpty ? native : videoname,
      format: _formatFromSubtype((e['subtype'] ?? '').toString()),
      language: desc,
      downloads: 0, // assrt 没有下载次数字段，排序靠 vote_score
      rating: vote > 0 ? vote : null,
      extra: extraParts.isEmpty ? null : extraParts.join(' · '),
    ));
  }
  out.sort((a, b) => (b.rating ?? 0).compareTo(a.rating ?? 0));
  return SubtitleSearchResult(items: out);
}

/// 解析 assrt 详情响应，取 subs[0].filelist 里第一个可用的「单文件直链」
/// （f 的后缀是 srt/ass/ssa 且 url 非空）。
///
/// onthefly url 是服务端解包后的单文件，优先用它避开 rar；filelist 为空、
/// 只有压缩包或形状不对都返回 null（调用方跳过该条）。
AssrtFile? parseAssrtDetail(String body) {
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final status = _toInt(decoded['status']);
  if (status != null && status != 200) return null;

  final sub = decoded['sub'];
  if (sub is! Map) return null;
  final subs = sub['subs'];
  if (subs is! List || subs.isEmpty) return null;
  final first = subs.first;
  if (first is! Map) return null;
  final filelist = first['filelist'];
  if (filelist is! List) return null;

  for (final f in filelist) {
    if (f is! Map) continue;
    final url = (f['url'] ?? '').toString().trim();
    final name = (f['f'] ?? '').toString().trim();
    if (url.isEmpty || name.isEmpty) continue;
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) continue;
    if (!_kSubFormats.contains(name.substring(dot + 1).toLowerCase())) continue;
    return AssrtFile(url: url, fileName: name);
  }
  return null;
}

/// 净化成本地合法文件名：Windows 非法字符 `\/:*?"<>|` 与控制字符换成空格、
/// 连续空白折叠、超长截断到 [kMaxSubtitleFileNameLength]、去掉结尾的点/空格
/// （Windows 不允许以它们结尾）。结果为空时兜底 'subtitle'。
String sanitizeFileName(String raw) {
  var s = raw
      .replaceAll(RegExp(r'''[\\/:*?"<>|]'''), ' ')
      .replaceAll(RegExp(r'''[\x00-\x1f\x7f]'''), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (s.length > kMaxSubtitleFileNameLength) {
    s = s.substring(0, kMaxSubtitleFileNameLength).trim();
  }
  while (s.endsWith('.') || s.endsWith(' ')) {
    s = s.substring(0, s.length - 1);
  }
  return s.isEmpty ? 'subtitle' : s;
}

/// assrt 语言过滤：desc 含 简/中/繁/双语，或 langlist（实测可能是
/// map（语言码做键）也可能是数组）里有 chi / zh 前缀的项。
bool _assrtLangOk(Object? lang) {
  if (lang is! Map) return false;
  final desc = (lang['desc'] ?? '').toString();
  if (desc.contains('简') || desc.contains('中') ||
      desc.contains('繁') || desc.contains('双语')) {
    return true;
  }
  final list = lang['langlist'];
  final Iterable<Object?> codes = list is List
      ? list
      : (list is Map ? list.keys : const []);
  for (final c in codes) {
    final s = c.toString().toLowerCase();
    if (s.startsWith('chi') || s.startsWith('zh')) return true;
  }
  return false;
}

/// assrt 的 subtype 形如 'Subrip(srt)' / 'Advanced Sub Station Alpha(ssa)'，
/// 按子串识别。注意先判 ssa 再判 ass —— 'ssa' 不包含 'ass'，但顺序反了
/// 也不会错，这里保持从具体到一般的习惯写法。
String _formatFromSubtype(String subtype) {
  final s = subtype.toLowerCase();
  if (s.contains('srt')) return 'srt';
  if (s.contains('ssa')) return 'ssa';
  if (s.contains('ass')) return 'ass';
  return 'unknown';
}

String _knownFormat(String raw) {
  final f = raw.trim().toLowerCase();
  return _kSubFormats.contains(f) ? f : 'unknown';
}

/// 落盘扩展名：format 认得就用它，否则看文件名尾部，再认不出默认 srt。
String _extensionFor(String format, String fileName) {
  if (_kSubFormats.contains(format)) return format;
  final dot = fileName.lastIndexOf('.');
  if (dot >= 0 && dot < fileName.length - 1) {
    final ext = fileName.substring(dot + 1).toLowerCase();
    if (_kSubFormats.contains(ext)) return ext;
  }
  return 'srt';
}

/// 去掉结尾的字幕扩展名（只认 srt/ass/ssa，'xxx.2019' 这种点分名不动），
/// 免得落盘文件名出现 'a.srt.srt'。
String _stripExtension(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return name;
  final ext = name.substring(dot + 1).toLowerCase();
  return _kSubFormats.contains(ext) ? name.substring(0, dot) : name;
}

int? _toInt(Object? v) {
  if (v is num) return v.toInt();
  return int.tryParse(v?.toString() ?? '');
}

double _toDouble(Object? v) {
  if (v is num) return v.toDouble();
  return double.tryParse(v?.toString() ?? '') ?? 0;
}
