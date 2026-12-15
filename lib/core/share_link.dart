/// 播放地址 → 「浏览器打开即看」的分享链接。
///
/// 独立成文件而不是放 core/nav.dart:nav.dart 已经 import 播放页(openPlayer),
/// 播放页要用这个函数的话,反向 import nav.dart 会形成环。链接拼装是纯函数,
/// 挪出来让两处共享,谁都不背环。
library;

import '../data/quality.dart';

/// 公开的 HLS 网页播放器(hls-js 官方 demo)。把流地址塞进 src 参数,
/// 对方在任何浏览器里打开就能看 —— 不需要装任何东西。
const String kWebPlayerBase = 'https://hls-js.netlify.app/demo/?src=';

bool _looksLikeHls(String u) => u.contains('.m3u8');

bool _looksLikeDirectVideo(String u) {
  final lower = u.toLowerCase();
  final dot = lower.lastIndexOf('.');
  if (dot < 0) return false;
  final path = lower.substring(dot);
  // 常见直链后缀:浏览器 <video> 原生能播,没必要包播放器页
  return path.startsWith('.mp4') || path.startsWith('.webm') ||
      path.startsWith('.m4v') || path.startsWith('.mov');
}

/// 快速同步版:按扩展名判断。扩展名认不出的地址用 [webPlayerShareLinkProbed]。
String webPlayerShareLink(String url) {
  final u = url.trim();
  return _looksLikeHls(u) ? '$kWebPlayerBase${Uri.encodeComponent(u)}' : u;
}

/// 探测版:扩展名认不出时(如 /play/abc123),拉一次内容看是不是 #EXTM3U,
/// 是 HLS 就包进播放器页,否则当直链原样返回。
///
/// 为什么必须探测:把 m3u8 当直链分享出去,浏览器会直接把播放列表
/// 当文本打开 —— 用户看到的就是一屏地址墙,不是视频。
/// 探测最多 8 秒(quality.dart 的超时),失败按直链处理,不阻塞分享动作太久。
Future<String> webPlayerShareLinkProbed(String url) async {
  final u = url.trim();
  if (_looksLikeHls(u)) return '$kWebPlayerBase${Uri.encodeComponent(u)}';
  if (_looksLikeDirectVideo(u)) return u;

  final text = await StreamQuality.fetchPlaylistText(u);
  final isHls = text != null && text.trimLeft().startsWith('#EXTM3U');
  return isHls ? '$kWebPlayerBase${Uri.encodeComponent(u)}' : u;
}
