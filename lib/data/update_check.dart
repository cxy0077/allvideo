import 'dart:convert';
import 'dart:io';

/// 应用内「检查更新」:读仓库的 latest Release —— 由 android-build.yml
/// 每次 push 后重建(见「发布到 Release」步骤)。
///
/// 为什么走 Release 而不是 Actions artifact:Release 资产**匿名可直下**,
/// artifact 下载要登录 GitHub;而且 App 能拿到 target_commitish 和构建
/// 提交比对。下载这步交给手机浏览器(复制链接粘贴),App 不做后台下载
/// 和静默安装 —— 保持「无后台行为」的口径。
class AppUpdate {
  AppUpdate._();

  static const repoSlug = 'cxy0077/allvideo';

  /// CI 构建时 `--dart-define=BUILD_SHA=<sha>` 注入。
  /// 本地构建为空 = 无法自动比对,「检查更新」直接给下载链接。
  static const buildSha = String.fromEnvironment('BUILD_SHA');

  /// CI 构建号(run_number,每次 push +1)。本地构建为空。
  static const buildNumber = String.fromEnvironment('BUILD_NUMBER');

  /// 人话标签:构建号优先,其次 sha,都没有 = 本地构建。
  static String get buildLabel {
    final n = buildNumber.isEmpty ? null : int.tryParse(buildNumber);
    final sha = buildSha;
    if (n != null && sha.length >= 7) return '#$n(${sha.substring(0, 7)})';
    if (n != null) return '#$n';
    if (sha.length >= 7) return sha.substring(0, 7);
    return '本地构建';
  }

  static Future<ReleaseInfo?> fetchLatest() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(
        Uri.parse('https://api.github.com/repos/$repoSlug/releases/tags/latest'),
      );
      req.headers.set(HttpHeaders.userAgentHeader, 'allvideo-update-check');
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return null;
      final text = await res.transform(const Utf8Decoder(allowMalformed: true)).join();
      final m = jsonDecode(text);
      if (m is! Map) return null;
      final assets = <ReleaseAsset>[];
      final raw = m['assets'];
      if (raw is List) {
        for (final a in raw) {
          if (a is Map) {
            assets.add(ReleaseAsset(
              name: (a['name'] ?? '').toString(),
              url: (a['browser_download_url'] ?? '').toString(),
              size: (a['size'] as num?)?.toInt() ?? 0,
            ));
          }
        }
      }
      // 构建号写在 Release 说明里(格式:构建 #<n>),按这个解析
      final body = (m['body'] ?? '').toString();
      final no = RegExp(r'构建\s*#(\d+)').firstMatch(body);
      return ReleaseInfo(
        sha: (m['target_commitish'] ?? '').toString(),
        publishedAt: (m['published_at'] ?? '').toString(),
        runNumber: no == null ? null : int.tryParse(no.group(1)!),
        assets: assets,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}

class ReleaseAsset {
  const ReleaseAsset({required this.name, required this.url, required this.size});
  final String name;
  final String url;
  final int size;
}

class ReleaseInfo {
  const ReleaseInfo({
    required this.sha,
    required this.publishedAt,
    this.runNumber,
    required this.assets,
  });

  final String sha;
  final String publishedAt;

  /// Release 对应的 CI 构建号(从说明里解析)。
  final int? runNumber;
  final List<ReleaseAsset> assets;

  /// 已是最新?构建号可用时比号(云端 ≤ 本地 = 最新);否则退回 sha 相等。
  bool get sameAsBuild {
    final local = AppUpdate.buildNumber.isEmpty
        ? null
        : int.tryParse(AppUpdate.buildNumber);
    final remote = runNumber;
    if (local != null && remote != null) return remote <= local;
    return AppUpdate.buildSha.isNotEmpty &&
        sha.isNotEmpty &&
        sha == AppUpdate.buildSha;
  }
}
