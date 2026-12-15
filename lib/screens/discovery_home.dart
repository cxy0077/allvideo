import 'package:flutter/material.dart';

import '../core/nav.dart';
import '../core/theme.dart';
import '../data/trending.dart';
import '../models/models.dart';
import '../state/library_state.dart';
import '../widgets/media_card.dart';

/// 首页 = 发现页：豆瓣热榜（四个分类各一条横向 rail）+ 继续观看。
///
/// 拉取策略（防风控，很重要）：
/// - 此页常驻底栏 IndexedStack，fetch 只在 initState 后的首帧发一次 +
///   用户手动刷新时再发 —— 绝不在 build / didChangeDependencies 里反复拉；
/// - [TrendingClient] 自带 6 小时缓存，二次进入基本零网络请求；
/// - 结果存在本页 State 里，页面保活期间不重拉。
class DiscoveryHomeScreen extends StatefulWidget {
  const DiscoveryHomeScreen({super.key});

  @override
  State<DiscoveryHomeScreen> createState() => _DiscoveryHomeScreenState();
}

class _DiscoveryHomeScreenState extends State<DiscoveryHomeScreen> {
  /// 每个分类的榜单数据，键 = [TrendingCategory.id]。
  /// 四个分类各自独立到达，独立 setState，谁先回来谁先渲染。
  final Map<String, List<TrendingItem>> _trending = {};

  /// 正在加载中的分类 id（首次加载 / 手动刷新都算）。
  final Set<String> _loading = {};

  /// 加载失败（fetch 返回空且手里没有旧数据）的分类 id。
  final Set<String> _failed = {};

  /// 榜单卡片尺寸：宽 110 的竖版海报（2/3 → 高 165）+ 标题一行 + 评分一行。
  static const double _kCardWidth = 110;
  static const double _kRailHeight = 212;

