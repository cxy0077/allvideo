import 'dart:convert';
import 'dart:io';

enum LlmProtocol { auto, openai, anthropic }

/// 用用户自备的大模型接口，把一份样例响应猜成字段映射。
///
/// endpoint / 密钥 / 模型名全部由用户在设置里填，App 不内置任何 endpoint 或密钥，
/// 也不内置任何站点知识。模型给的只是「建议」：结果先填进源配置表单，
/// 用户过目、保存之后才生效。
///
/// 支持两种_wire 协议：OpenAI 兼容（/chat/completions）和
/// Anthropic 兼容（/v1/messages，x-api-key 头）。auto 时按 endpoint 形态猜。
class LlmMapper {
  static const _allowedKeys = ['title', 'id', 'poster', 'group', 'plays'];

  /// auto 时按 endpoint 形态判断：带 anthropic 字样就走 Anthropic 协议，
  /// 其余按 OpenAI 兼容处理。用户可以在设置里强制指定。
  static LlmProtocol detectProtocol(String endpoint, LlmProtocol preference) {
    if (preference != LlmProtocol.auto) return preference;
    return endpoint.toLowerCase().contains('anthropic')
        ? LlmProtocol.anthropic
        : LlmProtocol.openai;
  }

  static LlmProtocol parseProtocol(String? raw) {
    switch (raw) {
      case 'openai':
        return LlmProtocol.openai;
      case 'anthropic':
        return LlmProtocol.anthropic;
      default:
        return LlmProtocol.auto;
    }
  }

  static String protocolKey(LlmProtocol p) => p.name;

  /// 返回白名单内的字段路径映射；拿不到就返回 null。
  static Future<Map<String, String>?> suggest({
    required String endpoint,
    required String apiKey,
    required String model,
    required String sampleJson,
    LlmProtocol protocol = LlmProtocol.auto,
  }) async {
    final proto = detectProtocol(endpoint, protocol);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      final req = await client.postUrl(
        Uri.parse(proto == LlmProtocol.anthropic ? _anthropicUrl(endpoint) : endpoint),
      );
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');

      if (proto == LlmProtocol.anthropic) {
        // Anthropic Messages API：密钥走 x-api-key 头，system 是顶层字段
        if (apiKey.trim().isNotEmpty) {
          req.headers.set('x-api-key', apiKey.trim());
        }
        req.headers.set('anthropic-version', '2023-06-01');
        req.add(utf8.encode(jsonEncode({
          'model': model,
          'max_tokens': 1024,
          'system': _kSystem,
          'messages': [
            {'role': 'user', 'content': '$_kUserHead\n$sampleJson'},
          ],
        })));
      } else {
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
      }

      final res = await req.close();
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      return parseReply(text, proto);
    } finally {
      client.close(force: true);
    }
  }

  /// Anthropic 的 base url 后面要自己拼 /v1/messages，尾部斜杠先去掉。
  static String _anthropicUrl(String base) {
    var b = base.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return '$b/v1/messages';
  }

  /// 从模型响应里取出文本内容，剥掉代码围栏和废话，只保留白名单键。
  /// 单独抽出来是为了能单测两种协议的各种输出格式。
  static Map<String, String>? parseReply(String text, [LlmProtocol proto = LlmProtocol.openai]) {
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return null;
    }

    final content = extractContent(decoded, proto);
    if (content == null || content.isEmpty) return null;

    var c = content.trim();

    // 剥 ```json ... ``` 围栏
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(c);
    if (fence != null) c = fence.group(1)!.trim();

    // 有些模型前后还带废话，取第一个 { 到最后一个 }
    final start = c.indexOf('{');
    final end = c.lastIndexOf('}');
    if (start < 0 || end <= start) return null;

    Object? obj;
    try {
      obj = jsonDecode(c.substring(start, end + 1));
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

  /// 两种协议的响应形状完全不同，这里统一抽成一段文本。
  /// - OpenAI:  choices[0].message.content
  /// - Anthropic: content[] 里所有 type=text 的块拼起来
  static String? extractContent(Object? decoded, LlmProtocol proto) {
    if (decoded is! Map) return null;

    if (proto == LlmProtocol.anthropic) {
      final blocks = decoded['content'];
      if (blocks is! List) return null;
      final buf = StringBuffer();
      for (final b in blocks) {
        if (b is Map && b['type'] == 'text' && b['text'] is String) {
          buf.write(b['text'] as String);
        }
      }
      return buf.toString();
    }

    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    final message = first['message'];
    if (message is! Map) return null;
    return (message['content'] ?? '').toString();
  }

  static const _kSystem = 'You map JSON responses of media search APIs onto a fixed schema. '
      'Reply with ONLY a JSON object. No prose, no code fences.';

  static const _kUserHead = '''
Below is the (possibly truncated) JSON response of a media search API.
Return dot-paths (for example: data.name, sources[0].u) RELATIVE TO ONE ITEM OBJECT inside the result array, for these keys only: title, id, poster, group, plays. Omit any key you cannot find.''';
}
