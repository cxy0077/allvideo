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
}
