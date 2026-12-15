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

    test('verify 只认当周:新码下发瞬间旧码作废', () {
      final now = Gate.weekIndex();
      expect(Gate.verify(Gate.codeForWeek(now)), isTrue);
      // 用户明确要求:上周/下周的码一律无效
      expect(Gate.verify(Gate.codeForWeek(now - 1)), isFalse);
      expect(Gate.verify(Gate.codeForWeek(now + 1)), isFalse);
    });

    test('verify 拒绝格式不合法的输入', () {
      expect(Gate.verify(''), isFalse);
      expect(Gate.verify('12345'), isFalse);
      expect(Gate.verify('1234567'), isFalse);
      expect(Gate.verify('abcdef'), isFalse);
      expect(Gate.verify(' 12345 6 '), isFalse);
    });

    test('weekIndex 周界 = 北京时间周一 00:00(UTC 周日 16:00)', () {
      // 2026-12-13 是周日;16:00 UTC = 北京周一 00:00,前后应差一周
      final before = DateTime.utc(2026, 12, 13, 15, 59);
      final at = DateTime.utc(2026, 12, 13, 16, 0);
      final after = DateTime.utc(2026, 12, 13, 16, 1);
      final wBefore = Gate.weekIndex(before);
      expect(Gate.weekIndex(at), wBefore + 1);
      expect(Gate.weekIndex(after), wBefore + 1);
      // 周内任意两天同一周
      expect(Gate.weekIndex(DateTime.utc(2026, 12, 15)), wBefore + 1);
      expect(Gate.weekIndex(DateTime.utc(2026, 12, 19, 15, 59)), wBefore + 1);
    });

    test('weekEndMs = 锚点 + (周+1)*一周,验证状态到周末为止', () {
      final w = Gate.weekIndex();
      expect(Gate.weekEndMs(w), 316800000 + (w + 1) * 604800000);
      // 放行截止永远在未来且不超过 7 天
      final now = DateTime.now().millisecondsSinceEpoch;
      expect(Gate.weekEndMs(), greaterThan(now));
      expect(Gate.weekEndMs() - now, lessThanOrEqualTo(604800000));
    });
  });
}
