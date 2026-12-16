import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/theme.dart';
import '../data/poster_cache.dart';
import '../models/models.dart';

/// 没有封面时的兜底：根据标题哈希取一个稳定的色相，再画首字。
/// 用 `hashCode` 而不是随机数，是为了让同一条目每次渲染颜色一致，不会闪。
class PosterFallback extends StatelessWidget {
  const PosterFallback({super.key, required this.title, this.aspectRatio = 2 / 3});

  final String title;
  final double aspectRatio;

  @override
  Widget build(BuildContext context) {
    final hue = (title.hashCode % 360).abs().toDouble();
    final base = HSVColor.fromAHSV(1, hue, 0.55, 0.42).toColor();
    final t = title.trim();
    final label = t.isEmpty ? '?' : t.substring(0, 1).toUpperCase();

    return AspectRatio(
      aspectRatio: aspectRatio,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [base, Color.lerp(base, Colors.black, 0.55)!],
          ),
          borderRadius: kCardRadius,
        ),
        child: Center(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 30,
              fontWeight: FontWeight.w800,
              color: Colors.white70,
            ),
          ),
        ),
      ),
    );
  }
}

/// 网格卡片。右下角一个小收藏角标，底部一条进度线。
class MediaCard extends StatelessWidget {
  const MediaCard({
    super.key,
    required this.item,
    required this.onTap,
    this.onLongPress,
    this.onToggleFavorite,
    this.showGroupTitle = true,
  });

  final MediaItem item;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onToggleFavorite;

  /// 横向 rail 里关掉分组副标题：rail 头已经写了组名，卡片里再写一行
  /// 会把固定高度的 rail 撑溢出。
  final bool showGroupTitle;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Stack(
            children: [
              ClipRRect(
                borderRadius: kCardRadius,
                child: _Poster(item: item, aspectRatio: 2 / 3),
              ),
              if (item.hasProgress && !item.isFinished)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: ProgressBar(ratio: item.progressRatio),
                ),
              if (item.hasProgress)
                Positioned(
                  left: 4,
                  top: 4,
                  // 爱奇艺式角标：看到百分之几 / 已看完，一眼知道追到哪
                  child: Chip2(label: item.isFinished ? '已看完' : '${(item.progressRatio * 100).round()}%'),
                ),
              if (onToggleFavorite != null)
                Positioned(
                  top: 2,
                  right: 2,
                  child: _FavBadge(
                    filled: item.favorite,
                    onTap: onToggleFavorite!,
                  ),
                )
              else if (item.favorite)
                const Positioned(
                  top: 6,
                  right: 6,
                  child: Icon(Icons.favorite, size: 16, color: Color(0xFFFF5C7A)),
                ),
              if (item.durationMs > 0)
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Chip2(label: formatDuration(Duration(milliseconds: item.durationMs))),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            item.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, height: 1.25, color: Colors.white),
          ),
          if (showGroupTitle && item.groupTitle != null)
            Text(
              item.groupTitle!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, color: Colors.white38),
            ),
        ],
      ),
    );
  }
}

/// 「继续观看」横滑用的宽卡片。
class ContinueCard extends StatelessWidget {
  const ContinueCard({super.key, required this.item, required this.onTap});

  final MediaItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 210,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: kCardRadius,
              child: Stack(
                children: [
                  _Poster(item: item, aspectRatio: 16 / 9),
                  const Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Colors.black54],
                        ),
                      ),
                    ),
                  ),
                  Center(
                    child: Container(
                      width: 42,
                      height: 42,
                      decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                      child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 28),
                    ),
                  ),
                  if (item.hasProgress)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ProgressBar(ratio: item.progressRatio),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text(item.title,
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, color: Colors.white)),
            Text(
              '${formatProgress(item.progressMs, item.durationMs)} · ${formatRelative(item.lastPlayedAt)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, color: Colors.white38),
            ),
          ],
        ),
      ),
    );
  }
}

class _Poster extends StatelessWidget {
  const _Poster({required this.item, required this.aspectRatio});
  final MediaItem item;
  final double aspectRatio;

  @override
  Widget build(BuildContext context) {
    final url = item.posterUrl;
    if (url == null || url.isEmpty) {
      return PosterFallback(title: item.title, aspectRatio: aspectRatio);
    }
    return PosterImage(
      url: url,
      fallbackTitle: item.title,
      aspectRatio: aspectRatio,
    );
  }
}

