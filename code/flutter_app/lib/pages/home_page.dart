/// 首页：分类 Tab + 分页列表
library;

import 'package:flutter/material.dart';

import '../core/api.dart';
import '../core/layout.dart';
import '../core/models.dart';
import '../core/search/global_search.dart';
import '../core/search_history.dart';
import '../core/source/data_source.dart';
import '../core/source/registry.dart';
import '../core/source/zhuiju_source.dart';
import '../widgets/common.dart';
import '../widgets/feed_view.dart';
import '../widgets/page_bar.dart';
import '../widgets/search_source_rail.dart';
import '../widgets/source_switcher.dart';
import '../widgets/tv_focus.dart';
import '../theme.dart';
import 'detail_page.dart';
import '../core/tokens.dart';

/// 分类项。
///
/// 保留这个类只是为了兼容既有测试（tv_home_layout_test 会遍历 kCategories
/// 检查每种分类的布局）。运行时不再用它 —— 真正的分类来自当前数据源，
/// 见 [SourceRegistry.now].categories，因为不同源的分类体系完全不同：
/// 橘汁是 typeId1 = 20/21/22…，kanju 是 content_kind = movie/series…
class Category {
  final String id;
  final String name;
  const Category(this.id, this.name);
}

/// 橘汁频道快照，仅测试与兼容用。
///
/// 直接从 [kZhuijuCategories] 派生，不再手抄一份：v1.9.0 补「直播 /
/// Netflix / 漫剧」时这份快照忘了同步，`tv_home_layout_test` 遍历旧列表
/// 去断言「其他」这个已经不存在的频道，整套测试直接红。改成派生后，
/// 以后加减频道测试自动跟上。
final List<Category> kCategories = [
  for (final c in kZhuijuCategories) Category(c.id, c.name),
];

/// 热门搜索词（写死的兜底）
///
/// 接口没有热词榜，这几个词是长期在榜的剧/番，新装用户不知道搜什么时
/// 点一下就能看到内容。真实搜索过的词由 SearchHistory 排在它上面。
const List<String> kHotWords = [
  '尚公主',
  '仙逆',
  '凡人修仙传',
  '吞噬星空',
  '完美世界',
  '兰香如故',
];

class HomePage extends StatefulWidget {
  /// 仅测试用：替换真实接口请求
  ///
  /// 为什么留这个口子：PagedGrid 在 initState 就发请求，而 widget 测试
  /// 结束时只要还有未完成的定时器，`!timersPending` 断言就直接失败。
  /// Dio 在 fetch 内部会挂一个零时长定时器，用假 HttpClient 桩也拦不干净
  /// （请求链不止走 dart:io 这一层）。与其在测试里跟 Dio 内部实现缠斗，
  /// 不如让测试直接注入一个立即返回的 loader——布局测试本来就不该联网。
  @visibleForTesting
  final Future<List<Drama>> Function(int tabIndex, int page)? debugLoader;

