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
      return ReleaseInfo(
        sha: (m['target_commitish'] ?? '').toString(),
        publishedAt: (m['published_at'] ?? '').toString(),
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
    required this.assets,
  });

  final String sha;
  final String publishedAt;
  final List<ReleaseAsset> assets;

  /// 本次构建的 sha 与 Release 指向的一致 → 已是最新。
  bool get sameAsBuild =>
      AppUpdate.buildSha.isNotEmpty && sha.isNotEmpty && sha == AppUpdate.buildSha;
}
