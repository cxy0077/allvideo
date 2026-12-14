import 'dart:convert';
import 'dart:io';

/// 用用户自备的大模型接口，把一份样例响应猜成字段映射。
///
/// endpoint / 密钥 / 模型名全部由用户在设置里填，App 不内置任何默认 endpoint，
/// 也不内置任何站点知识。模型给的只是「建议」：结果先填进源配置表单，
/// 用户过目、保存之后才生效。
class LlmMapper {
  static const _allowedKeys = ['title', 'id', 'poster', 'group', 'plays'];

  /// 返回白名单内的字段路径映射；拿不到就返回 null。
  static Future<Map<String, String>?> suggest({
    required String endpoint,
    required String apiKey,
    required String model,
    required String sampleJson,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      final req = await client.postUrl(Uri.parse(endpoint));
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      if (apiKey.trim().isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${apiKey.trim()}');
      }
      req.add(utf8.encode(jsonEncode({
        'model': model,
        'temperature': 0,
        'messages': [
          {'role': 'system', 'content': _kSystem},
          {'role': 'user', 'content': '$_kUserHead\n$sampleJson'},
        ],
      })));
      final res = await req.close();
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      return parseReply(text);
    } finally {
      client.close(force: true);
    }
  }

  /// 从 chat completions 响应里取出 content，剥掉代码围栏和废话，
  /// 只保留白名单键。单独抽出来是为了能单测。
  static Map<String, String>? parseReply(String text) {
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;

    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    final message = first['message'];
    if (message is! Map) return null;
    var content = (message['content'] ?? '').toString().trim();
    if (content.isEmpty) return null;

    // 剥 ```json ... ``` 围栏
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(content);
    if (fence != null) content = fence.group(1)!.trim();

    // 有些模型前后还带废话，取第一个 { 到最后一个 }
    final start = content.indexOf('{');
    final end = content.lastIndexOf('}');
    if (start < 0 || end <= start) return null;

    Object? obj;
    try {
      obj = jsonDecode(content.substring(start, end + 1));
    } catch (_) {
      return null;
    }
    if (obj is! Map) return null;

    final out = <String, String>{};
    for (final k in _allowedKeys) {
      final v = obj[k];
      if (v is String && v.trim().isNotEmpty) out[k] = v.trim();
    }
    return out.isEmpty ? null : out;
  }

  static const _kSystem = 'You map JSON responses of media search APIs onto a fixed schema. '
      'Reply with ONLY a JSON object. No prose, no code fences.';

  static const _kUserHead = '''
Below is the (possibly truncated) JSON response of a media search API.
Return dot-paths (for example: data.name, sources[0].u) RELATIVE TO ONE ITEM OBJECT inside the result array, for these keys only: title, id, poster, group, plays. Omit any key you cannot find.''';
}