  const HomePage({super.key, this.debugLoader});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    // 必须是复数的 TickerProviderStateMixin，不能是 Single。
    //
    // Single 版本只允许 `vsync: this` 被用**一次**，而这里每次换源都要
    // 重建 TabController（分类条数会变），于是第二次创建时 Flutter 直接
    // 抛 `_HomePageState is a SingleTickerProviderStateMixin but multiple
    // tickers were created`。
    //
    // 这个 bug 在「源编译在包里」的年代不会被触发：分类永远是同一套，
    // TabController 只建一次。改成本地零源 + 远端配置之后，
    // **首次冷启动就必然踩到**（零源起手 → 配置到达 → 重建），
    // 表现为一装就崩，且日志里只有这一句 ticker 报错，看不出和源有关。
    with TickerProviderStateMixin {
  /// 当前数据源的分类。换源后条数会变（橘汁 7 个、kanju 7 个但内容不同），
  /// 所以 TabController 也必须跟着重建，不能是 late final。
  List<SourceCategory> get _cats => SourceRegistry.instance.now.categories;

  late TabController _tab = TabController(length: _cats.length, vsync: this);

  final Map<int, GlobalKey<PagedGridState>> _keys = {};

  /// 榜单视图的 key。「推荐」Tab 在支持榜单的源上不走 PagedGrid，
  /// 而是走 FeedView（多分区编排流），刷新要单独找它的 State。
  final Map<int, GlobalKey<FeedViewState>> _feedKeys = {};

  /// 当前源是否支持榜单流（kanju 有、橘汁没有）
  bool get _hasFeed => SourceRegistry.instance.now is SectionedFeed;

  /// 第 [i] 个 Tab 是否该走榜单视图。
  ///
  /// 只有「推荐」（分类 id 为空）走榜单——其余分类是真正的
  /// content_kind 筛选，服务端给的是扁平列表，用榜单区反而更绕。
  bool _isFeedTab(int i) {
    if (!_hasFeed) return false;
    final cats = _cats;
    if (i >= cats.length) return false;
    return cats[i].id.isEmpty;
  }

  /// 当前 Tab 下标。TV 下要靠它决定「哪个网格的第一张卡拿初始焦点」：
  /// TabBarView 会把相邻页一起留在树上，若每个网格都 autofocus，
  /// 两个页面会争夺焦点，光标可能跑到看不见的隔壁 Tab。见 PagedGrid。
  int _tabIndex = 0;

  /// 上一次构建分类条时的源快照。
  ///
  /// 后台刷新会成功 `apply()` 一份同 id、同分类的新配置。注册表按语义
  /// 必须通知（否则换域名不生效），但首页不该因此回第一个分类、丢掉
  /// 已翻的页和滚动位置。监听触发时 `registry.now` 已是新对象，拿不到
  /// 旧分类，只能在监听之前留一份快照。
  String _boundSourceId = '';
  List<String> _boundCategoryIds = const <String>[];
  bool _boundHasFeed = false;

  /// TV 下已经访问过的分类下标。
  ///
  /// TV 布局用 IndexedStack 而不是 TabBarView（见 _buildTv 的说明），
  /// 而 IndexedStack 会把 children 全部实例化 —— 7 个分类就等于
  /// 开机瞬间并发 7 个列表请求。这里只构建用户真正点过的分类，
  /// 没访问过的位置放空占位，既省流量又不影响保活。
  final Set<int> _visited = {0};

  @override
  void initState() {
    super.initState();
    _rememberSource(SourceRegistry.instance.now);
    _tab.addListener(_onTabChanged);
    SourceRegistry.instance.current.addListener(_onSourceChanged);
  }

  /// 记下当前源的分类骨架，供下一次 `current` 通知判断是「后台更新」
  /// 还是「用户切源」。只记 id 和能力，不记对象：插件刷新每次都会构造
  /// 新的 `RemoteJsSource`，对象比较必然不同。
  void _rememberSource(DataSource s) {
    _boundSourceId = s.id;
    _boundCategoryIds = s.categories.map((c) => c.id).toList(growable: false);
    _boundHasFeed = s is SectionedFeed;
  }

  static bool _sameIds(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 注册表的 `current` 变化有两种，必须分开处理：
  ///
  ///   1. **同一源的后台刷新**：配置里同 id 换实例（域名/脚本可能变了）。
  ///      这时要重建 FeedView 让它拿到新 loader，但不能把用户从当前
  ///      分类踢回第一页，也不能丢掉已翻的页和滚动位置。
  ///   2. **真正切源 / 配置结构变了**：分类条可能完全不同，旧列表属于
  ///      另一个源，必须重建控制器并丢弃旧 key，避免串源。
  ///
  /// 旧实现把所有情况都走第 2 条，于是启动后台刷新完成时用户会莫名
  /// 回到「推荐」；main.dart 注释里「不动当前页面」的说法并不成立。
  void _onSourceChanged() {
    if (!mounted) return;
    final now = SourceRegistry.instance.now;
    final newIds = now.categories.map((c) => c.id).toList(growable: false);
    final newHasFeed = now is SectionedFeed;

    final sameSource = now.id == _boundSourceId &&
        _boundHasFeed == newHasFeed;
    final sameShape = sameSource && _sameIds(_boundCategoryIds, newIds);

    // 旧下标对应的分类 id。按 id 而不是按下标映射，分类重排时列表状态
    // 才能跟着正确的分类走，不会把「电影」的滚动态套到「剧集」上。
    final oldIndex = _tabIndex < _boundCategoryIds.length ? _tabIndex : 0;
    final selectedId = oldIndex < _boundCategoryIds.length
        ? _boundCategoryIds[oldIndex]
        : '';
    final newIndexOf = <String, int>{};
    for (var i = 0; i < newIds.length; i++) {
      newIndexOf.putIfAbsent(newIds[i], () => i);
    }
    // 真正换源时分类 id 只是巧合相同，含义未必一样（'1' 在 A 源是
    // 电影、在 B 源可能是剧集），必须回到第一页；只有同一源的后台
    // 刷新才按分类 id 恢复选中项。
    var newIndex = 0;
    if (sameSource) {
      newIndex = sameShape ? oldIndex : (newIndexOf[selectedId] ?? 0);
    }
    if (newIndex >= newIds.length) newIndex = 0;

    final nextKeys = <int, GlobalKey<PagedGridState>>{};
    final nextFeedKeys = <int, GlobalKey<FeedViewState>>{};
    final nextVisited = <int>{};
    if (sameSource) {
      void remap<K extends State<StatefulWidget>>(
        Map<int, GlobalKey<K>> from,
        Map<int, GlobalKey<K>> to,
      ) {
        from.forEach((i, key) {
          if (i >= _boundCategoryIds.length) return;
          final mapped = newIndexOf[_boundCategoryIds[i]];
          if (mapped != null) to[mapped] = key;
        });
      }
      remap(_keys, nextKeys);
      remap(_feedKeys, nextFeedKeys);
      for (final i in _visited) {
        if (i >= _boundCategoryIds.length) continue;
        final mapped = newIndexOf[_boundCategoryIds[i]];
        if (mapped != null) nextVisited.add(mapped);
      }
    } else {
      nextVisited.add(0);
    }
    nextVisited.add(newIndex);

    // 分类条长度或选中项变了才换控制器；纯刷新保留同一个控制器，
    // 它的 index 与 _tabIndex 天然一致，也不会打断正在进行的 Tab 动画。
    if (!sameShape || _tab.length != newIds.length) {
      _tab.removeListener(_onTabChanged);
      _tab.dispose();
      _tab = TabController(
        length: newIds.length,
        vsync: this,
        initialIndex: newIndex,
      );
      _tab.addListener(_onTabChanged);
    }

    setState(() {
      _tabIndex = newIndex;
      _visited
        ..clear()
        ..addAll(nextVisited);
      _keys
        ..clear()
        ..addAll(nextKeys);
      _feedKeys
        ..clear()
        ..addAll(nextFeedKeys);
      _rememberSource(now);
    });
  }

  void _onTabChanged() {
    if (_tab.index == _tabIndex) return;
    setState(() => _tabIndex = _tab.index);
  }

  /// TV 切换分类：不经过 TabController，直接改下标
  void _selectCategory(int i) {
    if (i == _tabIndex) return;
    setState(() {
      _tabIndex = i;
      _visited.add(i);
    });
    // TabController 同步一下，避免之后若切回触摸布局时角标对不上
    if (_tab.index != i) _tab.index = i;
  }

  @override
  void dispose() {
    _tab.removeListener(_onTabChanged);
    _tab.dispose();
    SourceRegistry.instance.current.removeListener(_onSourceChanged);
    super.dispose();
  }

  void _open(Drama d, [String heroTag = '']) {
    // 按条目自己的来源打开详情：用户可能刚切了源，但列表里这张卡
    // 还是旧源的结果，用「当前源」去查必然 404。
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => DetailPage(
        dramaId: d.id,
        title: d.name,
        sourceId: d.sourceId.isEmpty ? SourceRegistry.instance.now.id : d.sourceId,
        // 海报共享元素转场：tag 由列表页算好后透传（见 posterHeroTag），
        // initialCover 让详情页首帧就有图可落，Hero 不会飞向空白框。
        heroTag: heroTag,
        initialCover: d.cover.best,
      ),
    ));
  }

