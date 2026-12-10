/// 剧集详情页：多源切换 + 剧集列表
library;

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../core/api.dart';
import '../core/favorites.dart';
import '../core/history.dart';
import '../core/layout.dart';
import '../core/line_probe.dart';
import '../core/models.dart';
import '../core/playback_prefs.dart';
import '../core/search/global_search.dart';
import '../core/source/data_source.dart';
import '../core/source/offline_source.dart';
import '../core/source/registry.dart';
import '../core/source_picker.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/source_chip_bar.dart';
import '../widgets/tv_focus.dart';
import 'player_page.dart';
import '../core/tokens.dart';

class DetailPage extends StatefulWidget {
  final String dramaId;
  final String? title;

  /// 本剧所属数据源。
  ///
  /// 为什么必须由调用方传：收藏/历史可能横跨两个源，用户切了源之后
  /// 再去点一条旧收藏，若按「当前源」去查必然 404（id 体系完全不同）。
  /// 传空串表示「不知道来源」，此时退回当前源 —— 这也是升级前老数据
  /// 的路径（老收藏没有 sourceId 字段）。
  final String sourceId;

  /// 从「最近观看」进来时带上上次看到的信息，加载完成后自动
  /// 定位到该集并直接起播，不用用户再点一次。
  final int resumeEpisode;
  final String resumeSource;
  final int resumeSec;

  /// 从列表页透传的 Hero tag（空串 = 不做海报转场）
  ///
  /// 详情页自己算不出来：tag 里带页面命名空间（见 `posterHeroTag`），
  /// 只有发起 push 的那一页知道自己在哪个网格里。
  final String heroTag;

  /// 列表页已经拿到过的封面地址
  ///
  /// 详情接口要 1 秒左右才回来，这段时间里详情页如果只知道一个 id，
  /// 首帧就没有海报可画 —— 而 Hero 的落点必须在目标页第一帧存在，
  /// 否则整段转场直接失效。把列表已有的封面带过来，既补上了这个落点，
  /// 也顺带让详情页首屏不再是空白。
  final String initialCover;

  const DetailPage({
    super.key,
    required this.dramaId,
    this.title,
    this.sourceId = '',
    this.resumeEpisode = 0,
    this.resumeSource = '',
    this.resumeSec = 0,
    this.heroTag = '',
    this.initialCover = '',
  });

  /// 是否有续播意图
  bool get wantsResume => resumeEpisode > 0;

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  DramaDetail? _detail;
  String? _err;
  bool _loading = true;

  /// 本剧所属的数据源。取一次之后固定下来：
  /// 详情页加载过程中用户在别处切了源，这一页也应该继续用打开时那个源，
  /// 否则会拿 A 源的 id 去 B 源查，直接 404。
  late final DataSource _src =
      SourceRegistry.instance.byId(widget.sourceId);

  /// 当前选中的源显示名
  String? _curSource;

  /// 本剧的观看记录（没有就是 null）。
  ///
  /// 主流影视 App 的详情页都靠它做两件事，缺一件用户就得自己找：
  ///   1. 主按钮从「播放」变成「继续观看 第N集 12:34」；
  ///   2. 剧集网格里把正在看的那一集高亮出来。
  /// 没有账号体系，这个记录就是本机的 HistoryStore。
  WatchRecord? _record;

  /// 简介是否已展开（默认 3 行截断，主流 App 都有「展开」）
  bool _introExpanded = false;

  /// 剧集是否倒序显示。40 集以上的剧，最新一集在末尾，
  /// 每次进来都要滚到底，主流 App 都提供「倒序」切换。
  bool _epDesc = false;

  // ---------------- 线路探活 ----------------
  //
  // 详情页拿到的线路清单是「服务端有什么」，不是「什么能用」：
  // 看剧一部剧 24~33 条线路里固定有一批是死的（CDN 域名不解析 / 502 /
  // 换票给占位图），长得和好线路一模一样。这里进页面后并发实测一遍，
  // 把结论画在胶囊上，并让可播的、快的排到前面。
  //
  // 三条硬约束，改这里之前先读：
  //   1. **不阻塞首屏**。详情接口一回来就渲染，探活是背景任务，
  //      结果一条条贴上去。串行等完再渲染会让页面多转 5 秒圈。
  //   2. **不重排已交互的列表**。用户手指已经按在某个胶囊上时，
  //      整排位置突然变 → 点到隔壁线路。所以一旦用户手动选过源
  //      （[_userPickedLine]），顺序就钉死不再动。
  //   3. **有预算**。最多探 [kProbeMax] 条、总耗时 [kProbeBudget]；
  //      官方线每条都要过一次 resolve-line，探全量既慢又费配额。

  /// 线路名 → 探活结论（没有条目 = 还没测）
  final Map<String, LineProbeResult> _probes = {};

  /// 已测 / 计划测 的条数，用于「测速中 3/12」
  int _probeDone = 0;
  int _probeTotal = 0;

  /// 用户是否手动点过线路胶囊。点过之后不再自动重排、不再自动改默认源。
  bool _userPickedLine = false;

  /// 用户点选那一刻**屏幕上**的线路顺序（快照）。
  ///
  /// 以前这里只有一个 boolean：点过就退回站点原序，结果整排线路在点击同一帧
  /// 跳回原样 —— 2026-12-10 用户截图报的就是这个（「选中快的线路后整个排版
  /// 变一下」）。锁的必须是「看起来的顺序」，见 [orderByLocked]。
  List<String>? _lockedOrder;

  /// 正在为「换源打开」做全局搜索
  bool _switching = false;

  /// 换源过程的进度 / 失败说明（显示在错误页按钮旁）
  String _switchNote = '';

  /// 探活代次。离开页面 / 重新加载时 +1，让在跑的结果作废。
  int _probeGen = 0;

  static const int kProbeMax = 12;

  /// 探测总预算。2026-12-10 从 14s 提到 18s：单条线路现在会重试一次
  /// （见 `LineProber.probeMedia`），12s 的单条上限配 14s 总预算会出现
  /// 「第一波 4 条把预算吃光、后面 8 条一条都没测」。宁可多等 4 秒，
  /// 也别让面板上一半线路没有任何结论。
  static const Duration kProbeBudget = Duration(seconds: 18);

