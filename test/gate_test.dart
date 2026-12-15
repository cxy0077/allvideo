import 'package:allvideo/core/gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Gate', () {
    test('codeForWeek 确定性且是 6 位数字', () {
      final a = Gate.codeForWeek(3000);
      expect(a, Gate.codeForWeek(3000));
      expect(RegExp(r'^\d{6}$').hasMatch(a), isTrue,
          reason: '格式必须与邮件里的 zfill(6) 一致');
    });

    test('不同周生成不同验证码', () {
      expect(Gate.codeForWeek(3000), isNot(Gate.codeForWeek(3001)));
      expect(Gate.codeForWeek(3000), isNot(Gate.codeForWeek(2999)));
    });

    test('verify 接受当周与上周(换周宽限),拒绝其它', () {
      final now = Gate.weekIndex();
      expect(Gate.verify(Gate.codeForWeek(now)), isTrue);
      expect(Gate.verify(Gate.codeForWeek(now - 1)), isTrue);
      expect(Gate.verify(Gate.codeForWeek(now - 2)), isFalse);
      expect(Gate.verify(Gate.codeForWeek(now + 1)), isFalse);
    });

    test('verify 拒绝格式不合法的输入', () {
      expect(Gate.verify(''), isFalse);
      expect(Gate.verify('12345'), isFalse);
      expect(Gate.verify('1234567'), isFalse);
      expect(Gate.verify('abcdef'), isFalse);
      expect(Gate.verify(' 12345 6 '), isFalse);
    });

    test('weekIndex 单调递增且与绝对周对齐', () {
      final t0 = DateTime.fromMillisecondsSinceEpoch(604800000 * 5, isUtc: true);
      final t1 = DateTime.fromMillisecondsSinceEpoch(604800000 * 5 + 604799000, isUtc: true);
      final t2 = DateTime.fromMillisecondsSinceEpoch(604800000 * 6, isUtc: true);
      expect(Gate.weekIndex(t0), 5);
      expect(Gate.weekIndex(t1), 5);
      expect(Gate.weekIndex(t2), 6);
    });
  });
}