  Future<List<Drama>> _loader(int tabIndex, int page) {
    // 测试注入优先：布局测试不该联网，也不该在树上留定时器
    final injected = widget.debugLoader;
    if (injected != null) return injected(tabIndex, page);

    final cats = _cats;
    if (tabIndex >= cats.length) return Future.value(const <Drama>[]);
    final c = cats[tabIndex];
    final src = SourceRegistry.instance.now;
    if (c.id.isEmpty) {
      // 推荐 = 空关键词，两个源的语义一致（给我热门）
      return src.search('', page: page);
    }
    return src.category(c.id, page: page);
  }

  /// 刷新当前 Tab（TV 的刷新按钮用）
  ///
  /// 只刷当前 Tab —— 把 7 个分类全部重新请求一遍既慢又浪费流量。
  /// 榜单 Tab 与网格 Tab 是两种 State，要分别找。
  void _refreshCurrent() {
    if (_isFeedTab(_tabIndex)) {
      _feedKeys[_tabIndex]?.currentState?.refresh();
      return;
    }
    final key = _keys[_tabIndex];
    final state = key?.currentState;
    if (state == null) return;
    state.refresh();
  }

  /// 构建第 [i] 个 Tab 的内容：榜单或分页网格
  ///
  /// 两个视图都实现 refresh()，但类型不同，所以调用方各拿各的 key。
  /// [padding] 只对网格生效——榜单要贴边横向滚动，左右留白由
  /// FeedView 内部给每一行单独加，塞进外层 padding 会把滚动截断。
  Widget _tabBody(int i, {required EdgeInsets padding}) {
    // 错误页的出路：重试 + 换源。
    //
    // 为什么列表页必须给「换源」：重试只对瞬时抖动有效。整个源站下线时
    // （2026-11-17 橘汁主域名整站 502），用户点多少次重试都是同一个错，
    // 而能真正解决问题的一步就是换源。原来这一步藏在「我的 → 数据源」
    // 三层菜单后面，等于让用户自己想办法。
    final errorAction = FilledButton(
      onPressed: _pickSource,
      child: const Text('换个数据源'),
    );

    if (_isFeedTab(i)) {
      final key = _feedKeys.putIfAbsent(i, () => GlobalKey<FeedViewState>());
      return FeedView(
        key: key,
        loader: feedLoaderOf(SourceRegistry.instance.now),
        onTap: _open,
        autoFocusFirst: i == _tabIndex,
        errorAction: errorAction,
        errorHint: '如果重试多次都失败，可能是这个源站暂时下线了。'
            '换一个数据源通常立刻就能用。',
      );
    }
    final key = _keys.putIfAbsent(i, () => GlobalKey<PagedGridState>());
    return PagedGrid(
      key: key,
      loader: (p) => _loader(i, p),
      onTap: _open,
      // 每个 Tab 一个独立命名空间：推荐和分类页会收录同一部剧，
      // 而 TabBarView 会把相邻页保活，同 tag 会让 Hero 断言失败。
      heroScope: 'home-$i',
      autoFocusFirst: i == _tabIndex,
      padding: padding,
      errorAction: errorAction,
      errorHint: '如果重试多次都失败，可能是这个源站暂时下线了。'
          '换一个数据源通常立刻就能用。',
    );
  }

  /// 弹出数据源切换面板并应用选择。
  ///
  /// 抽出来是因为有两条入口：顶部胶囊、以及列表错误页的「换个数据源」。
  /// 两处逻辑必须一致（都要走 `select` 触发 `_onSourceChanged` 重建
  /// TabController），分开写迟早分叉。
  Future<void> _pickSource() async {
    final picked = await showSourceSwitcher(context);
    if (picked == null) return;
    if (identical(picked, SourceRegistry.instance.now)) return;
    await SourceRegistry.instance.select(picked);
  }

  @override
  Widget build(BuildContext context) {
    final tv = isTv(context);
    if (tv) return _buildTv(context);

    // 宽屏下左侧导航栏已有品牌区，AppBar 不再重复写「4K追剧」，
    // 把横向空间让给分类 Tab。
    final wide = useSideNav(context);
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: wide ? null : const Text('4K追剧'),
        toolbarHeight: wide ? 54 : null,
        bottom: TabBar(
          controller: _tab,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          dividerColor: Colors.transparent,
          tabs: _cats.map((e) => Tab(text: e.name)).toList(),
        ),
        actions: [
          // 数据源快速切换（用户 2026-11-13 要求：原来只能进设置页换，太深）
          _sourceChip(context),
          IconButton(
            icon: const Icon(Icons.search_rounded),
            tooltip: '搜索',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SearchPage()),
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: TabBarView(
        controller: _tab,
        children: List.generate(_cats.length, (i) {
          // 榜单 Tab 的左右留白交给 FeedView 自己控制（它要贴边滚动），
          // 网格 Tab 沿用原来的内边距。
          return _tabBody(
            i,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
          );
        }),
      ),
    );
  }

