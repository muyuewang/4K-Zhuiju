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

import '../models.dart';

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
