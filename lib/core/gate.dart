import '../models/models.dart';

/// 每周动态验证码门锁。
///
/// 目的:防止安装包被私下转发后长期可用 —— 每周一封推送把当周 6 位验证码
/// 发给所有者(gate-mail.yml),App 启动时校验,一次验证管到本周末。
///
/// ⚠️ 安全边界(和 core/llm_defaults.dart 同款已知取舍):
/// - [_kGateSecret] 会随仓库与安装包传播。能反编译安装包的人可以算出任意
///   周的验证码;这个机制防的是「安装包被顺手转发给同事朋友」,不是逆向工程。
/// - GitHub workflow 里的同一密钥放在仓库 Secrets(ALLVIDEO_GATE_SECRET),
///   不进 yml 明文;改密钥要同时改这里和 Secrets,否则推送的验证码对不上。
/// - 算法必须与 gate-mail.yml 里的 Python 实现逐位一致:fnv1a 对 ASCII 输入
///   的 codeUnits 与 UTF-8 字节等价,密钥/周数都保持 ASCII。
class Gate {
  Gate._();

  static const String _kGateSecret = '1df18ff396c33a479197803609b0619e';

  /// kv 键:验证通过后写「放行截止时间戳(毫秒)」。
  static const String kvUnlockedUntil = 'gate_until';

  /// 周锚点:1970-01-04 16:00 UTC = 北京时间 1970-01-05(周一)00:00。
  /// 周界因此严格落在【北京时间周一 00:00】,与发码 cron(周一 00:05)对齐:
  /// 新码一到,旧的立刻作废,新码整周有效到下周一 —— 恰好 7 天。
  static const int _kWeekAnchorMs = 316800000; // 3 天 + 16 小时

  static int weekIndex([DateTime? t]) =>
      ((t ?? DateTime.now()).toUtc().millisecondsSinceEpoch - _kWeekAnchorMs) ~/
      604800000;

  /// 本周的结束时刻(= 下周一 00:00 北京 = 新码下发、旧码作废的时刻)。
  /// 验证通过后放行到这里为止,而不是「验证时刻 + 7 天」:
  /// 周日晚上验证的,周一也得输新码 —— 用户明确要的行为。
  static int weekEndMs([int? week]) {
    final w = week ?? weekIndex();
    return _kWeekAnchorMs + (w + 1) * 604800000;
  }

  /// 当周验证码:6 位数字。两次 fnv1a 异或再取模,纯整数运算,
  /// Dart 与 Python 两侧结果一致(都掩码到 32 位无符号)。
  static String codeForWeek(int week) {
    final a = fnv1a('$_kGateSecret|$week');
    final b = fnv1a('$week|$_kGateSecret');
    return ((a ^ b) % 1000000).toString().padLeft(6, '0');
  }

  /// 永久主密钥:构建时 `--dart-define=GATE_MASTER_KEY=<secret>` 注入
  /// (secret 名 GATE_MASTER_KEY,只存仓库 Secrets)。兜底场景:gate-mail
  /// 推送哪天挂了/邮件没到,当周码拿不到 —— 有它在,输主密钥照样解锁,
  /// 自己不会被锁在自家 App 外。没配(本地构建/PR)= 空 = 不启用。
  /// ⚠️ 和当周码同一安全边界:它编进包里,能逆向的人能拿到 —— 这机制
  /// 防的是顺手转发,不防逆向。
  static const String masterKey = String.fromEnvironment('GATE_MASTER_KEY');

  /// 校验输入。【只认当周】:新码下发(周一 00:00)的瞬间旧码即作废。
  /// 不留上周宽限 —— 用户明确要求,代价是周一没看到推送前 App 处于锁定态
  /// (输永久主密钥可破,见 [masterKey])。
  static bool verify(String input) {
    final c = input.trim();
    if (masterKey.isNotEmpty && c == masterKey) return true;
    if (c.length != 6) return false;
    return c == codeForWeek(weekIndex());
  }
}
