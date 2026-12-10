import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/models.dart';

/// 换源搜索关键词的提取规则。
///
/// 背景（2026-12-10 用户报「最近播放点进去没法看」）：记录指向的源域名
/// 失效后，唯一的出路是拿剧名去别的源重搜。采集站的标题带副标题，
/// 全名搜不到，必须剥成主名。
void main() {
  group('switchSearchKeyword', () {
    test('剥掉中文冒号后的副标题', () {
      expect(switchSearchKeyword('凡人修仙传：风起天南'), '凡人修仙传');
    });

    test('剥掉英文冒号后的副标题', () {
      expect(switchSearchKeyword('Scrubs: Season 3'), 'Scrubs');
    });

    test('剥掉全角/半角括号里的备注', () {
      expect(switchSearchKeyword('某某剧（2026）'), '某某剧');
      expect(switchSearchKeyword('某某剧(全集)'), '某某剧');
      expect(switchSearchKeyword('某某剧【完结】'), '某某剧');
    });

    test('没有副标题时原样返回（含书名号间隔号）', () {
      expect(switchSearchKeyword('时光代理人 第三季'), '时光代理人 第三季');
      expect(switchSearchKeyword('鲁滨逊漂流记 · 第一季'), '鲁滨逊漂流记 · 第一季');
    });

    test('首尾空白清掉', () {
      expect(switchSearchKeyword('  兰香如故  '), '兰香如故');
    });

    test('剥完只剩一个字时退回原名（大概率是切错了）', () {
      expect(switchSearchKeyword('A：B'), 'A：B');
    });

    test('空串不炸', () {
      expect(switchSearchKeyword(''), '');
      expect(switchSearchKeyword('   '), '');
    });
  });
}
