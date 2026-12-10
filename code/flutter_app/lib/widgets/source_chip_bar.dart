/// 播放源（线路）胶囊栏
///
/// 为什么单独抽出来：线路栏曾经是「固定高度的横向 ListView」，在手机上
/// 靠手指滑动没问题，但桌面端**根本滑不动**——滚轮的 delta 是纵向的
/// （`dy`），横向 `ScrollView` 直接忽略它，又没有画 `Scrollbar`，于是
/// 用户只看得到前十几条，后面的线路既点不到、也看不出还有。
///
/// 2026-11-17 用户实机截图：看剧 26 条线路，面板只露到第 14 条，右边缘
/// 直接切断。这类"内容被裁掉且无法到达"的问题不该靠用户报 bug 才发现，
/// 所以换成 `Wrap`：多少条都摊开，一屏内自动换行，不依赖任何手势。
///
/// 顺序**原样使用** [names] 的顺序：排序是详情页按探活结论算好的，
/// 这里再排一次就是「组件自己决定顺序」，两边会打架。
///
/// ## 探活标记（2026-12-09）
///
/// 看剧一部剧 24~33 条线路，其中固定有一批是死的，而它们和好线路
/// 长得完全一样。详情页会并发实测并把结论放进 [probes]，这里负责画：
///
///   - 可播    → 名字后面跟 `132ms`（首字节耗时，越短越流畅）
///   - 不可播  → 名字压暗 + `不可用`（危险色）
///   - 还没测  → 什么都不加，保持干净
///
/// 判死的胶囊**仍然可点**：探活是「此刻」的快照，源站抖一下就可能翻案，
/// 把入口锁死等于替用户做决定。
library;

import 'package:flutter/material.dart';

import '../core/line_probe.dart';
import '../core/tokens.dart';
import '../theme.dart';
import 'tv_focus.dart';

class SourceChipBar extends StatelessWidget {
  const SourceChipBar({
    super.key,
    required this.names,
    required this.current,
    required this.onSelect,
    this.probes = const {},
    this.tv = false,
  });

  /// 线路名，顺序即展示顺序（不要排序）
  final List<String> names;

  /// 当前选中的线路名
  final String? current;

  /// 线路名 → 探活结论。没有条目表示还没测。
  final Map<String, LineProbeResult> probes;

  final ValueChanged<String> onSelect;

  /// TV 模式：胶囊更大，遥控器更容易瞄准
  final bool tv;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: tv ? 12 : 8,
      runSpacing: tv ? 10 : 8,
      children: [
        for (final n in names) _chip(context, n, n == current),
      ],
    );
  }

  Widget _chip(BuildContext context, String name, bool active) {
    final probe = probes[name];
    // 只有**拿得准**的失败才画成「不可用」。`unknown`（超时 / 限流 / 取址失败）
    // 不贴任何标签：误标一条好线为「不可用」，用户就再也不点它了 ——
    // 2026-12-10 用户报的「误报得厉害」正是这类。
    final dead = probe?.dead ?? false;
    final showsMs = probe?.ok ?? false;

    /// 标签槽宽度（ms / 不可用）。见下方 SizedBox 上的注释。
    final slotW = tv ? 50.0 : 38.0;

    // 名字颜色：选中 > 正常 > 判死（压暗到接近背景，但还能读出来）
    final nameColor = active
        ? Colors.white
        : dead
            ? context.palette.textDim.withValues(alpha: 0.55)
            : context.palette.textDim;

    final body = GestureDetector(
      onTap: active ? null : () => onSelect(name),
      child: Container(
        // 固定高度：Wrap 同一行里各胶囊高度一致，换行后每行基线才齐。
        // （原来用 minHeight + alignment，见下方 _widthNote 的坑）
        height: tv ? 46 : 30,
        padding: EdgeInsets.symmetric(horizontal: tv ? 20 : 13),
        decoration: BoxDecoration(
          color: active ? kAccent : context.palette.card,
          borderRadius: BorderRadius.circular(tv ? 23 : 15),
        ),
        // **关键**：这里必须是 `Center(widthFactor: 1)`，不能给 Container 加
        // `alignment`。
        //
        // `Container(alignment: x)` 内部会包一个 `Align`。`Align` 在宽度
        // 有界（Wrap 给子件的 maxWidth 是整行）且没设 widthFactor 时，会
        // 撑满整行宽度。结果就是每个胶囊都是一整行长条，一行只能放一个，
        // 14 条线路铺成 14 行、上下留白几十像素——2026-11-18 用户截图
        // 报的"线路太占地方"就是这个。
        //
        // widthFactor: 1 = 宽度收缩到文字宽度（高度由外层 height 定死）。
        child: Center(
          widthFactor: 1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: tv ? Ts.subtitle : Ts.bodySm,
                  color: nameColor,
                  // **字重不能随选中变**。选中态原来是 w600，字一粗整条胶囊
                  // 就宽出 2~4px，`Wrap` 重新折行，同一行后面的线被挤到下一行
                  // —— 用户点一下就看到「整个排版变了一下」（2026-12-10 截图）。
                  // 选中已经靠橙底 + 白字区分，够醒目，不必再加粗。
                  fontWeight: FontWeight.w400,
                  // 判死加删除线：只压暗颜色在浅色主题下差别太小，
                  // 用户扫一眼分不出「这条死了」和「这条没选中」
                  decoration:
                      dead ? TextDecoration.lineThrough : TextDecoration.none,
                  decorationColor: context.palette.textDim,
                ),
              ),
              // 标签槽**宽度固定**，还没测的线路也占着同样位置。
              //
              // 否则每测完一条，胶囊就突然长出 `129ms`、宽出 40px，
              // `Wrap` 在这一刻重新折行 —— 用户眼看着整排位置挪动，
              // 手指底下的胶囊已经换了（2026-12-10 用户截图：点选后
              // 「整个排版变一下」）。
              //
              // 预留下来之后，测前测后宽度一模一样，变的是字的有无，
              // 不是位置。38 是按 `2399ms`（tabular 6 字符）量的；
              // `不可用`（3 个汉字）也在这个宽度内。
              SizedBox(width: tv ? 8 : 5),
              SizedBox(
                width: slotW,
                child: probe == null || (!showsMs && !dead)
                    // 未测 / 未测出：什么都不写，但**位置照留**。
                    ? null
                    : Text(
                        showsMs ? '${probe.ms}ms' : '不可用',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: tv ? Ts.body : Ts.caption,
                          // 选中态底色是主色，danger 压在上面看不清，改用半透明白
                          color: active
                              ? Colors.white.withValues(alpha: 0.75)
                              : (showsMs
                                  ? context.palette.textDim
                                  : SemColor.danger),
                          fontWeight: FontWeight.w500,
                          // 数字要等宽，否则一串线路的 ms 上下不对齐，看着像乱的
                          fontFeatures: const [
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!tv) return body;
    return TvFocus(
      radius: 23,
      onActivate: () => onSelect(name),
      child: body,
    );
  }
}