  @override
  void initState() {
    super.initState();
    // 初始就标记四个分类都在加载：首帧直接画转圈，省一次 initState 里的 setState
    // （initState 期间调 setState 会抛异常）。
    for (final c in TrendingCategory.categories) {
      _loading.add(c.id);
    }
    // 首帧之后再并行拉四个分类。只在这里发一次：榜单变化很慢，
    // 低频拉取能显著降低触发豆瓣风控（403 / 空响应）的概率。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final c in TrendingCategory.categories) {
        _fetchOne(c, force: false); // 不 await：四个分类并行，各自到达各自渲染
      }
    });
  }

  /// 拉单个分类。[TrendingClient.fetch] 绝不抛异常，最坏给空列表，
  /// 所以这里不需要 try/catch，只需要区分「有数据」和「彻底失败」。
  Future<void> _fetchOne(TrendingCategory cat, {required bool force}) async {
    // await 前后都可能被销毁（比如整棵树被重建），先查 mounted 再碰 context
    if (!mounted) return;
    final repo = LibraryState.of(context, listen: false).repository;
    setState(() {
      _loading.add(cat.id);
      // 重试期间先摘掉失败标记：整页全失败时会从 EmptyState 切回 rail 骨架，
      // 用户能看到「正在重试」而不是对着旧的空态发呆。
      _failed.remove(cat.id);
    });

    final items = await TrendingClient.fetch(repo, cat, force: force);
    if (!mounted) return;
    setState(() {
      _loading.remove(cat.id);
      if (items.isNotEmpty) {
        _trending[cat.id] = items;
      } else if (!_trending.containsKey(cat.id)) {
        // 只有手里一点数据都没有才算失败；force 刷新撞上风控但旧数据还在时，
        // 保持旧数据展示（数据层本身也会拿过期缓存垫底，走到这里已经很少见）。
        _failed.add(cat.id);
      }
    });
  }

  /// 强制刷新全部四个分类。RefreshIndicator 和顶栏刷新钮共用，
  /// 等全部结束再返回，转圈才不会提前收起。
  Future<void> _refreshAll() => Future.wait([
        for (final c in TrendingCategory.categories) _fetchOne(c, force: true),
      ]);

  @override
  Widget build(BuildContext context) {
    // listen: true —— 继续观看区要跟着库变化（存进度 / 收藏 / 删除）实时刷新。
    final continueList = LibraryState.of(context).continueWatching;

    // 全部榜单失败且库里也没有继续观看的内容：整页给空态（仍可下拉重试）。
    final allFailed = continueList.isEmpty &&
        TrendingCategory.categories.every((c) => _failed.contains(c.id));

    return Scaffold(
      appBar: AppBar(
        title: const Text('首页'),
        actions: [
          IconButton(
            tooltip: '刷新全部榜单',
            icon: const Icon(Icons.refresh),
            // 加载中禁用：连点只会对着豆瓣风控硬撞，还看不出区别
            onPressed: _loading.isNotEmpty ? null : _refreshAll,
          ),
        ],
      ),
      body: RefreshIndicator(
        color: const Color(0xFF00CC36),
        onRefresh: _refreshAll,
        child: CustomScrollView(
          // 内容不满一屏时也要能下拉刷新，必须 AlwaysScrollable
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: allFailed
              ? [
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: EmptyState(
                      icon: Icons.local_fire_department_outlined,
                      title: '榜单没拉下来',
                      hint: '豆瓣热榜暂时不可用（网络问题或被风控），\n'
                          '下拉或点击重试；已导入的内容不受影响。',
                      action: FilledButton.icon(
                        onPressed: _refreshAll,
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('重新加载'),
                      ),
                    ),
                  ),
                ]
              : [
                  // 继续观看：库里有进度才占位，没有就整个区域不渲染
                  if (continueList.isNotEmpty) ..._continueSlivers(continueList),
                  for (final cat in TrendingCategory.categories) ..._trendingSlivers(cat),
                  const SliverToBoxAdapter(child: SizedBox(height: 24)),
                ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ 继续观看

  List<Widget> _continueSlivers(List<MediaItem> continueList) {
    return [
      // 第一条做大图 hero，点击直接从它续播
      SliverToBoxAdapter(
        child: _ContinueHero(
          item: continueList.first,
          onTap: () => openPlayer(context, continueList, 0),
        ),
      ),
      if (continueList.length > 1) ...[
        const SliverToBoxAdapter(child: _SectionHeader(title: '继续观看')),
        SliverToBoxAdapter(
          child: SizedBox(
            height: 168,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: continueList.length - 1,
              separatorBuilder: (_, __) => const SizedBox(width: 10),
              itemBuilder: (_, i) => ContinueCard(
                item: continueList[i + 1],
                onTap: () => openPlayer(context, continueList, i + 1),
              ),
            ),
          ),
        ),
      ],
    ];
  }

  // ------------------------------------------------------------ 热榜 rail

  List<Widget> _trendingSlivers(TrendingCategory cat) {
    final items = _trending[cat.id] ?? const <TrendingItem>[];
    final loading = _loading.contains(cat.id);
    final failed = _failed.contains(cat.id);

    return [
      SliverToBoxAdapter(
        child: _SectionHeader(
          title: cat.label,
          loading: loading,
          // 单分类刷新：只想看某个榜的最新排名时，没必要四个分类一起打接口
          onRefresh: () => _fetchOne(cat, force: true),
        ),
      ),
      SliverToBoxAdapter(child: _trendingBody(cat, items, loading, failed)),
    ];
  }

  Widget _trendingBody(TrendingCategory cat, List<TrendingItem> items, bool loading, bool failed) {
    // 有旧数据时刷新不切骨架：画面不跳，转圈在 rail 头里已经给了
    if (loading && items.isEmpty) {
      return const SizedBox(
        height: _kRailHeight,
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white24),
          ),
        ),
      );
    }

    if (failed && items.isEmpty) {
      // 内联一行提示，只重试该分类 —— 一个榜挂了不该连累其他榜和继续观看区
      return InkWell(
        onTap: () => _fetchOne(cat, force: true),
        child: SizedBox(
          height: 92,
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline, size: 15, color: Colors.white30),
                const SizedBox(width: 6),
                Text('榜单加载失败，点击重试',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Colors.white.withValues(alpha: 0.55),
                    )),
              ],
            ),
          ),
        ),
      );
    }

    if (items.isEmpty) {
      // 非 loading 非 failed 的空（理论上到不了这里），给个中性占位防止高度塌陷
      return const SizedBox(height: 60);
    }

    return SizedBox(
      height: _kRailHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (context, i) {
          final item = items[i];
          return _TrendingCard(
            item: item,
            // 缓存里的 rank 坏了会归 0，拿「下标 + 1」兜底，角标不至于显示 0
            displayRank: item.rank >= 1 ? item.rank : i + 1,
            onTap: () {
              // 榜内剧名走 requestBrowseSearch：跳到分类 tab 并聚合搜索这部剧
              // 的所有播放源 —— 豆瓣只给「什么火」，片源要靠自己的 CMS 聚合。
              LibraryState.of(context, listen: false).requestBrowseSearch(item.title);
            },
          );
        },
      ),
    );
  }
}

/// rail 头：左竖条 + 标题（+ 可选的单分类刷新钮）。样式沿用旧首页的 _RailHeader。
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.loading = false, this.onRefresh});

  final String title;

  /// 该分类正在加载：刷新钮换成小转圈，同时天然禁掉连点。
  final bool loading;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 8, 8),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 14,
            decoration: BoxDecoration(
              color: const Color(0xFF00CC36),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
          if (loading)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white38),
              ),
            )
          else if (onRefresh != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '刷新$title榜',
              iconSize: 17,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              icon: const Icon(Icons.refresh, color: Colors.white38),
              onPressed: onRefresh,
            ),
        ],
      ),
    );
  }
}

