import '../models/models.dart';

/// 每周动态验证码门锁。
///
/// 目的:防止安装包被私下转发后长期可用 —— 每周一封邮件把当周 6 位验证码
/// 发到所有者邮箱(.github/workflows/gate-mail.yml),App 启动时校验,
/// 验一次管用 7 天。
///
/// ⚠️ 安全边界(和 core/llm_defaults.dart 同款已知取舍):
/// - [_kGateSecret] 会随仓库与安装包传播。能反编译安装包的人可以算出任意
///   周的验证码;这个机制防的是「安装包被顺手转发给同事朋友」,不是逆向工程。
/// - GitHub workflow 里的同一密钥放在仓库 Secrets(ALLVIDEO_GATE_SECRET),
///   不进 yml 明文;改密钥要同时改这里和 Secrets,否则邮件验证码对不上。
/// - 算法必须与 gate-mail.yml 里的 Python 实现逐位一致:fnv1a 对 ASCII 输入
///   的 codeUnits 与 UTF-8 字节等价,密钥/周数都保持 ASCII。
class Gate {
  Gate._();

  static const String _kGateSecret = '1df18ff396c33a479197803609b0619e';

  /// kv 键:验证通过后写「放行截止时间戳(毫秒)」。
  static const String kvUnlockedUntil = 'gate_until';

  /// 一周 = 604800 秒。以 Unix 纪元对齐的绝对周数,跨时区稳定,
  /// 和 workflow 里 time.time()//604800 是同一个数。
  static int weekIndex([DateTime? t]) =>
      (t ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 604800000;

  /// 当周验证码:6 位数字。两次 fnv1a 异或再取模,纯整数运算,
  /// Dart 与 Python 两侧结果一致(都掩码到 32 位无符号)。
  static String codeForWeek(int week) {
    final a = fnv1a('$_kGateSecret|$week');
    final b = fnv1a('$week|$_kGateSecret');
    return ((a ^ b) % 1000000).toString().padLeft(6, '0');
  }

  /// 校验输入。接受当周与上周两个码:周一零点换周时邮件可能还没到/
  /// 用户还没看,留一周宽限避免把自己锁在门外。
  static bool verify(String input) {
    final c = input.trim();
    if (c.length != 6) return false;
    final w = weekIndex();
    return c == codeForWeek(w) || c == codeForWeek(w - 1);
  }
}
