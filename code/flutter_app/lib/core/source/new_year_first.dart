/// 分类列表的「当年优先」稳定重排。
///
/// ## 解决什么
///
/// 分类页经常把 2022 / 2023 的旧片混进第一屏（2026-12-09 用户截图反馈：
/// 电视剧分类下「都出来 2022，2023 的」）。
///
/// 绝大多数采集站的分类接口**不支持**年份参数 —— 实测 4K路线、金鹰、
/// 云影加 `year=2026` 后返回与不加**逐字节相同**（静默忽略）。服务端
/// 筛不了，只能在客户端做。
///
/// 能真筛的只有看剧（`listYearFilter`，见 `PluginManifest`），它走服务端。
/// 服务端筛完后如果当年条数太少，再由 [loadRecentYearTiers] 往前补 1~2 年，
/// 而不是退回「不限年份」。剩下的源一律走客户端重排 [preferNewYearFirst]。
///
/// ## 为什么是重排而不是过滤
///
/// 过滤会真的丢内容：一页 20 条里当年可能只有 5 条，第 2 页更可能整页
/// 都不是当年 —— 用户翻两下就翻到空页，看起来像源挂了。重排不丢任何
/// 条目，只把当年的顶到前面，翻页仍然照常。
///
/// ## 三档键，档内保持原序
///
/// 当年 → 其他有年份的 → 年份未知（0 / 异常）。
///
/// Dart 的 [List.sort] **不保证稳定**，所以这里额外用原下标兜底，
/// 保证同一档内顺序与源站下发完全一致 —— 「服务端已按热度排好」的源
/// 不会被客户端打乱成随机序。
library;

import 'package:flutter/foundation.dart';

import '../models.dart';

/// 分类页每页条数。与看剧清单的 `list.query.limit`（20）一致。
const int kCategoryPageSize = 20;

/// 当年结果少于这个数就往前补年。
///
/// 取一页的 60%：一页 20 条里只有三五部是当年的，说明今年片库还没铺开
/// （或这个分类本来就冷），第一屏会显得又旧又稀，正是用户反馈的那个观感。
/// 调到 [kCategoryPageSize] 就是「每年不足一整页都补」，调到 0 等于关掉补齐。
const int kYearBackfillBelow = kCategoryPageSize * 3 ~/ 5;

/// 最多往前补几年（当年之外再看 1~2 年）。
const int kYearBackfillDepth = 2;

/// 把当年的条目顶到前面，其余保持源站顺序。不丢条目。
///
/// [now] 仅供测试注入，默认取本机当前年份。
List<Drama> preferNewYearFirst(List<Drama> items, {int? now}) {
  if (items.length < 2) return items;
  final year = now ?? DateTime.now().year;

  int tier(Drama d) {
    if (d.year <= 0) return 2;
    return d.year == year ? 0 : 1;
  }

  // 全都在同一档（整页都是当年，或整页都是老片）就没必要动，
  // 省一次下标表分配 —— 这是分类页每次翻页都会走的热路径。
  final first = tier(items.first);
  if (items.every((d) => tier(d) == first)) return items;

  // Drama 没有重写 ==/hashCode，这里靠对象标识，正好是我们要的：
  // 同一个对象只会有一个原下标。
  final idx = <Drama, int>{};
  for (var i = 0; i < items.length; i++) {
    idx[items[i]] = i;
  }

  final out = List<Drama>.from(items);
  out.sort((a, b) {
    final c = tier(a).compareTo(tier(b));
    if (c != 0) return c;
    return (idx[a] ?? 0).compareTo(idx[b] ?? 0);
  });
  return out;
}

/// 服务端按年份筛的分类：当年不够就往前补 1~2 年。
///
/// ## 为什么不直接「不限年份」
///
/// 2026-12-09 之前的兜底是「当年整页为空 → 退回不限年份」。实际用下来
/// 两种表现都不好：
///   * 当年只有 5 条时**不触发**兜底，第一屏稀疏得像源挂了；
///   * 真触发了又容易把 2015 年的老片混进来。
///
/// 改成按年梯队补：当年 → 去年 → 前年，够 [kYearBackfillBelow] 条就停。
/// 用户看到的是「今年的都在这，今年不够的用去年的补足」，而不是
/// 「不知道哪一年的东西」。
///
/// ## 只补第一页
///
/// 翻到第 2 页说明用户已经在往下看了，此时再按年补会让年份和页码互相
/// 错位（第 2 页又冒出上一年的第 1 页），翻到底的边界也会变得不可预测。
/// 所以 [fallbackToAllYears] 由调用方按 `page == 1` 传入。
///
/// 返回条数可能多于一页（当年 5 条 + 去年 20 条 = 25）：界面上的
/// `PagedGrid` 用「不足一页就到底」判断末页，多于就不会误判，翻到
/// 第 2 页拿到空列表才收口 —— 与不补齐时的翻到底表现一致。
///
/// [fetch] 收到年份字符串；传 `null` 表示不限年份。
/// [now] 仅供测试注入，默认取本机当前年份。
Future<List<Drama>> loadRecentYearTiers(
  Future<List<Drama>> Function(String? year) fetch, {
  int? now,
  bool fallbackToAllYears = true,
}) async {
  final year = now ?? DateTime.now().year;
  final out = <Drama>[];
  final seen = <String>{};

  for (var i = 0; i <= kYearBackfillDepth; i++) {
    final got = await fetch('${year - i}');
    for (final d in got) {
      // id 为空的照收：个别源不给 id，去不了重也不该整页消失。
      if (d.id.isEmpty || seen.add(d.id)) out.add(d);
    }
    if (out.length >= kYearBackfillBelow) break;
  }

  if (out.isEmpty && fallbackToAllYears) {
    // 元旦刚过、片库还没上新：近年一条都没有，才退回不限年份。
    debugPrint('[PLUGIN] 近年（$year 起 $kYearBackfillDepth 年）全无内容，退回不限年份');
    return fetch(null);
  }
  return out;
}