/// 头图 banner：继续观看的第一条做 16:8 大图 + 底部渐变 + 进度 + 播放钮。
/// 样式沿用旧首页的 _HeroBanner。
class _ContinueHero extends StatelessWidget {
  const _ContinueHero({required this.item, required this.onTap});

  final MediaItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final poster = item.posterUrl;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: GestureDetector(
        onTap: onTap,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: AspectRatio(
            aspectRatio: 16 / 8,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (poster != null && poster.isNotEmpty)
                  Image.network(
                    poster,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFF1B1B22)),
                  )
                else
                  const ColoredBox(color: Color(0xFF1B1B22)),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Colors.black87],
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.bottomLeft,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 70, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          item.hasProgress
                              ? '看到 ${(item.progressRatio * 100).round()}% · 点击继续'
                              : '点击开始播放',
                          style: const TextStyle(color: Colors.white70, fontSize: 12),
                        ),
                        if (item.hasProgress) ...[
                          const SizedBox(height: 6),
                          ProgressBar(ratio: item.progressRatio),
                        ],
                      ],
                    ),
                  ),
                ),
                const Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: EdgeInsets.only(right: 18),
                    child: CircleAvatar(
                      radius: 23,
                      backgroundColor: Color(0xCC00CC36),
                      child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 30),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 榜单卡片：宽 110 竖版海报 + 左上角排名角标 + 标题一行 + 评分一行。
class _TrendingCard extends StatelessWidget {
  const _TrendingCard({required this.item, required this.displayRank, required this.onTap});

  final TrendingItem item;
  final int displayRank;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final poster = item.poster;
    final rating = item.rating;
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: _DiscoveryHomeScreenState._kCardWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                ClipRRect(
                  borderRadius: kCardRadius,
                  child: AspectRatio(
                    aspectRatio: 2 / 3,
                    child: poster == null
                        ? PosterFallback(title: item.title)
                        : _DoubanPoster(url: poster, title: item.title),
                  ),
                ),
                Positioned(top: 5, left: 5, child: _RankBadge(rank: displayRank)),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5, height: 1.25, color: Colors.white),
            ),
            const SizedBox(height: 2),
            // rating == null 表示「暂无评分」—— 别显示成刺眼的 0 分
            Text(
              rating != null ? '豆瓣 ${rating.toStringAsFixed(1)}' : '暂无评分',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: rating != null ? const Color(0xFFFFC53D) : Colors.white30,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 排名角标：前三名用主题绿底黑字（热度感），其余黑 54 底白字（不抢戏）。
class _RankBadge extends StatelessWidget {
  const _RankBadge({required this.rank});

  final int rank;

  @override
  Widget build(BuildContext context) {
    final top3 = rank <= 3;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: top3 ? const Color(0xFF00CC36) : Colors.black54,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        '$rank',
        style: TextStyle(
          fontSize: 11,
          height: 1.2,
          fontWeight: FontWeight.w800,
          color: top3 ? Colors.black : Colors.white,
        ),
      ),
    );
  }
}

/// 豆瓣海报两段式加载:
/// 第一段直连 doubanio(带 Referer+浏览器 UA 过防盗链);
/// 失败说明手机网络到 doubanio 的路不通(部分运营商网络会这样),
/// 第二段换 wsrv.nl 公共图片代理 —— 由它的服务器代取图,不受本地网络限制;
/// 再失败才落 PosterFallback 首字色块。
/// errorBuilder 里推进阶段必须在帧后回调做,build 中同步 setState 会炸。
class _DoubanPoster extends StatefulWidget {
  const _DoubanPoster({required this.url, required this.title});

  final String url;
  final String title;

  @override
  State<_DoubanPoster> createState() => _DoubanPosterState();
}

class _DoubanPosterState extends State<_DoubanPoster> {
  /// 0 = 直连带防盗链头;1 = wsrv.nl 代理;>=2 = 兜底色块
  int _stage = 0;

  @override
  Widget build(BuildContext context) {
    if (_stage >= 2) return PosterFallback(title: widget.title);
    final url = _stage == 0
        ? widget.url
        : 'https://wsrv.nl/?url=' + Uri.encodeComponent(widget.url);
    return Image.network(
      url,
      // 代理段不需要防盗链头:wsrv.nl 服务器去取图,Referer 是它自己的
      headers: _stage == 0 ? TrendingClient.posterHeaders : const {},
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _stage++);
        });
        // 本帧先兜底,下一帧换成代理地址重试
        return PosterFallback(title: widget.title);
      },
      loadingBuilder: (context, child, progress) {
        if (progress == null) return child;
        return const ColoredBox(
          color: Color(0xFF1B1B22),
          child: Center(
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white24),
            ),
          ),
        );
      },
    );
  }
}
