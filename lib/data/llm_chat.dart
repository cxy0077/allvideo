import 'dart:convert';
import 'dart:io';

import 'llm_mapper.dart';

/// 一条聊天消息。role 取 'user' / 'assistant' / 'system'。
class ChatMessage {
  const ChatMessage({required this.role, required this.content});

  final String role;
  final String content;

  Map<String, Object?> toJson() => {'role': role, 'content': content};

  factory ChatMessage.fromJson(Object? raw) {
    if (raw is Map) {
      return ChatMessage(
        role: (raw['role'] ?? 'user').toString(),
        content: (raw['content'] ?? '').toString(),
      );
    }
    return ChatMessage(role: 'user', content: raw.toString());
  }
}

/// 通用大模型对话。和 [LlmMapper] 一样只用「用户自备」的接口配置
/// (设置页 kv 优先,没填回落编译内置值),App 不内置任何服务端。
///
/// 协议约定与设置页的提示一致:
/// - OpenAI 兼容:endpoint 填完整的 …/chat/completions 地址;
/// - Anthropic 兼容:endpoint 填 base url,这里自己拼 /v1/messages。
///
/// v1 不做 SSE 流式:一次请求拿到完整回复。推理型模型响应可能要几十秒,
/// UI 层要展示「正在输入」状态。
class LlmChat {
  LlmChat._();

  static const kTimeout = Duration(seconds: 120);

  /// 发送多轮对话,返回助手回复文本。失败抛异常(带可读信息),由 UI 兜住展示。
  static Future<String> send({
    required String endpoint,
    required String apiKey,
    required String model,
    required List<ChatMessage> messages,
    LlmProtocol protocol = LlmProtocol.auto,
    String? system,
    int maxTokens = 2048,
    Duration timeout = kTimeout,
  }) async {
    if (endpoint.trim().isEmpty) throw const FormatException('没有配置接口地址(设置 → 大模型映射)');
    if (messages.isEmpty) throw const FormatException('没有要发送的消息');

    final proto = LlmMapper.detectProtocol(endpoint, protocol);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    try {
      final url = proto == LlmProtocol.anthropic ? _anthropicUrl(endpoint) : endpoint.trim();
      final req = await client.postUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');

      if (proto == LlmProtocol.anthropic) {
        if (apiKey.trim().isNotEmpty) {
          req.headers.set('x-api-key', apiKey.trim());
        }
        req.headers.set('anthropic-version', '2023-06-01');
        // Anthropic 的 system 是顶层字段;消息序列必须以 user 开头且角色交替,
        // 开头多余的 assistant/system 消息直接丢掉,避免 400。
        final msgs = <Map<String, Object?>>[];
        for (final m in messages) {
          if (m.role == 'system') continue;
          if (msgs.isEmpty && m.role != 'user') continue;
          if (msgs.isNotEmpty && msgs.last['role'] == m.role) continue;
          msgs.add(m.toJson());
        }
        if (msgs.isEmpty) throw const FormatException('没有有效的 user 消息');
        req.add(utf8.encode(jsonEncode({
          'model': model,
          'max_tokens': maxTokens,
          if (system != null && system.trim().isNotEmpty) 'system': system.trim(),
          'messages': msgs,
        })));
      } else {
        if (apiKey.trim().isNotEmpty) {
          req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${apiKey.trim()}');
        }
        req.add(utf8.encode(jsonEncode({
          'model': model,
          'temperature': 0.7,
          'max_tokens': maxTokens,
          'messages': [
            if (system != null && system.trim().isNotEmpty)
              {'role': 'system', 'content': system.trim()},
            ...messages.map((m) => m.toJson()),
          ],
        })));
      }

      final res = await req.close().timeout(timeout);
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      if (res.statusCode != 200) {
        final brief = text.length > 300 ? '${text.substring(0, 300)}…' : text;
        throw HttpException('HTTP ${res.statusCode} $brief');
      }

      Object? decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        throw const FormatException('接口返回的不是 JSON');
      }
      final content = LlmMapper.extractContent(decoded, proto);
      if (content == null || content.trim().isEmpty) {
        throw const FormatException('接口没返回可解析的文本内容');
      }
      return content.trim();
    } on SocketException catch (e) {
      throw HttpException('网络不可达:${e.message}');
    } finally {
      client.close(force: true);
    }
  }

  /// Anthropic 的 base url 后面要自己拼 /v1/messages(与 LlmMapper 保持一致)。
  static String _anthropicUrl(String base) {
    var b = base.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return '$b/v1/messages';
  }
}
