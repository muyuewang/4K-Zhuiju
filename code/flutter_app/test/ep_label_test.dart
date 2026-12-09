/// 集名（`epLabel`）的判定测试。
///
/// 这里守的是 2026-12-09 用户截图报的两个现象：
///   - 综艺《现在就出发第四季》96 集全显示「第1集…第96集」，
///     真正的「20261010(第1期上)」被吞掉；
///   - 橘汁的《CCTV直播》26 个台全显示「第1集…第26集」，
///     CCTV-1/2/5 一个都认不出来。
///
/// 根因是旧实现 `episode > 0 ? '第N集' : title` —— 集数几乎恒大于 0，
/// 等于**无条件丢弃接口给的名称**。修好之后必须同时保住两件事：
/// 有真名就用真名；只有序号时仍然能稳定地显示「第N集」（跨源换集、
/// 观看记录、断点续播都靠这个标签对齐，不能乱）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/models.dart';

DramaVideo _v({
  String title = '',
  String titleOld = '',
  int episode = 0,
}) =>
    DramaVideo(
      id: 'x',
      title: title,
      titleOld: titleOld,
      path: 'https://a/b.m3u8',
      source: 's',
      episode: episode,
    );

void main() {
  group('真名优先', () {
    test('序号型 title + titleOld 有真名 → 用真名（CCTV 直播）', () {
      expect(_v(title: '1', titleOld: 'CCTV1综合', episode: 1).epLabel, 'CCTV1综合');
      expect(_v(title: '5', titleOld: 'CCTV5+体育赛事', episode: 5).epLabel,
          'CCTV5+体育赛事');
    });

    test('title 本身就是真名 → 原样显示（综艺）', () {
      expect(_v(title: '20261010(第1期上)', episode: 4).epLabel, '20261010(第1期上)');
      expect(_v(title: '2026-09-05 回顾特辑', episode: 1).epLabel, '2026-09-05 回顾特辑');
      expect(_v(title: '先导片', episode: 1).epLabel, '先导片');
    });

    test('「第1期上」这类带后缀的不算纯序号，保留', () {
      expect(_v(title: '第1期上', episode: 3).epLabel, '第1期上');
    });

    test('titleOld 是真名时压过「第N集」形态的 title', () {
      expect(_v(title: '第3集', titleOld: '第3期：捣蛋鱼医生', episode: 3).epLabel,
          '第3期：捣蛋鱼医生');
    });
  });

  group('只有序号时仍然稳定', () {
    test('纯数字 title → 第N集', () {
      expect(_v(title: '7', episode: 7).epLabel, '第7集');
    });

    test('空 title → 第N集', () {
      expect(_v(title: '', episode: 12).epLabel, '第12集');
    });

    test('「第N集」形态 → 第N集（按 episode，不按 title）', () {
      // 采集站偶尔 title 与 episode 不一致，以 episode 为准（旧行为不变）
      expect(_v(title: '第1集', episode: 9).epLabel, '第9集');
    });

    test('没有集数也没有标题 → 空串，不能显示成「第0集」', () {
      expect(_v().epLabel, '');
    });

    test('直播频道没有集数时仍能显示台名', () {
      expect(_v(title: '1', titleOld: '浙江卫视').epLabel, '浙江卫视');
    });
  });
}