  /// 同时探测的线路数。
  ///
  /// 4 而不是 12：官方线每条要换一次票，并发太高时服务端按会话限流，
  /// 反而把「本身是好的」线路探成超时 —— 误杀比漏测贵得多。
  static const int _kProbeConcurrency = 4;

  @override
  void initState() {
    super.initState();
    // 先读本地记录：网络详情回来之前就能知道「上次看到哪一集」，
    // 主按钮不必先显示成「播放」再跳成「继续观看」。
    _readRecord();
    _load();
  }

  /// 从本机历史里取本剧的记录（没有则为 null）
  void _readRecord() {
    final id = widget.dramaId;
    for (final r in HistoryStore.instance.records.value) {
      if (r.dramaId == id) {
        if (mounted) setState(() => _record = r);
        return;
      }
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _err = null;
      _switchNote = '';
    });
    try {
      final d = await _src.detail(widget.dramaId);
      if (!mounted) return;
      setState(() {
        _detail = d;
        _loading = false;
        final m = d.sourcesByCn;
        if (m.isNotEmpty) {
          // 续播时优先停在用户上次看的那条源上。
          // 否则详情页高亮的是「默认源」、播放器播的是另一条源，
          // 选集面板里的集数对不上，用户会以为集数丢了。
          final rs = widget.resumeSource;
          _curSource = (rs.isNotEmpty && m.containsKey(rs))
              ? rs
              : _pickDefaultSource(m);
        }
      });
      // 从「最近观看」进来的：自动定位到那一集并起播
      if (widget.wantsResume) {
        _autoResume(d);
      }
      // 线路探活放最后、且不 await：它比首屏慢得多，等它就没有详情页了。
      // 续播（wantsResume）时不探 —— 那种情况用户已经要跳走了。
      if (!widget.wantsResume) unawaited(_startProbe(d));
    } catch (e) {
      // **必须留日志**：详情页曾经是这个项目里唯一的静默失败点 ——
      // 2026-12-10 用户从「最近播放」进来看到「连接超时」，而 app.log
      // 里一行都没有，只能靠猜是哪个源、哪个 id 挂了。
      debugPrint('[DETAIL] 加载失败 src=${_src.id} id=${widget.dramaId} '
          'title=${widget.title ?? ''} err=$e');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _err = friendlyError(e);
      });
    }
  }

  /// 出错时用来「换一个源打开同一部剧」的关键词。
  ///
  /// 只用剧名，不用 id：换源的意义就是**换一套 id 体系**，拿旧 id 去新源
  /// 查必然 404。没有剧名（某些入口只传了 id）就没法换，按钮不显示。
  ///
  /// **要剥掉副标题**：采集站的标题常带自家加工（「凡人修仙传：风起天南」），
  /// 拿去别的源搜基本命中不了；主名才是各站通用的键。
  String get _switchKeyword => switchSearchKeyword(widget.title ?? '');

  /// 错误页那句「那怎么办」。
  ///
  /// 原来这里只有「连接超时，请检查网络」—— 把源站域名失效说成用户的网络
  /// 问题，用户重试十次也一样。必须说清是**哪个源**、以及**换源**这个出路。
  String get _errHint {
    final base = _src is OfflineSource
        ? '这条记录原来所在的源已经不在了（停用，或源配置还没加载）。'
            '重试没用，换一个源打开同一部剧试试。'
        : '这条记录来自「${_src.displayName}」。连不上通常是该源域名失效'
            '或被网络拦截，重试多半还是超时。可以换一个源打开同一部剧。';
    final note = _switchNote.trim();
    return note.isEmpty ? base : '$base\n$note';
  }

  /// 错误页的第二个按钮：换源打开。
  Widget? _switchAction() {
    if (_switchKeyword.isEmpty) return null;
    return OutlinedButton.icon(
      onPressed: _switching ? null : _switchSource,
      icon: _switching
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.swap_horiz_rounded, size: 18),
      label: Text(_switching ? '正在查找…' : '换个源打开'),
    );
  }

  /// 加载失败后，把同一部剧换到别的源上打开。
  ///
  /// 为什么需要它：历史/收藏里存的是「当时那个源 + 那个 id」。源停用、
  /// 域名失效之后，这条记录点进去只有一句「连接超时」，重试一万次也一样
  /// —— 用户手上没有任何出口。全局搜一遍剧名，从别的源打开，是唯一
  /// 能让这条旧记录重新可用的办法。
  Future<void> _switchSource() async {
    final kw = _switchKeyword;
    if (kw.isEmpty) return;
    setState(() {
      _switching = true;
      _switchNote = '正在其他源查找「$kw」';
    });
    try {
      final res = await GlobalSearchService.instance.search(
        kw,
        onPartial: (_, p) {
          if (!mounted) return;
          if (p.done >= p.total) return;
          setState(() => _switchNote = '正在查找 ${p.done}/${p.total}');
        },
      );
      if (!mounted) return;
      // 优先「名字里真的含关键词」的命中，其次才退到第一个别的源：
      // 模糊搜索结果里前排常混进同演员/同系列的其他剧，直接取第一条
      // 会把用户带到另一部片子上去。
      Drama? hit;
      for (final d in res.results) {
        if (d.id.isEmpty) continue;
        if (d.sourceId == _src.id) continue;
        if (d.name.contains(kw)) {
          hit = d;
          break;
        }
        hit ??= d;
      }
      if (hit == null) {
        setState(() {
          _switching = false;
          _switchNote = res.allUnsupported
              ? '其他源都不支持搜索，没法自动换源'
              : '其他源没找到「$kw」，可以回搜索页手动找';
        });
        return;
      }
      // 闭包里类型提升会失效，先钉成非空局部变量
      final picked = hit;
      debugPrint('[DETAIL] 换源打开：${_src.id} → ${picked.sourceId} / ${picked.id}');
      setState(() => _switching = false);
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => DetailPage(
            dramaId: picked.id,
            title: picked.name,
            sourceId: picked.sourceId,
            initialCover: picked.cover.best,
          ),
        ),
      );
    } catch (e) {
      debugPrint('[DETAIL] 换源失败：$e');
      if (!mounted) return;
      setState(() {
        _switching = false;
        _switchNote = '换源失败：${friendlyError(e)}';
      });
    }
  }

  // ---------------- 线路探活 ----------------

  /// 对面板上的线路并发实测，结果一条条贴上去。
  ///
  /// 只探前 [kProbeMax] 条（按面板显示顺序）：后面的线路用户通常根本
  /// 翻不到，探了也是白花流量和配额。已测过的（5 分钟内同剧同线路）
  /// 直接复用缓存，来回跳详情页不会重测。
  Future<void> _startProbe(DramaDetail d) async {
    final gen = ++_probeGen;
    final sources = d.sourcesByCn;
    if (sources.isEmpty) return;

    // 与面板同序，保证「贴标签的顺序」和「用户看到的顺序」一致
    final names = sortedSourceNames(
      sources,
      pref: PlaybackPrefs.instance.linePref.value,
      policy: _src.lineOrderPolicy,
    );
    final targets = names.take(kProbeMax).toList();

    // 先吃掉缓存，命中的立刻显示，剩下的才发请求
    final pending = <String>[];
    final hit = <String, LineProbeResult>{};
    for (final n in targets) {
      final c = LineProbeCache.get(LineProbeCache.keyOf(d.id, n));
      if (c != null) {
        hit[n] = c;
      } else {
        pending.add(n);
      }
    }
    if (hit.isNotEmpty && mounted && gen == _probeGen) {
      setState(() {
        _probes.addAll(hit);
        _probeTotal = targets.length;
        _probeDone = hit.length;
      });
    }
    if (pending.isEmpty) {
      // 全是缓存命中：补一次默认源校正就收工
      _syncDefaultToHealthy();
      return;
    }

    if (mounted && gen == _probeGen) {
      setState(() {
        _probeTotal = targets.length;
        _probeDone = hit.length;
      });
    }

    // 每行取一条代表条目：第一条 path 像地址的（顺序即选集顺序）。
    DramaVideo? pickOf(String name) {
      for (final v in sources[name] ?? const <DramaVideo>[]) {
        if (v.pathLooksPlayable) return v;
      }
      return null;
    }

    final queue = List<String>.from(pending);
    final sw = Stopwatch()..start();

    Future<void> worker() async {
      while (queue.isNotEmpty) {
        if (!mounted || gen != _probeGen) return;
        // 预算用完就不再开新的探测；已经在飞的让它自然收尾
        if (sw.elapsed > kProbeBudget) return;
        final name = queue.removeAt(0);
        final v = pickOf(name);
        if (v == null) {
          _applyProbe(gen, name, const LineProbeResult.bad('没有可选条目'));
          continue;
        }
        final r = await LineProber.probe(source: _src, video: v);
        LineProbeCache.put(LineProbeCache.keyOf(d.id, name), r);
        _applyProbe(gen, name, r);
      }
    }

    await Future.wait(
      List.generate(_kProbeConcurrency, (_) => worker()),
    );
    if (!mounted || gen != _probeGen) return;
    // 预算用完时可能还有几条没轮到。把总数收回成「实际测过的」，
    // 否则标题会永远停在「测速中 9/12」——看起来像卡死了。
    if (_probeDone < _probeTotal) {
      setState(() => _probeTotal = _probeDone);
    }
    _syncDefaultToHealthy();
  }

  void _applyProbe(int gen, String name, LineProbeResult r) {
    if (!mounted || gen != _probeGen) return;
    // 唯一一处「探活反过来改选中项」：默认选中的那条**拿得准地**判死时
    // 换到第一条可播的。用户自己点过的（_userPickedLine）绝不覆盖。
    //
    // 只认 `dead`，不认 `unknown`：超时 / 限流只是没测准，为这个把用户
    // 选中的线路换掉，等于用一次网络抖动量罚他（2026-12-10 用户报的误报）。
    final curDied = !_userPickedLine && name == _curSource && r.dead;
    setState(() {
      _probes[name] = r;
      _probeDone++;
    });
    if (curDied) _syncDefaultToHealthy();
  }

  /// 把当前选中的线路从「已判死」挪到「第一条可播」。
  ///
  /// 只在两处调用：探活判定当前默认源死了；或者全部命中缓存时补一次校正。
  void _syncDefaultToHealthy() {
    if (!mounted || _userPickedLine) return;
    final cur = _curSource;
    if (cur == null) return;
    final p = _probes[cur];
    if (p == null || !p.dead) return;
    for (final e in _probes.entries) {
      if (e.value.ok) {
        setState(() => _curSource = e.key);
        return;
      }
    }
  }

  /// 按探活结论排序面板。
  ///
  /// 三条规则，按优先级：
  ///   1. **用户点过** → 永远用 [_lockedOrder] 快照，一点都不能动；
  ///   2. **探活进行中** → 保持原序。每测完一条就整排重排，用户手指底下
  ///      的胶囊会一直挪位置（4 路并发 = 至少 3 次）；等全部测完一次性
  ///      排到位，只有一次变化，且多半发生在用户已经点过（= 第 1 条）之后；
  ///   3. **测完了** → [orderByProbe]（那边有单测）。
  List<String> _applyProbeOrder(List<String> names) {
    final locked = _lockedOrder;
    if (locked != null) return orderByLocked(locked, names);
    if (_probeTotal > 0 && _probeDone < _probeTotal) return names;
    return orderByProbe(names, _probes);
  }

  /// 面板标题右侧那行小字
  ///
  /// 「未测出」不能算进「不可播」：那是我们没测准，不是线路死了。
  /// 把两者混成一个「实测全部不可播」，用户会以为整个源都废了
  /// （2026-12-10 的截图就是这样，其实点进去几秒就播）。
  String _probeSummary(int total) {
    if (_probeTotal == 0 || _probes.isEmpty) return '$total 个可用';
    if (_probeDone < _probeTotal) return '测速中 $_probeDone/$_probeTotal';
    var ok = 0;
    var dead = 0;
    var best = 0;
    for (final p in _probes.values) {
      if (p.ok) {
        ok++;
        if (best == 0 || p.ms < best) best = p.ms;
      } else if (p.dead) {
        dead++;
      }
    }
    if (ok > 0) {
      return dead == 0
          ? '$ok 个可播 · 最快 ${best}ms'
          : '$ok 个可播 · 最快 ${best}ms（$dead 条不可用）';
    }
    if (dead >= _probeDone) return '实测全部不可播';
    return '暂未测出可播线路，点开试试';
  }

  @override
  void dispose() {
    // 让在跑的探测结果全部作废：页面已经没了，setState 会报错
    _probeGen++;
    super.dispose();
  }

  /// 自动续播：在已选源里找到记录的那一集，直接进播放页并跳到上次位置。
  ///
  /// 找不到就什么都不做，安静退回普通详情页 —— 源站删集、改名都会让
  /// 记录对不上，这时候强行起播只会播错集，比不播更糟。
  void _autoResume(DramaDetail d) {    final m = d.sourcesByCn;
    if (m.isEmpty) return;

    List<DramaVideo>? list = m[_curSource];
    list ??= m[_pickDefaultSource(m)];
    if (list == null || list.isEmpty) return;

    DramaVideo? target;
    // 先按集数精确匹配
    for (final e in list) {
      if (e.episode == widget.resumeEpisode) {
        target = e;
        break;
      }
    }
    // 集数对不上（有些源 episode 一直是 0）就退回按标识匹配
    if (target == null && widget.resumeSource.isNotEmpty) {
      for (final v in m.values) {
        for (final e in v) {
          if (e.episode == widget.resumeEpisode && e.path.isNotEmpty) {
            target = e;
            break;
          }
        }
        if (target != null) break;
      }
    }
    if (target == null) {
      debugPrint('[DETAIL] resume miss: ep=${widget.resumeEpisode}');
      return;
    }

    _play(target, startAtSec: widget.resumeSec);
  }

  /// 从剧集列表里挑默认源。
  ///
  /// 用本剧所属数据源声明的策略（橘汁按接口顺序、kanju 按用户偏好），
  /// 不能读 SourceRegistry.now —— 从历史记录跨源打开时那是另一个源。
  /// 判定细节见 core/source_picker.dart（有单测覆盖）。
  String _pickDefaultSource(Map<String, List<DramaVideo>> m) =>
      pickDefaultSource(
        m,
        pref: PlaybackPrefs.instance.linePref.value,
        policy: _src.lineOrderPolicy,
      );

  /// 记录对应的那一集（在当前源里找；找不到返回 null）
  DramaVideo? _resumeTarget(List<DramaVideo> eps) {
    final r = _record;
    if (r == null || eps.isEmpty) return null;
    for (final e in eps) {
      if (e.episode == r.episode) return e;
    }
    // 有些源 episode 恒为 0，退回按集名匹配
    if (r.epLabel.isNotEmpty) {
      for (final e in eps) {
        if (e.epLabel == r.epLabel) return e;
      }
    }
    return null;
  }

  /// 正在看的那一集的集数 key（用于网格高亮），没有记录时返回 -1
  int get _watchingEpisode => _record?.episode ?? 0;

  /// 主按钮该播哪一集、从第几秒开始
  void _playPrimary(List<DramaVideo> eps) {
    if (eps.isEmpty) return;
    final t = _resumeTarget(eps);
    if (t != null) {
      _play(t, startAtSec: _record?.positionSec ?? 0);
      return;
    }
    _play(eps.first);
  }

  void _play(DramaVideo v, {int startAtSec = 0}) async {
    // 收集所有源里同一集的其他候选（用于播放失败时换源）
    final alts = <DramaVideo>[];
    final d = _detail;
    if (d != null) {
      for (final list in d.sourcesByCn.values) {
        for (final e in list) {
          if (e.epLabel == v.epLabel && e.path != v.path) alts.add(e);
        }
      }
    }
    // 直播不传 startAtSec：直播流没有"上次看到第几秒"这回事，
    // 传了只会让播放器尝试 seek 到一个不存在的时间点（直播窗口是
    // 滚动的，seek 到 120 秒前要么失败、要么把用户拉回时移）。
    final live = v.isLive;
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PlayerPage(
        video: v,
        dramaName: d?.name ?? '',
        cover: d?.cover.best ?? '',
        // 观看历史用剧集 id 做唯一键，否则同名剧会互相覆盖
        dramaId: d?.id ?? widget.dramaId,
        sourceId: d?.sourceId ?? widget.sourceId,
        alternates: alts,
        // 全屏选集 / 按源名换源 / 自动连播都需要完整的「源 → 集」映射。
        // 只传 alternates（同集候选）是不够的：那样不知道该集后面还有没有
        // 下一集，也无法在播放器里列出别的源的剧集。
        sources: d?.sourcesByCn ?? const {},
        startAtSec: live ? 0 : startAtSec,
        // 直播必须显式告诉播放器，否则它会按点播处理：
        // 用 m3u8 地址去请求「第 0 集」的弹幕、把频道列表渲染成选集、
        // 播放进度写进观看历史、播完一个台还倒计时跳到下一个台。
        // 这个标志以前只有直播页会传，详情页进来的直播频道全走错了路径。
        isLive: live,
      ),
    ));
    // 从播放页回来必须重读一次记录，否则「继续观看」按钮和剧集高亮
    // 还停在上次进详情页时的进度，用户刚看完第 3 集回来却看到第 1 集
    // 被高亮，会以为进度没保存。
    if (!mounted) return;
    setState(() => _record = null);
    _readRecord();
  }

  @override
  Widget build(BuildContext context) {
    // 加载中 / 失败这两种状态原来直接返回一个裸的 Loading / ErrorView，
    // 没有 AppBar 也就没有返回按钮：用户在弱网下点进来、看到「连接失败」
    // 之后，除了按系统返回键没有任何出路，看起来就像卡死在白屏里。
    // 这里始终保留一条返回栏。
    if (_loading) {
      // 加载态用「和最终版式一致」的骨架，而不是居中一个转圈：
      // Hero 的落点在目标页第一帧就得存在，位置也得对得上，
      // 否则海报要么飞不起来，要么落地后整页内容「跳」一下。
      return Scaffold(
        backgroundColor: context.palette.bg,
        body: _loadingBody(),
      );
    }
    if (_err != null) {
      return Scaffold(
        backgroundColor: context.palette.bg,
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
          title: Text(
            widget.title ?? '详情',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: Ts.subtitle),
          ),
        ),
        body: ErrorView(
          message: _err!,
          onRetry: _load,
          hint: _errHint,
          action: _switchAction(),
        ),
      );
    }
    return Scaffold(body: _buildBody());
  }

  Widget _buildBody() {
    final d = _detail!;
    final sources = d.sourcesByCn;
    // 按「本剧所属数据源」声明的策略排序：
    //   - 橘汁：接口顺序就是官方推荐（自建线在前、QQ 垫底），原样保留；
    //   - kanju：按用户偏好把官方线/直出线分档。
    // 与 pickDefaultSource 用同一个 policy，面板高亮和默认选中才对得上。
    final sourceNames = _applyProbeOrder(sortedSourceNames(
      sources,
      pref: PlaybackPrefs.instance.linePref.value,
      policy: _src.lineOrderPolicy,
    ));
    final cur = _curSource ?? (sourceNames.isNotEmpty ? sourceNames.first : null);
    final eps = cur == null ? <DramaVideo>[] : (sources[cur] ?? []);

    // 宽屏：左封面右信息，剧集列表在右栏下方，一屏能看到更多集数。
    // 手机：保持原来的「大图头部 + 信息 + 剧集」单列纵向流。
    // TV 一律走宽屏：电视的分辨率常被上报成 960x540，落进 compact 也不奇怪；
    // 而且单列布局封面要占满屏，遥控器得往下按很久才见得到剧集，
    // 每换一集都要重走一遍，完全不可用。
    if (isTv(context) || isWide(context)) {
      return _wideBody(d, sourceNames, sources, cur, eps);
    }

    return CustomScrollView(
      slivers: [
        // 头部：封面 + 信息
        SliverAppBar(
          expandedHeight: 260,
          pinned: true,
          backgroundColor: context.palette.bg,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
          actions: [
            if (sourceNames.isNotEmpty || eps.isNotEmpty)
              _favButton(d),
            const SizedBox(width: 4),
          ],
          flexibleSpace: FlexibleSpaceBar(
            background: _header(d),
          ),
        ),
        SliverToBoxAdapter(child: _info(d)),
        // 主操作区：继续观看 / 播放。主流影视 App 在简介下面必有一条
        // 醒目的主按钮，用户不必去剧集网格里找「我该点哪一集」。
        if (eps.isNotEmpty)
          SliverToBoxAdapter(child: _primaryActions(eps)),
        // 源选择
        if (sourceNames.isNotEmpty)
          SliverToBoxAdapter(child: _sourceSelector(sourceNames, sources, cur)),
        // 剧集区标题（带集数与正序/倒序切换）
        SliverToBoxAdapter(child: _episodeHeader(eps)),
        // 剧集网格
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 20),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
              // 集名长的时候（综艺「20261010(第1期上)」、直播「CCTV5+体育赛事」）
              // 一格高一点、允许两行，否则 8 个格子会全被截成「20261010…」，
              // 长得一模一样，用户还是分不出是哪一期。
              childAspectRatio: _epLabelsLong(eps) ? 1.55 : 2.1,
            ),
            delegate: SliverChildBuilderDelegate(
              (c, i) => _episodeChip(_ordered(eps)[i]),
              childCount: eps.length,
            ),
          ),
        ),
      ],
    );
  }

  /// 按当前排序返回剧集列表（倒序时第 1 集在最后）
  List<DramaVideo> _ordered(List<DramaVideo> eps) =>
      _epDesc ? eps.reversed.toList() : eps;

  /// 这批集名是不是「真名」而不是「第N集」。
  ///
  /// 用来决定网格高度：普通剧集的「第12集」只有 4 个字，一格 2.1 比例
  /// 一行足够；综艺（"20261010(第1期上)"）、直播（"CCTV5+体育赛事"）
  /// 这类真名要两行才分得清是哪一期，格子必须高一点。
  ///
  /// 阈值取「前 24 条里至少 3 条超过 5 个字」：单条长名字（"先导片"）
  /// 不该把整页拉高，而真名内容几乎每一集都长。
  bool _epLabelsLong(List<DramaVideo> eps) {
    var n = 0;
    for (final e in eps.take(24)) {
      if (e.epLabel.trim().length > 5) n++;
    }
    return n >= 3;
  }

  /// 收藏按钮（详情页右上角）
  ///
  /// 用 ValueListenableBuilder 订阅收藏列表：在别处取消了收藏再回到
  /// 这一页，图标要是同步的，否则会出现「显示已收藏但点一下变成已收藏」
  /// 这种点不动第二次的状态错乱。
  Widget _favButton(DramaDetail d) {
    return ValueListenableBuilder<List<FavoriteItem>>(
      valueListenable: FavoriteStore.instance.items,
      builder: (c, list, _) {
        final on = list.any((e) => e.dramaId == d.id);
        final btn = IconButton(
          tooltip: on ? '取消收藏' : '收藏',
          icon: Icon(
            on ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
            color: on ? kAccent : null,
          ),
          onPressed: () {
            final now = FavoriteStore.instance.toggle(
              dramaId: d.id,
              name: d.name.isEmpty ? (widget.title ?? '') : d.name,
              cover: d.cover.best,
              year: d.year,
              area: d.area,
              remark: d.remark,
              // 记住条目来自哪个源：换源后再点这条收藏，仍能正确打开
              sourceId: d.sourceId.isNotEmpty
                  ? d.sourceId
                  : SourceRegistry.instance.now.id,
            );
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(now ? '已加入我的收藏' : '已取消收藏',
                  style: const TextStyle(fontSize: Ts.body)),
              duration: const Duration(seconds: 2),
            ));
          },
        );
        // TV 下补焦点描边，否则遥控器移到右上角看不出选中了谁
        return isTv(context) ? TvFocusRing(radius: 22, child: btn) : btn;
      },
    );
  }

  /// 剧集区标题 + 倒序开关
  ///
  /// 长剧（40 集以上）最新一集在最末尾，每次进来都要滚很久。
  /// 主流 App 都提供「倒序」，这里补上；集数少时不必显示，省得干扰。
  Widget _episodeHeader(List<DramaVideo> eps) {
    final tv = isTv(context);
    // 直播：这一栏装的是「台」不是「集」，倒序也毫无意义
    // （频道没有先后顺序，用户不会想从最后一个台开始看）。
    final live = eps.isNotEmpty && eps.first.isLive;
    final showSort = !live && eps.length > 12;
    return Padding(
      // 左 12 与剧集网格、剧名、主按钮同一条左边线（原来 14，会偏 2px）。
      padding: EdgeInsets.fromLTRB(12, tv ? 10 : 8, 8, 0),
      child: Row(
        children: [
          Text(
            live ? '频道' : (eps.length > 1 ? '选集' : '播放'),
            style: TextStyle(
              fontSize: tv ? Ts.subtitle : Ts.bodyLg,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            live
                ? '共 ${eps.length} 个'
                : '共 ${eps.length} ${eps.length > 1 ? '集' : '条线路'}',
            style: TextStyle(
              fontSize: tv ? Ts.body : Ts.bodySm,
              color: context.palette.textDim,
            ),
          ),
          const Spacer(),
          if (showSort)
            TvFocusRing(
              radius: 16,
              child: TextButton.icon(
                onPressed: () => setState(() => _epDesc = !_epDesc),
                style: TextButton.styleFrom(
                  minimumSize: Size(0, tv ? 40 : 30),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  foregroundColor: context.palette.textDim,
                ),
                icon: Icon(
                  _epDesc
                      ? Icons.arrow_downward_rounded
                      : Icons.arrow_upward_rounded,
                  size: tv ? 18 : 15,
                ),
                label: Text(
                  _epDesc ? '倒序' : '正序',
                  style: TextStyle(fontSize: tv ? Ts.bodyLg : Ts.bodySm),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 主操作区：一个大播放按钮 + 上次看到哪一集的提示
  Widget _primaryActions(List<DramaVideo> eps) {
    final tv = isTv(context);
    final t = _resumeTarget(eps);
    final r = _record;
    // 只有「确实看过一部分」才叫继续观看；刚点开就退出（<10 秒）
    // 不算，否则用户会一直看到「继续观看 00:03」这种没意义的文案。
    final live = eps.isNotEmpty && eps.first.isLive;
    // 直播不看续播：直播没有进度可续（流是实时的，续上去也是当前时刻），
    // 而且观看历史对直播本来就不该记录，_resumeTarget 拿到的是脏数据。
    final resumable = !live && t != null && r != null && r.positionSec >= 10;

    final label = live
        // 直播用「看」而不是「播放」，和播放器里「重新连接」保持同一套
        // 直播语感；有多个台时指出第一个台名，用户知道点下去会进哪个。
        ? (eps.length > 1 ? '观看 ${eps.first.epLabel}' : '开始观看')
        : resumable
            ? '继续观看 · ${t.epLabel} ${_mmss(r.positionSec)}'
            : (eps.length > 1 ? '播放第 1 集' : '立即播放');

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      // 宽屏右栏有七八百像素，主按钮拉满会变成一条横幅，压过剧名和简介。
      // 手机上本来就窄（<460），这里的上限对手机无影响。
      // TV 仍要拉满：遥控器焦点框太小反而不容易瞄准。
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: tv ? double.infinity : 460),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: tv ? 52 : 44,
                  child: TvFocusRing(
                    radius: 10,
                    child: FilledButton.icon(
                      onPressed: () => _playPrimary(eps),
                      style: FilledButton.styleFrom(
                        backgroundColor: kAccent,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(R.card),
                        ),
                      ),
                      icon: Icon(Icons.play_arrow_rounded, size: tv ? 28 : 22),
                      label: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: tv ? Ts.subtitle : Ts.bodyLg,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 秒 → mm:ss / h:mm:ss
  String _mmss(int sec) {
    if (sec <= 0) return '00:00';
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final s = sec % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  /// 宽屏双栏
  ///
  /// 左栏固定 260 宽的封面（海报是 2:3，260x390 刚好一屏可见），
  /// 右栏放可滚动的内容：标题信息 → 播放源 → 剧集网格。
  /// 剧集网格用自适应列数，窗口越宽一行摆越多集，避免宽屏下四列
  /// 把每个集数按钮拉成一条长条。
  Widget _wideBody(
    DramaDetail d,
    List<String> sourceNames,
    Map<String, List<DramaVideo>> sources,
    String? cur,
    List<DramaVideo> eps,
  ) {
    return ContentClamp(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 左栏：返回 + 封面
          SizedBox(
            width: 292,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(18, 14, 6, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IconButton(
                        tooltip: '返回',
                        icon: const Icon(Icons.arrow_back_ios_new_rounded,
                            size: 18),
                        onPressed: () => Navigator.pop(context),
                      ),
                      const SizedBox(width: 2),
                      Text('详情',
                          style: TextStyle(
                              fontSize: Ts.bodyLg, color: context.palette.textDim)),
                      const Spacer(),
                      // 宽屏没有 AppBar，收藏按钮挂在标题行右端
                      _favButton(d),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(R.panel),
                    child: AspectRatio(
                      aspectRatio: 2 / 3,
                      child: _heroWrap(_coverImage(
                        d.cover.best.isNotEmpty
                            ? d.cover.best
                            : widget.initialCover,
                        520,
                      )),
                    ),
                  ),
                ],
              ),
            ),
          ),
          // 右栏：信息 + 源 + 剧集
          Expanded(
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    // 左边界必须和下面几个区块（主按钮 12、播放源 12、
                    // 剧集网格 4+12）对齐。原来这里是 4，标题比按钮左移
                    // 8px，宽屏下一眼就能看出「剧名没跟按钮对齐」。
                    padding: const EdgeInsets.fromLTRB(12, 40, 20, 0),
                    child: _infoWide(d),
                  ),
                ),
                // 主操作区：继续观看 / 播放
                if (eps.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _primaryActions(eps),
                    ),
                  ),
                if (sourceNames.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _sourceSelector(sourceNames, sources, cur),
                    ),
                  ),
                // 剧集标题 + 正序/倒序
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(right: 20),
                    child: _episodeHeader(eps),
                  ),
                ),
                SliverPadding(
                  // 左 12：与上面的剧名 / 主按钮 / 播放源同一个左边线。
                  // 这里原来是 4，整列比按钮左移 8px，宽屏下一眼可见。
                  padding: const EdgeInsets.fromLTRB(12, 4, 20, 24),
                  sliver: SliverGrid(
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 82,
                      crossAxisSpacing: 8,
                      mainAxisSpacing: 8,
                      childAspectRatio: 1.9,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (c, i) => _episodeChip(_ordered(eps)[i]),
                      childCount: eps.length,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 宽屏信息区：比手机版字号略大、摘要不限 3 行
  Widget _infoWide(DramaDetail d) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          d.name.isEmpty ? (widget.title ?? '') : d.name,
          style: const TextStyle(fontSize: Ts.display, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 9),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            if (d.year > 0) _tag('${d.year}'),
            if (d.area.isNotEmpty) _tag(d.area),
            if (d.remark.isNotEmpty) _tag(d.remark, highlight: true),
            if (d.hits > 0) _tag('${_fmtHits(d.hits)}热度'),
            _tag('${d.sourcesByCn.length} 个播放源'),
          ],
        ),
        if (d.director.isNotEmpty) ...[
          const SizedBox(height: 12),
          _kv(context, '导演', d.director),
        ],
        if (d.actor.isNotEmpty) ...[
          const SizedBox(height: 5),
          _kv(context, '主演', d.actor),
        ],
        if (d.brief.isNotEmpty || d.intro.isNotEmpty) ...[
          const SizedBox(height: 12),
          _introText(
            d.intro.isNotEmpty ? d.intro : d.brief,
            fontSize: Ts.body,
            lines: 4,
          ),
        ],
      ],
    );
  }

  /// 手机版头部：整宽海报 + 上下渐变
  Widget _header(DramaDetail d) => _headerFor(
        d.cover.best.isNotEmpty ? d.cover.best : widget.initialCover,
      );

  Widget _headerFor(String url) {
    return Stack(
      fit: StackFit.expand,
      children: [
        if (url.isNotEmpty) _heroWrap(_coverImage(url, 720)),
        // 顶部/底部渐变
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.black54, Colors.transparent, context.palette.bg],
              stops: const [0, 0.45, 1],
            ),
          ),
        ),
      ],
    );
  }

  /// 封面图（不裁剪圆角，交给调用方）
  ///
  /// 空地址时给一块带图标的占位，而不是留空：详情页首帧就靠它撑住，
  /// 空一块会和 Hero 落点对不上。
  Widget _coverImage(String url, int memW) {
    if (url.isEmpty) {
      return Container(
        color: context.palette.card,
        child: Center(
          child: Icon(Icons.movie_outlined,
              color: context.palette.textDim, size: 40),
        ),
      );
    }
    return CachedNetworkImage(
      imageUrl: url,
      fit: BoxFit.cover,
      // 按实际显示尺寸解码：头部只有 260 高，按原图解码会白白吃掉十几 MB
      memCacheWidth: memW,
      errorWidget: (_, __, ___) => Container(color: context.palette.card),
    );
  }

  /// Hero 包装（tag 为空时原样返回，不引入任何额外节点）
  Widget _heroWrap(Widget child) {
    if (widget.heroTag.isEmpty) return child;
    return Hero(
      tag: widget.heroTag,
      // Hero 飞行时活在 overlay 里，那里没有 Material 祖先，
      // 里面的 Text 会渲染成带黄下划线的调试样式。
      child: Material(type: MaterialType.transparency, child: child),
    );
  }

  /// 加载中的骨架
  ///
  /// 骨架**必须和最终版式同构**：同样的返回行、同样的海报位置、
  /// 同样的列宽。差 10px 都会让转场结束时整页内容「跳」一下，
  /// 那种跳动比没有转场更难受。
  Widget _loadingBody() {
    final wide = isTv(context) || isWide(context);
    if (wide) {
      return ContentClamp(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 292,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 14, 6, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 真实的返回行（不是灰条）：弱网下用户点进来还能退出去
                    Row(
                      children: [
                        IconButton(
                          tooltip: '返回',
                          icon: const Icon(Icons.arrow_back_ios_new_rounded,
                              size: 18),
                          onPressed: () => Navigator.pop(context),
                        ),
                        const SizedBox(width: 2),
                        Text('详情',
                            style: TextStyle(
                                fontSize: Ts.bodyLg,
                                color: context.palette.textDim)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(R.panel),
                      child: AspectRatio(
                        aspectRatio: 2 / 3,
                        child: _heroWrap(_coverImage(widget.initialCover, 520)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const Expanded(
              child: Padding(
                padding: EdgeInsets.only(top: 180),
                child: Loading(),
              ),
            ),
          ],
        ),
      );
    }
    return CustomScrollView(
      slivers: [
        SliverAppBar(
          expandedHeight: 260,
          pinned: true,
          backgroundColor: context.palette.bg,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
          flexibleSpace: FlexibleSpaceBar(
            background: _headerFor(widget.initialCover),
          ),
        ),
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.only(top: 64),
            child: Loading(),
          ),
        ),
      ],
    );
  }

  Widget _info(DramaDetail d) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            d.name.isEmpty ? (widget.title ?? '') : d.name,
            style: const TextStyle(fontSize: Ts.title, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (d.year > 0) _tag('${d.year}'),
              if (d.area.isNotEmpty) _tag(d.area),
              if (d.remark.isNotEmpty) _tag(d.remark, highlight: true),
              if (d.hits > 0) _tag('${_fmtHits(d.hits)}热度'),
            ],
          ),
          if (d.director.isNotEmpty) ...[
            const SizedBox(height: 8),
            _kv(context, '导演', d.director),
          ],
          if (d.actor.isNotEmpty) ...[
            const SizedBox(height: 4),
            _kv(context, '主演', d.actor),
          ],
          if (d.brief.isNotEmpty || d.intro.isNotEmpty) ...[
            const SizedBox(height: 8),
            _introText(
              d.intro.isNotEmpty ? d.intro : d.brief,
              fontSize: Ts.body,
              lines: 3,
            ),
          ],
        ],
      ),
    );
  }

  /// 简介：默认截断 + 「展开」
  ///
  /// 原来固定 maxLines: 3 + ellipsis，长简介（很多剧的介绍是整段剧情梗概）
  /// 永远只能看到前三行，用户没有任何办法读完——主流 App 都有展开按钮。
  Widget _introText(String text, {required double fontSize, required int lines}) {
    final style = TextStyle(
      fontSize: fontSize,
      height: 1.55,
      color: context.palette.textDim,
    );
    return LayoutBuilder(
      builder: (ctx, cons) {
        // 先量一下这段文字在给定宽度下到底要几行。
        // 只有真的超出行数上限才显示「展开」，否则短简介底下挂一个
        // 点了没反应的「展开」会显得很怪。
        final tp = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: lines,
          textDirection: Directionality.of(ctx),
        )..layout(maxWidth: cons.maxWidth);
        final overflows = tp.didExceedMaxLines;
        // 资源要及时释放，这个 LayoutBuilder 每次重建都会量一次
        tp.dispose();

        final body = Text(
          text,
          maxLines: _introExpanded ? null : lines,
          overflow: _introExpanded ? null : TextOverflow.ellipsis,
          style: style,
        );
        if (!overflows && !_introExpanded) return body;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            body,
            GestureDetector(
              onTap: () => setState(() => _introExpanded = !_introExpanded),
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _introExpanded ? '收起' : '展开',
                      style: const TextStyle(fontSize: Ts.bodySm, color: kAccent),
                    ),
                    Icon(
                      _introExpanded
                          ? Icons.keyboard_arrow_up_rounded
                          : Icons.keyboard_arrow_down_rounded,
                      size: 16,
                      color: kAccent,
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _tag(String s, {bool highlight = false}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: highlight ? kAccent.withValues(alpha: 0.16) : context.palette.card,
          borderRadius: BorderRadius.circular(R.sm),
        ),
        child: Text(
          s,
          style: TextStyle(
            fontSize: Ts.caption,
            color: highlight ? kAccent : context.palette.textDim,
          ),
        ),
      );

  Widget _kv(BuildContext context, String k, String v) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$k  ', style: TextStyle(fontSize: Ts.bodySm, color: context.palette.textDim)),
          Expanded(
            child: Text(
              v,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              // 原来写死 Colors.white70：浅色主题下压在浅底上等于白字白底，
              // 导演/主演这两行会直接消失。改用主题正文色。
              style: TextStyle(fontSize: Ts.bodySm, color: context.palette.onSurface),
            ),
          ),
        ],
      );

  String _fmtHits(int h) {
    if (h >= 100000000) return '${(h / 100000000).toStringAsFixed(1)}亿';
    if (h >= 10000) return '${(h / 10000).toStringAsFixed(1)}万';
    return '$h';
  }

  /// 播放源（线路）面板
  ///
  /// 2026-11-17 用户实机反馈（Windows）：看剧 26 条线路，面板只露出前 14 条，
  /// 右边被切掉，鼠标滚轮推不动、也没有滚动条，后面 12 条**永远够不着**。
  ///
  /// 根因是这里原本用固定高度的横向 `ListView`：它只在触摸手势下能滑动，
  /// 桌面端滚轮是纵向的（`dy`），横向 `ScrollView` 直接忽略；再加上没有
  /// 画 `Scrollbar`，用户连"后面还有"都看不出来。现在交给 [SourceChipBar]
  /// 用 `Wrap` 换行铺开，线路再多也全部可见。
  ///
  /// 顺序**原样沿用**传入的 names（站点原版线路顺序），这里不排序。
  ///
  /// 2026-11-18 用户反馈「线路太占地方」：根因不在这个方法的间距，而在
  /// [SourceChipBar] 的胶囊被 `Container(alignment:)` 撑成了整行宽，
  /// 14 条线路铺成 14 行。那边修好后这里只是把间距再收一档。
  Widget _sourceSelector(
      List<String> names, Map<String, List<DramaVideo>> map, String? cur) {
    final tv = isTv(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(12, tv ? 6 : 10, 12, tv ? 6 : 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('播放源',
                  style: TextStyle(
                      fontSize: tv ? Ts.subtitle : Ts.bodyLg,
                      fontWeight: FontWeight.w600)),
              const SizedBox(width: 6),
              Text(_probeSummary(names.length),
                  style: TextStyle(
                      fontSize: tv ? Ts.body : Ts.caption,
                      color: context.palette.textDim)),
            ],
          ),
          SizedBox(height: tv ? 8 : 7),
          SourceChipBar(
            names: names,
            current: cur,
            tv: tv,
            probes: _probes,
            onSelect: (n) => setState(() {
              _curSource = n;
              // 一旦用户自己选过，面板顺序与默认源就不再被探活改动。
              // 冻的是**此刻屏幕上的顺序**（names 已经是排好的展示序），
              // 不是站点原序 —— 否则这一帧整排就跳回去了。
              _userPickedLine = true;
              _lockedOrder ??= List<String>.of(names);
            }),
          ),
        ],
      ),
    );
  }

  Widget _episodeChip(DramaVideo v) {
    final tv = isTv(context);
    // 真名要两行才看得清是哪一期（见 [_epLabelsLong]）。TV 上格子本来就
    // 够高，但字号也大，保持单行更稳。
    final label = v.epLabel;
    final twoLine = !tv && label.trim().length > 5;
    // 正在观看的那一集：主色描边 + 淡橙底 + 播放小角标。
    // 之前所有集长得一模一样，用户从详情页回来根本认不出自己看到哪了，
    // 只能靠回想（40 集的剧这基本不可能）。
    final watching = v.episode > 0 && v.episode == _watchingEpisode;
    final body = GestureDetector(
      onTap: () => _play(v),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: watching
              ? kAccent.withValues(alpha: 0.16)
              : context.palette.card,
          borderRadius: BorderRadius.circular(R.card),
          border: watching
              ? Border.all(color: kAccent.withValues(alpha: 0.75), width: 1.2)
              : null,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              label,
              maxLines: twoLine ? 2 : 1,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              // TV 下放大集数文字：3 米外 12pt 基本读不出来
              style: TextStyle(
                // 两行时字号降一档，避免在 40 多像素高的格子里折成三行
                fontSize: tv ? Ts.subtitle : (twoLine ? Ts.caption : Ts.bodySm),
                height: 1.15,
                fontWeight: watching ? FontWeight.w700 : FontWeight.w500,
                color: watching ? kAccent : context.palette.onSurface,
              ),
            ),
            if (watching)
              Text(
                '看到 ${_mmss(_record?.positionSec ?? 0)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: tv ? Ts.caption : Ts.caption, color: kAccent),
              )
            else if (v.isVip)
              Text('VIP',
                  style: TextStyle(fontSize: tv ? Ts.caption : Ts.caption, color: kAccent)),
          ],
        ),
      ),
    );

    if (!tv) return body;
    return TvFocus(
      radius: 8,
      onActivate: () => _play(v),
      child: body,
    );
  }
}