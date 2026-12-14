/// 编译期内置的大模型配置。用户明确要求写死（个人自用），并保留设置页入口覆盖。
///
/// ⚠️ 安全边界说明（改这个文件之前先读）：
/// - [apiKey] 是凭证。它的传播范围 = 这个 git 仓库的历史 + 每一个构建出来的安装包。
///   用户已知悉并接受该范围（网关仅内网可达是其评估依据）。
/// - 优先级：设置 → 大模型映射 里填的值（本地 kv）**高于**这里的常量。
///   想换值：在设置里填新的保存即可，不用改代码。
/// - 不要把本文件的内容复制进 README / commit message / issue / 任何日志输出。
/// - 本文件每次随仓库外发前必须过企业 file_securities_check。
class LlmDefaults {
  static const String endpoint = 'https://ai-gateway-office.zeekrlife.com/anthropic';
  static const String apiKey = 'oJbHkmfAdwpauKuz';
  static const String model = 'qwen3.8-max';
}