/// 统一的海报/封面渲染:
/// - 网络地址 → [PosterCache] 磁盘缓存,冷启动不再整页重拉;
/// - 本地路径(首帧截屏生成的封面)→ 直接 File;
/// - 缓存拉取失败 → 回落 Image.network(保持老行为);
/// - 全都失败 → 首字色块。
/// 有防盗链的图床(douban)由调用方传 [headers]。
class PosterImage extends StatefulWidget {
  const PosterImage({
    super.key,
    required this.url,
    required this.fallbackTitle,
    this.aspectRatio = 2 / 3,
    this.headers,
  });

  final String url;
  final String fallbackTitle;
  final double aspectRatio;
  final Map<String, String>? headers;

  @override
  State<PosterImage> createState() => _PosterImageState();
}

class _PosterImageState extends State<PosterImage> {
  File? _file;

  /// 缓存也没拿到 → 直接走网络(老路径,给 Flutter 内存缓存一次机会)。
  bool _viaNetwork = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final u = widget.url;
    if (u.isEmpty) return;
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      // 本地路径:首帧封面/已落盘的图
      try {
        final f = File(u);
        if (await f.exists() && (await f.length()) > 0) {
          if (mounted) setState(() => _file = f);
        }
      } catch (_) {}
      return;
    }
    final f = await PosterCache.load(u, headers: widget.headers);
    if (!mounted) return;
    if (f != null) {
      setState(() => _file = f);
    } else {
      setState(() => _viaNetwork = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final u = widget.url;
    if (u.isEmpty) {
      return PosterFallback(title: widget.fallbackTitle, aspectRatio: widget.aspectRatio);
    }
    final f = _file;
    if (f != null) {
      return AspectRatio(
        aspectRatio: widget.aspectRatio,
        // 本地文件读坏(截屏失败/被清理)也得有兜底
        child: Image.file(
          f,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) =>
              PosterFallback(title: widget.fallbackTitle, aspectRatio: widget.aspectRatio),
        ),
      );
    }
    if (_viaNetwork) {
      return AspectRatio(
        aspectRatio: widget.aspectRatio,
        child: Image.network(
          u,
          fit: BoxFit.cover,
          headers: widget.headers,
          // 封面拉不到是常态（防盗链、源失效），必须有兜底，不能显示红叉。
          errorBuilder: (_, __, ___) =>
              PosterFallback(title: widget.fallbackTitle, aspectRatio: widget.aspectRatio),
        ),
      );
    }
    // 加载中:缓存查询/下载期间的同款占位
    return AspectRatio(
      aspectRatio: widget.aspectRatio,
      child: const ColoredBox(
        color: Color(0xFF1B1B22),
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white24),
          ),
        ),
      ),
    );
  }
}

class _FavBadge extends StatelessWidget {
  const _FavBadge({required this.filled, required this.onTap});
  final bool filled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.all(5),
        decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
        child: Icon(
          filled ? Icons.favorite : Icons.favorite_border,
          size: 14,
          color: filled ? const Color(0xFFFF5C7A) : Colors.white70,
        ),
      ),
    );
  }
}

/// 底部那条 3px 的观看进度线。
class ProgressBar extends StatelessWidget {
  const ProgressBar({super.key, required this.ratio});
  final double ratio;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 3,
      color: Colors.black54,
      child: Align(
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: ratio.clamp(0.0, 1.0),
          child: const ColoredBox(color: Color(0xFF00CC36)),
        ),
      ),
    );
  }
}

/// 时长 / 分辨率之类的小圆角标签。
class Chip2 extends StatelessWidget {
  const Chip2({super.key, required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(label, style: const TextStyle(fontSize: 10, color: Colors.white)),
    );
  }
}

/// 列表视图里的一行。
class MediaRow extends StatelessWidget {
  const MediaRow({super.key, required this.item, required this.onTap, this.onLongPress, this.trailing});

  final MediaItem item;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    // 纯名字行(用户 2026-12-15 要求「只展示名字」):本地视频没有海报,
    // 缩略图位置永远是首字色块,又占地方又乱;源名/进度副标题一并砍掉。
    return ListTile(
      onTap: onTap,
      onLongPress: onLongPress,
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      title: Text(
        item.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14, color: Colors.white),
      ),
      trailing: trailing ??
          (item.favorite ? const Icon(Icons.favorite, size: 16, color: Color(0xFFFF5C7A)) : null),
    );
  }
}

/// 空状态占位。
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.hint,
    this.action,
  });

  final IconData icon;
  final String title;
  final String hint;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 52, color: Colors.white12),
            const SizedBox(height: 16),
            Text(title,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: Colors.white70)),
            const SizedBox(height: 8),
            Text(hint,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, height: 1.6, color: Colors.white38)),
            if (action != null) ...[const SizedBox(height: 20), action!],
          ],
        ),
      ),
    );
  }
}