  /// 顶部「当前数据源」胶囊 —— 点开就是快速切换面板。
  ///
  /// 为什么用胶囊显示源名而不是一个图标：
  /// 用户换源后最容易产生的疑问是「我现在到底在用哪个源」。一个通用
  /// 的 `dns` 图标点开才知道当前是谁，等于每次都要多点一次。直接写名字
  /// 既省一次点击，也天然表明「这里可点」。
  ///
  /// 名字必须截断：数据源名最长的是「可可影视（需源站在线）」，
  /// 在窄屏上和搜索按钮并排会挤爆 AppBar。限宽 + ellipsis。
  Widget _sourceChip(BuildContext context) {
    return ValueListenableBuilder<DataSource>(
      valueListenable: SourceRegistry.instance.current,
      builder: (c, src, _) {
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: InkWell(
            borderRadius: BorderRadius.circular(R.pill),
            // 统一走 _pickSource：切源要重建 TabController 并丢弃所有旧网格，
            // 这在 _onSourceChanged 里已集中处理，这里只负责发起。
            onTap: _pickSource,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 132),
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              decoration: BoxDecoration(
                color: context.palette.card,
                borderRadius: BorderRadius.circular(R.pill),
                border: Border.all(color: context.palette.divider),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.dns_rounded, size: 14, color: kAccent),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      src.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Ts.caption,
                        fontWeight: FontWeight.w600,
                        color: context.palette.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.expand_more_rounded,
                    size: 15,
                    color: context.palette.textDim,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// TV 首页：顶部横向频道条 + 下方海报墙
  ///
  /// 为什么不用 TabBarView：
  ///   1. 电视上滑动手势几乎没有（遥控器没有「横划」），TabBarView 的
  ///      翻页能力等于白给，只剩「点 Tab 切换」这一个入口；
  ///   2. TabBarView 会把相邻页一起留在树上并参与布局，配合 IndexedStack
  ///      的按需构建反而更省 —— 只实例化用户真正看过的分类。
  ///
  /// 布局对照 TV 版参考图：左侧导航在 RootPage 的 _SideRail（已存在），
  /// 这里负责右侧内容区的「频道胶囊行 + 海报网格」。
  Widget _buildTv(BuildContext context) {
    return Scaffold(
      backgroundColor: context.palette.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _tvChannelBar(context),
            Expanded(
              child: IndexedStack(
                index: _tabIndex,
                children: List.generate(_cats.length, (i) {
                  // 没访问过的分类不构建：IndexedStack 会实例化所有
                  // children，7 个分类等于开机并发 7 个请求。
                  if (!_visited.contains(i)) {
                    return const SizedBox.shrink();
                  }
                  return ExcludeFocus(
                    // 非当前分类必须摘掉焦点子树：IndexedStack 不绘制
                    // 非当前页，但焦点系统不认「看不见」，遥控器会走进
                    // 隐藏页的卡片，表现为「按方向键没反应」。
                    excluding: i != _tabIndex,
                    child: TickerMode(
                      enabled: i == _tabIndex,
                      child: _tabBody(
                        i,
                        padding: const EdgeInsets.fromLTRB(6, 8, 24, 28),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶部频道条：频道胶囊 + 右侧搜索/刷新
  ///
  /// 只放**真实生效**的筛选维度。参考图里还有一排「排序方式
  /// （最新/高分/最热/日热度/周热度/月热度）」和「更多筛选」，
  /// 实测本接口对这些参数全部忽略（见 test/api_probe_test.dart：
  /// 10 个参数逐个试过，返回的前 5 条 id 与基准完全一致）。
  /// 摆一排点了没反应的按钮，比不摆更糟，所以这里不做。
  Widget _tvChannelBar(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
      child: Row(
        children: [
          Text(
            '频道',
            style: TextStyle(fontSize: Ts.subtitle, color: context.palette.textDim),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < _cats.length; i++) ...[
                    _tvChannelChip(context, i),
                    if (i != _cats.length - 1)
                      const SizedBox(width: 10),
                  ],
                ],
              ),
            ),
          ),
          TvFocusRing(
            radius: 26,
            child: IconButton(
              iconSize: 26,
              icon: const Icon(Icons.search_rounded),
              tooltip: '搜索',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SearchPage()),
              ),
            ),
          ),
          TvFocusRing(
            radius: 26,
            child: IconButton(
              iconSize: 26,
              icon: const Icon(Icons.dns_rounded),
              tooltip: '切换数据源：${SourceRegistry.instance.now.displayName}',
              onPressed: () async {
                final picked = await showSourceSwitcher(context);
                if (picked == null) return;
                await SourceRegistry.instance.select(picked);
              },
            ),
          ),
          TvFocusRing(
            radius: 26,
            child: IconButton(
              iconSize: 26,
              icon: const Icon(Icons.refresh_rounded),
              tooltip: '刷新',
              onPressed: _refreshCurrent,
            ),
          ),
        ],
      ),
    );
  }

  /// 单个频道胶囊
  ///
  /// 选中态用实心强调色（对照参考图里高亮的「电视剧」），
  /// 未选中是描边胶囊。电视上没有鼠标指针，选中与不选中必须有
  /// 明显的明度差，不能只靠一圈细边区分。
  Widget _tvChannelChip(BuildContext context, int i) {
    final active = i == _tabIndex;
    final label = _cats[i].name;
    final body = GestureDetector(
      onTap: () => _selectCategory(i),
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        // 跟随系统「减少动态效果」设置
        duration: motionOf(context, Motion.micro),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
        decoration: BoxDecoration(
          color: active ? kAccent : context.palette.card,
          borderRadius: BorderRadius.circular(R.card),
          border: Border.all(
            color: active ? kAccent : context.palette.divider,
            width: 1.2,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: Ts.subtitle,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
            // 选中时压在橙底上必须用深色前景，用 palette.bg 在浅色
            // 主题下会是浅灰压橙，对比度不足（同 kOnAccent 的注释）
            color: active ? kOnAccent : context.palette.onSurface,
          ),
        ),
      ),
    );
    return TvFocus(
      radius: 9,
      onActivate: () => _selectCategory(i),
      child: body,
    );
  }
}

/// 搜索页
class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final _input = TextEditingController();
  final _focus = FocusNode();

  List<Drama> _result = const [];
  bool _loading = false;
  bool _searched = false;
  String? _err;

  /// 全局搜索进度：「已搜 12/19 源」。渐进刷新时显示在结果上方，
  /// 让用户知道后面还有源在路上，而不是以为就这些结果。
  GlobalSearchProgress? _progress;

  /// 各源失败的简要说明，用于状态行（如「2 个源无响应」）。
  /// 单源失败不影响已拿到的结果，只在状态行轻描淡写地提一句。
  int _failedCount = 0;

  /// 所有已注册源都不支持搜索时的一次性说明。全局搜索下这种情况少见，
  /// 但存在（比如只配了一个站方没开放搜索的源），此时不该说「没找到」。
  String _blocked = '';

  /// 当前选中的源 id（空串 = 「全部」）。
  ///
  /// 切源**不重新搜索**：全部页已经把每个源的第 1 页拉回来了，切过去
  /// 只是换个视图看缓存，必须秒开。只有点「下一页」才发新请求。
  String _selectedSourceId = '';

  /// 每源未跨源去重的原始结果（来自 [GlobalSearchProgress.perSource]）。
  ///
  /// 不能拿 [_result] 按 sourceId 过滤来当单源结果：全部页会把同名同
  /// 年份的剧合并成一条只带一个 sourceId，过滤后「看剧 42 条」会变成
  /// 38 条，左栏数字与列表对不上。
  Map<String, List<Drama>> _perSource = const {};

  /// 单源视图的分页缓存：`_srcPages[n]` 是第 n+1 页。
  ///
  /// 存成「按页分组」而不是一个拍平的大列表，是为了让「上一页」能真的
  /// 回到上一页 —— 拍平后只知道总数，算不出第 N 页的边界。
  final List<List<Drama>> _srcPages = <List<Drama>>[];

  /// 单源视图当前页（从 1 开始）
  int _srcPage = 1;

  /// 单源翻页请求进行中
  bool _srcPaging = false;

  /// 第 1 页之后是否还能翻。靠「上一页返回条数是否够一页」推断 ——
  /// 各源的搜索接口都不返回总数，没有更好的判据。
  bool _srcHasNext = false;

  /// 单源翻页失败的原因（人话）。非空时在结果区顶部显示一行，
  /// 但**不清空已经拿到的结果**：翻页失败不该把用户看了一半的内容抹掉。
  String? _srcErr;

  /// 请求序号：只认最后一次发起的搜索。
  ///
  /// 没有它会出两种错：
  ///   1. 快速连着搜两次（改关键词再回车），先发的那个如果后回来，
  ///      会把后发的结果覆盖掉——界面上显示的是上一次的词。
  ///   2. 搜索进行中点「清空」，请求还在飞，回来后又把结果填回去，
  ///      清空等于没生效。
  /// 每次发起 +1，回来时对不上就直接丢弃。
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _doSearch([String? kw]) async {
    final q = (kw ?? _input.text).trim();
    if (q.isEmpty) return;
    _input.text = q;

    // 落一条搜索历史：用户下次进搜索页直接点，不用重打
    SearchHistory.instance.add(q);
    final seq = ++_seq;
    setState(() {
      _loading = true;
      _searched = true;
      _err = null;
      _result = const [];
      _progress = null;
      _failedCount = 0;
      _blocked = '';
      // 新的一轮搜索要让源选择、分页缓存全部归零：
      // 留着上一次的选中源会出现「搜新词却停在旧源的空列表」。
      _selectedSourceId = '';
      _perSource = const {};
      _srcPages.clear();
      _srcPage = 1;
      _srcPaging = false;
      _srcHasNext = false;
      _srcErr = null;
    });
    try {
      final result = await GlobalSearchService.instance.search(
        q,
        onPartial: (partial, progress) {
          // 连点/清空后旧请求的回调一律丢弃，否则会覆盖新词的结果
          if (!mounted || seq != _seq) return;
          setState(() {
            _result = partial;
            _progress = progress;
            _perSource = progress.perSource;
          });
        },
      );
      if (!mounted || seq != _seq) return;
      setState(() {
        _result = result.results;
        _progress = result.progress;
        _perSource = result.progress.perSource;
        _failedCount = result.failed.length;
        _loading = false;
        // 全部源都不支持搜索时，取第一个源给出的解释文案。
        if (result.allUnsupported) {
          final first = SourceRegistry.all.firstWhere(
            (s) => s is SearchUnsupported,
            orElse: () => SourceRegistry.all.first,
          );
          _blocked = first is SearchUnsupported
              ? (first as SearchUnsupported).searchUnsupportedHint
              : '当前源不支持搜索';
        }
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      // 全局搜索把单源异常都吞了，能走到这里只有整体性问题
      setState(() {
        _loading = false;
        _err = friendlyError(e);
      });
    }
  }

  /// 切换左侧源。**不发请求**，直接用全部页已经拿到的第 1 页数据。
  void _selectSource(String id) {
    if (id == _selectedSourceId) return;
    setState(() {
      _selectedSourceId = id;
      _srcErr = null;
      _srcPage = 1;
      _srcPages.clear();
      if (id.isNotEmpty) {
        final first = _perSource[id] ?? const <Drama>[];
        if (first.isNotEmpty) _srcPages.add(first);
        // 够一整页才可能还有下一页；不足一页说明这就是全部。
        _srcHasNext = first.length >= _srcPageSize && _supportsPaging(id);
      } else {
        _srcHasNext = false;
      }
    });
  }

  /// 每源第 1 页的条数。与全局搜索的 perSourceLimit 必须一致，
  /// 否则「够不够一页」的判断会错（判少了会吞掉真实存在的下一页）。
  static const int _srcPageSize = kGlobalSearchPerSourceLimit;

  /// 该源是否支持翻页（不支持的在 [DataSource] 上用可选接口声明）。
  bool _supportsPaging(String sourceId) {
    for (final s in SourceRegistry.all) {
      if (s.id == sourceId) return s is! SearchSinglePage;
    }
    return true;
  }

  /// 单源视图翻页。
  ///
  /// 只打**一个**源的接口，所以几百毫秒就回来 —— 这正是「全部页不分页、
  /// 单源页分页」这个设计的立足点。全部页翻页要让 19 个源同时翻，
  /// 慢且各源分页语义不统一。
  Future<void> _srcGo(int delta) async {
    final sid = _selectedSourceId;
    if (sid.isEmpty || _srcPaging) return;
    final target = _srcPage + delta;
    if (target < 1) return;

    // 已经缓存过这一页（用户来回翻）→ 直接切，不发请求
    if (target <= _srcPages.length) {
      setState(() {
        _srcPage = target;
        _srcErr = null;
        _srcHasNext = _srcPages.length > target ||
            _srcPages[target - 1].length >= _srcPageSize;
      });
      return;
    }

    // 只能顺序翻：各源都没有「跳页」语义，也没有总数
    if (target != _srcPages.length + 1) return;

    final seq = _seq;
    setState(() {
      _srcPaging = true;
      _srcErr = null;
    });
    try {
      final src = SourceRegistry.all.firstWhere((s) => s.id == sid);
      final list = await src.search(_input.text.trim(), page: target).timeout(
            kGlobalSearchPerSourceTimeout,
          );
      if (!mounted || seq != _seq) return;
      setState(() {
        _srcPaging = false;
        _srcPages.add(List<Drama>.unmodifiable(list));
        _srcPage = target;
        // 满页才认为还有下一页：各源不返回总数，这是唯一可靠的判据
        _srcHasNext = list.length >= _srcPageSize;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      // 翻页失败**不清空已有结果**：用户可能正在看第 1 页的内容，
      // 抹掉它换一个错误页是更糟的体验。只在顶部加一行说明。
      setState(() {
        _srcPaging = false;
        _srcErr = friendlyError(e);
      });
    }
  }

  /// 当前应该渲染的列表。
  List<Drama> get _visibleResults {
    if (_selectedSourceId.isEmpty) return _result;
    if (_srcPages.isEmpty) return const <Drama>[];
    return _srcPages[_srcPage - 1];
  }

  /// 左侧导航项。只包含**有结果**的源 + 「全部」。
  ///
  /// 超时/无结果的源不列：点进去必然是空屏，列出来只是制造一次失望。
  /// 它们的数量折成左栏底部的 footNote。
  List<SourceRailItem> _railItems() {
    final items = <SourceRailItem>[
      SourceRailItem(id: '', label: '全部', count: _result.length),
    ];
    final entries = _perSource.entries.toList()
      ..sort((a, b) {
        final c = b.value.length.compareTo(a.value.length);
        if (c != 0) return c;
        // 条数相同按名字排，避免每次搜索顺序随机跳动
        return _sourceLabel(a.key).compareTo(_sourceLabel(b.key));
      });
    for (final e in entries) {
      items.add(SourceRailItem(
        id: e.key,
        label: _sourceLabel(e.key),
        count: e.value.length,
      ));
    }
    return items;
  }

  /// 清空输入：同时让在飞的请求作废，否则它回来还会把结果填上。
  void _clear() {
    _seq++;
    setState(() {
      _input.clear();
      _result = const [];
      _searched = false;
      _loading = false;
      _err = null;
      _progress = null;
      _failedCount = 0;
      _blocked = '';
      _selectedSourceId = '';
      _perSource = const {};
      _srcPages.clear();
      _srcPage = 1;
      _srcPaging = false;
      _srcHasNext = false;
      _srcErr = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Padding(
          padding: const EdgeInsets.only(right: 12),
          child: TextField(
            controller: _input,
            focusNode: _focus,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _doSearch(),
            style: const TextStyle(fontSize: Ts.bodyLg),
            decoration: InputDecoration(
              hintText: '搜索影片、剧名',
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: IconButton(
                icon: const Icon(Icons.close_rounded, size: 18),
                onPressed: _clear,
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => _doSearch(),
            child: const Text('搜索'),
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading && _result.isEmpty) return const Loading();
    if (_err != null) {
      return ErrorView(message: _err!, onRetry: () => _doSearch());
    }
    if (!_searched) {
      return _hotWords();
    }
    if (_blocked.isNotEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: EmptyView(
          text: '这个源搜不了',
          hint: _blocked,
          action: ActionChip(
            label: const Text('返回首页换个源',
                style: TextStyle(fontSize: Ts.bodySm)),
            backgroundColor: context.palette.card,
            side: BorderSide.none,
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
      );
    }
    if (_result.isEmpty) {
      // 空屏必须给出路。搜不到时用户原来的唯一动作是「返回」，
      // 等于把「再试一次」的成本全丢给用户自己。这里直接把热词摆出来，
      // 点一下就是一个新的有效查询。
      return SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: EmptyView(
          text: '没找到「${_input.text.trim()}」',
          hint: '换个说法试试，或从下面这些开始',
          action: Wrap(
            alignment: WrapAlignment.center,
            spacing: 9,
            runSpacing: 9,
            children: kHotWords
                .map((w) => ActionChip(
                      label: Text(w, style: const TextStyle(fontSize: Ts.bodySm)),
                      backgroundColor: context.palette.card,
                      side: BorderSide.none,
                      onPressed: () => _doSearch(w),
                    ))
                .toList(),
          ),
        ),
      );
    }
    final prog = _progress;
    final tv = isTv(context);
    final rail = _railItems();
    final visible = _visibleResults;
    final single = _selectedSourceId.isNotEmpty;

    // 左栏底部的小字：说清楚「有几个源没回来」，但不必为它们留可点项。
    // 只统计**失败**的源（超时/报错）；搜成功但 0 结果的源没必要提，
    // 那是「这个源确实没有」，不是异常。
    final footNote = _failedCount > 0 ? '$_failedCount 个源无响应' : '';

    // 进度行：全部页显示汇总，单源页显示该源自己的状态。
    final String status;
    if (single) {
      status = '${_sourceLabel(_selectedSourceId)} · 共 ${visible.length} 条'
          '${_srcPage > 1 ? '（第 $_srcPage 页）' : ''}';
    } else if (prog == null) {
      status = '';
    } else if (prog.finished) {
      status = '共 ${_result.length} 条 · ${prog.ok} 个源有结果';
    } else {
      status = '已搜 ${prog.done}/${prog.total} 个源 · 已找到 ${_result.length} 条';
    }

    return ContentClamp(
      child: Column(
        children: [
          if (status.isNotEmpty)
            Padding(
              padding: EdgeInsets.fromLTRB(tv ? 16 : 14, 8, 14, 2),
              child: Row(
                children: [
                  // 只有「全部」页还在收集中才转圈；单源页的数据早已到手，
                  // 这里转圈会让人以为在等网络
                  if (!single && !(prog?.finished ?? true)) ...[
                    const SizedBox(
                      width: 11,
                      height: 11,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: Ts.caption,
                          color: context.palette.textDim),
                    ),
                  ),
                  if (_srcErr != null)
                    Flexible(
                      child: Text(
                        _srcErr!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: TextStyle(
                            fontSize: Ts.caption, color: context.palette.textDim),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SearchSourceRail(
                  items: rail,
                  selectedId: _selectedSourceId,
                  onSelect: _selectSource,
                  tv: tv,
                  footNote: footNote,
                  autofocus: true,
                ),
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        child: visible.isEmpty
                            ? EmptyView(
                                text: single
                                    ? '「${_sourceLabel(_selectedSourceId)}」没有结果'
                                    : '没找到',
                                hint: single
                                    ? '换一个源看看，或回到「全部」'
                                    : '换个词试试',
                              )
                            : GridView.builder(
                                padding: EdgeInsets.fromLTRB(
                                    tv ? 16 : 12, 6, 12, 16),
                                gridDelegate:
                                    posterGridDelegate(tv: tv),
                                itemCount: visible.length,
                                itemBuilder: (c, i) {
                                  final d = visible[i];
                                  // 每条结果都带自己的 sourceId，
                                  // 回详情打回对应源
                                  final srcId = d.sourceId.isEmpty
                                      ? (_selectedSourceId.isEmpty
                                          ? SourceRegistry.instance.now.id
                                          : _selectedSourceId)
                                      : d.sourceId;
                                  // tag 里必须带上 sourceId：搜索「全部」是
                                  // 多源混合，不同源的 id 可能撞号（都是数字 id），
                                  // 只用 id 做 tag 会在两个源都命中时冲突。
                                  final tag =
                                      posterHeroTag('search', '$srcId|${d.id}');
                                  return DramaCard(
                                    drama: d,
                                    heroTag: tag,
                                    // 按用户要求，单源页**也保留**来源角标。
                                    // 全部页必须标（混着 19 个源）；
                                    // 单源页虽只有一个源，但角标同时也提示了
                                    // 「这条走哪个源取详情」，保持一致更省心。
                                    sourceLabel: _sourceLabel(srcId),
                                    onTap: () =>
                                        Navigator.of(context).push(
                                            MaterialPageRoute(
                                      builder: (_) => DetailPage(
                                        dramaId: d.id,
                                        title: d.name,
                                        sourceId: srcId,
                                        heroTag: tag,
                                        initialCover: d.cover.best,
                                      ),
                                    )),
                                    // 网格第一张拿焦点；左栏 autofocus 会先抢到，
                                    // 网格这里只在没有左栏时才有意义
                                    autofocus: false,
                                  );
                                },
                              ),
                      ),
                      // 分页条只在单源视图出现：全部页翻页要 19 个源同时翻，
                      // 慢且各源分页语义不统一（详见 _srcGo 注释）
                      if (single)
                        _srcPaging
                            ? const Padding(
                                padding: EdgeInsets.symmetric(vertical: 14),
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2),
                                ),
                              )
                            : PageBar(
                                page: _srcPage,
                                hasPrev: _srcPage > 1,
                                hasNext: _srcHasNext,
                                onPrev: () => _srcGo(-1),
                                onNext: () => _srcGo(1),
                                total: visible.length,
                                tv: tv,
                                // 不支持翻页的源要说清楚原因，
                                // 否则用户会一直按「下一页」按到手酸
                                note: _supportsPaging(_selectedSourceId)
                                    ? ''
                                    : '该源不支持翻页，已显示全部结果',
                              ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// sourceId → 展示名。全局搜索结果跨源，角标要显示人能看懂的源名。
  String _sourceLabel(String sid) {
    final id = sid.isEmpty ? SourceRegistry.instance.now.id : sid;
    for (final s in SourceRegistry.all) {
      if (s.id == id) return s.displayName;
    }
    return id;
  }

  Widget _hotWords() {
    final tv = isTv(context);
    return ListView(
      padding: EdgeInsets.all(tv ? Ts.display : Ts.subtitle),
      children: [
        // 搜索历史排在热门之前：用户自己搜过的词，命中率远高于热词。
        // 没有历史时这一段整体不渲染（不留一个空标题）。
        ValueListenableBuilder<List<String>>(
          valueListenable: SearchHistory.instance.items,
          builder: (c, hist, _) {
            if (hist.isEmpty) return const SizedBox.shrink();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text('搜索历史',
                        style: TextStyle(
                            fontSize: tv ? Ts.subtitle : Ts.body,
                            color: context.palette.textDim)),
                    const Spacer(),
                    TvFocusRing(
                      radius: 14,
                      child: TextButton.icon(
                        onPressed: () => _confirmClearHistory(hist.length),
                        style: TextButton.styleFrom(
                          minimumSize: Size(0, tv ? 38 : 28),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          foregroundColor: context.palette.textDim,
                        ),
                        icon: Icon(Icons.delete_outline_rounded,
                            size: tv ? Ts.subtitle : Ts.bodyLg),
                        label: Text('清空',
                            style: TextStyle(fontSize: tv ? Ts.bodyLg : Ts.bodySm)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 9,
                  runSpacing: 9,
                  children: [
                    for (final w in hist)
                      _historyChip(w, tv),
                  ],
                ),
                SizedBox(height: tv ? 26 : 20),
              ],
            );
          },
        ),
        Text('热门搜索',
            style: TextStyle(
                fontSize: tv ? Ts.subtitle : Ts.body, color: context.palette.textDim)),
        const SizedBox(height: 12),
        Wrap(
          spacing: 9,
          runSpacing: 9,
          children: kHotWords
              .map((w) => TvFocusRing(
                    radius: 18,
                    child: ActionChip(
                      label: Text(w,
                          style: TextStyle(fontSize: tv ? Ts.subtitle : Ts.bodySm)),
                      backgroundColor: context.palette.card,
                      side: BorderSide.none,
                      // TV 下把热词做成更大的胶囊，遥控器好瞄准
                      padding: tv
                          ? const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5)
                          : null,
                      onPressed: () => _doSearch(w),
                    ),
                  ))
              .toList(),
        ),
      ],
    );
  }

  /// 一条历史关键词：点击即搜，右侧小叉单条删除
  ///
  /// 用自绘的胶囊而不是 InputChip：InputChip 的删除按钮在 TV 上
  /// 拿不到独立焦点，遥控器没法只删某一个词。这里把「搜」和「删」
  /// 做成两个可聚焦区域，遥控器左右就能走。
  Widget _historyChip(String w, bool tv) {
    final searchArea = GestureDetector(
      onTap: () => _doSearch(w),
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: EdgeInsets.fromLTRB(tv ? Ts.bodyLg : Ts.caption, tv ? 9 : 6, 4,
            tv ? 9 : 6),
        child: Text(w, style: TextStyle(fontSize: tv ? Ts.subtitle : Ts.bodySm)),
      ),
    );
    final delArea = GestureDetector(
      onTap: () => SearchHistory.instance.remove(w),
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: EdgeInsets.symmetric(
            horizontal: tv ? 8 : 5, vertical: tv ? 9 : 6),
        child: Icon(Icons.close_rounded,
            size: tv ? Ts.subtitle : Ts.body, color: context.palette.textDim),
      ),
    );

    final chip = Container(
      decoration: BoxDecoration(
        color: context.palette.card,
        borderRadius: BorderRadius.circular(R.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (tv) TvFocus(radius: 18, onActivate: () => _doSearch(w), child: searchArea) else searchArea,
          if (tv)
            TvFocus(
                radius: 18,
                onActivate: () => SearchHistory.instance.remove(w),
                child: delArea)
          else
            delArea,
        ],
      ),
    );
    if (tv) return TvFocusRing(radius: 18, child: chip);
    return chip;
  }

  /// 清空搜索历史前确认：这是本机数据，删了没法恢复
  Future<void> _confirmClearHistory(int count) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: context.palette.card,
        title: const Text('清空搜索历史？', style: TextStyle(fontSize: Ts.subtitle)),
        content: Text('将删除 $count 条搜索记录，此操作不可恢复。',
            style: TextStyle(fontSize: Ts.body, color: context.palette.textDim)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('清空', style: TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (ok == true) SearchHistory.instance.clear();
  }
}