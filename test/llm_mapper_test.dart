// LlmMapper.parseReply 是纯函数（不碰网络），钉住它对模型各种输出格式的容忍度。

import 'dart:convert';

import 'package:allvideo/data/llm_mapper.dart';
import 'package:flutter_test/flutter_test.dart';

String _chat(String content) =>
    '{"choices":[{"message":{"role":"assistant","content":${jsonEncode(content)}}}]}';

void main() {
  group('LlmMapper.parseReply', () {
    test('标准 chat completions 响应', () {
      final m = LlmMapper.parseReply(_chat('{"title":"data.name","plays":"data.url"}'));
      expect(m, {'title': 'data.name', 'plays': 'data.url'});
    });

    test('带 ```json 代码围栏', () {
      final m = LlmMapper.parseReply(_chat('```json\n{"title":"a.b"}\n```'));
      expect(m, {'title': 'a.b'});
    });

    test('前后带废话也能抠出来', () {
      final m = LlmMapper.parseReply(_chat('好的，结果如下：{"title":"x.y","poster":"x.p"} 希望有帮助'));
      expect(m, {'title': 'x.y', 'poster': 'x.p'});
    });

    test('白名单外的键被丢弃', () {
      final m = LlmMapper.parseReply(_chat('{"title":"a","evil":"x","plays":"b"}'));
      expect(m, {'title': 'a', 'plays': 'b'});
    });

    test('非字符串值被丢弃', () {
      final m = LlmMapper.parseReply(_chat('{"title":"a","plays":42}'));
      expect(m, {'title': 'a'});
    });

    test('空对象 / 非 JSON / 缺 choices / 空 content 都返回 null', () {
      expect(LlmMapper.parseReply(_chat('{}')), isNull);
      expect(LlmMapper.parseReply('不是 JSON'), isNull);
      expect(LlmMapper.parseReply('{"foo":1}'), isNull);
      expect(LlmMapper.parseReply(_chat('')), isNull);
    });
  });

  group('Anthropic 协议响应', () {
    String anthropic(String text) =>
        jsonEncode({'content': [{'type': 'text', 'text': text}]});

    test('content[] 里 type=text 的块', () {
      final m = LlmMapper.parseReply(
        anthropic('{"title":"a.b","plays":"c.d"}'),
        LlmProtocol.anthropic,
      );
      expect(m, {'title': 'a.b', 'plays': 'c.d'});
    });

    test('多个 text 块拼接，非 text 块忽略', () {
      final raw = jsonEncode({
        'content': [
          {'type': 'text', 'text': '{"title":'},
          {'type': 'thinking', 'text': '这段不该出现'},
          {'type': 'text', 'text': '"a.b"}'},
        ],
      });
      expect(LlmMapper.parseReply(raw, LlmProtocol.anthropic), {'title': 'a.b'});
    });

    test('缺 content / content 非数组返回 null', () {
      expect(LlmMapper.parseReply('{"id":"x"}', LlmProtocol.anthropic), isNull);
      expect(LlmMapper.parseReply('{"content":"not-a-list"}', LlmProtocol.anthropic), isNull);
    });

    test('拿 OpenAI 形状去解 Anthropic 协议会得到 null，反之亦然', () {
      expect(LlmMapper.parseReply(_chat('{"title":"a"}'), LlmProtocol.anthropic), isNull);
      expect(
        LlmMapper.parseReply(
          jsonEncode({'content': [{'type': 'text', 'text': '{"title":"a"}'}]}),
          LlmProtocol.openai,
        ),
        isNull,
      );
    });
  });

  group('detectProtocol', () {
    test('地址带 anthropic 字样走 Anthropic', () {
      expect(
        LlmMapper.detectProtocol('https://gw.example.com/anthropic', LlmProtocol.auto),
        LlmProtocol.anthropic,
      );
    });

    test('其余走 OpenAI 兼容', () {
      expect(
        LlmMapper.detectProtocol('https://api.example.com/v1/chat/completions', LlmProtocol.auto),
        LlmProtocol.openai,
      );
    });

    test('用户强制指定优先于自动判断', () {
      expect(LlmMapper.detectProtocol('https://x.example/anthropic', LlmProtocol.openai),
          LlmProtocol.openai);
      expect(LlmMapper.detectProtocol('https://x.example/v1', LlmProtocol.anthropic),
          LlmProtocol.anthropic);
    });

    test('parseProtocol 对脏值容错', () {
      expect(LlmMapper.parseProtocol('anthropic'), LlmProtocol.anthropic);
      expect(LlmMapper.parseProtocol('openai'), LlmProtocol.openai);
      expect(LlmMapper.parseProtocol(null), LlmProtocol.auto);
      expect(LlmMapper.parseProtocol('乱填'), LlmProtocol.auto);
    });
  });
}
