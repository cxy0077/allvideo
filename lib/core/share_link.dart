/// 播放地址 → 「浏览器打开即看」的分享链接。
///
/// 独立成文件而不是放 core/nav.dart:nav.dart 已经 import 播放页(openPlayer),
/// 播放页要用这个函数的话,反向 import nav.dart 会形成环。链接拼装是纯函数,
/// 挪出来让两处共享,谁都不背环。
library;

/// - HLS(m3u8):包进 hls-js 官方 demo 页,任何浏览器都能直接播;
/// - mp4 等直链:原样分享,浏览器原生能播/能下载。
///
/// 纯链接拼装,不经过任何自己的服务 —— 打开网页是对方浏览器直连原视频源,
/// 和转发原始地址效果一致,只是解决了浏览器不认 m3u8 的问题。
String webPlayerShareLink(String url) {
  final u = url.trim();
  if (u.contains('.m3u8')) {
    return 'https://hls-js.netlify.app/demo/?src=' + Uri.encodeComponent(u);
  }
  return u;
}
