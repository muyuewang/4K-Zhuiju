/// 分类页的年份筛选。
///
/// 两个来源的痛点：
///   1. 看剧的分类接口支持 `year=`，但清单里没人传 —— 于是电视剧第一屏
///      混进 2022/2023 的旧片（用户 2026-12-09 截图反馈）。
///   2. 其余采集站**根本不支持**年份参数，服务端筛不了，只能客户端重排。
///
/// 这里把两层的契约都钉住，尤其是「参数没值就整条不发」——
/// 发成 `year=` 会让看剧的 Zod 校验直接 400，而 400 在界面上只会显示
/// 「这个源暂时不可用」，排查时会绕很远。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/models.dart';
import 'package:zhuiju/core/plugin/plugin_fetch.dart';
import 'package:zhuiju/core/plugin/plugin_manifest.dart';
import 'package:zhuiju/core/source/new_year_first.dart';

PluginManifest _mk({bool listYearFilter = false}) =>
    PluginManifest.fromJson(<String, dynamic>{
      'id': 'js_t',
      'name': 't',
      'baseUrl': 'https://api.example.com',
      'script': 'config/plugins/x.js',
      'categories': [
        {'id': 'series', 'name': '电视剧'},
      ],
      if (listYearFilter) 'listYearFilter': true,
      'list': {
        'path': '/v1/browse/catalog',
        'query': {'page': '{page}', 'kind': '{category}', 'year': '{year}'},
      },
    })!;

Drama _d(String name, int year) => Drama(id: name, name: name, year: year);

void main() {
  group('可选占位符：没有取值就不发这个参数', () {
    test('模板写了 {year}、params 没给 → URL 里没有 year', () {
      final p = prepareRequest(
        manifest: _mk(),
        req: const PluginRequest(
          path: '/v1/browse/catalog',
          query: {'page': '{page}', 'kind': '{category}', 'year': '{year}'},
        ),
        params: {'page': '1', 'category': 'series'},
      );
      expect(p.url.contains('year'), isFalse, reason: p.url);
      expect(p.url.contains('%7Byear%7D'), isFalse, reason: p.url);
      expect(p.url, 'https://api.example.com/v1/browse/catalog?page=1&kind=series');
    });

    test('params 给了 year → 正常带上', () {
      final p = prepareRequest(
        manifest: _mk(listYearFilter: true),
        req: const PluginRequest(
          path: '/v1/browse/catalog',
          query: {'page': '{page}', 'kind': '{category}', 'year': '{year}'},
        ),
        params: {'page': '1', 'category': 'series', 'year': '2026'},
      );
      expect(p.url, contains('year=2026'));
    });

    test('混拼值（20{year}）不被整条丢弃', () {
      // 只有「整串就是一个占位符」才代表可以省略。混拼的模板里
      // 固定部分也是有意义的内容，丢掉等于把参数改坏了。
      final p = prepareRequest(
        manifest: _mk(),
        req: const PluginRequest(
          path: '/v1/browse/catalog',
          query: {'v': '20{year}'},
        ),
        params: <String, String>{},
      );
      expect(p.url, contains('v=20'));
    });

    test('{category} 空串仍然发送（不适用可选语义）', () {
      // 采集站的 `t=` 与「不带 t」语义可能不同，不能顺手一起改。
      final p = prepareRequest(
        manifest: _mk(),
        req: const PluginRequest(
          path: '/api',
          query: {'t': '{category}'},
        ),
        params: {'category': ''},
      );
      expect(p.url, contains('t='));
    });

    test('清单开关默认关', () {
      expect(_mk().listYearFilter, isFalse);
      expect(_mk(listYearFilter: true).listYearFilter, isTrue);
    });

    test('开关能过一遍 toJson/fromJson 不丢', () {
      final back = PluginManifest.fromJson(_mk(listYearFilter: true).toJson())!;
      expect(back.listYearFilter, isTrue);
    });
  });

  group('当年优先重排', () {
    final now = DateTime.now().year;

    test('当年的顶到前面，且不丢条目', () {
      final src = [
        _d('old2022', 2022),
        _d('new', now),
        _d('old2023', 2023),
        _d('new2', now),
      ];
      final out = preferNewYearFirst(src);
      expect(out.length, src.length);
      expect(out.take(2).map((e) => e.name), ['new', 'new2']);
      expect(out.skip(2).map((e) => e.name), ['old2022', 'old2023']);
    });

    test('同档内保持源站下发的原顺序', () {
      final src = [
        _d('a', 2024),
        _d('b', 2025),
        _d('c', 2023),
      ];
      final out = preferNewYearFirst(src);
      expect(out.map((e) => e.name), ['a', 'b', 'c']);
    });

    test('年份未知（0）沉到最后一档', () {
      final src = [
        _d('unknown', 0),
        _d('new', now),
        _d('y2024', 2024),
      ];
      final out = preferNewYearFirst(src);
      expect(out.map((e) => e.name), ['new', 'y2024', 'unknown']);
    });

    test('整页都是同一年时原样返回（连对象都不新建）', () {
      final src = [_d('a', 2024), _d('b', 2024)];
      expect(identical(preferNewYearFirst(src), src), isTrue);
    });

    test('单条与空列表不炸', () {
      expect(preferNewYearFirst(const []), isEmpty);
      expect(preferNewYearFirst([_d('x', 2022)]).length, 1);
    });
  });

  group('当年不够就往前补年', () {
    int now = 2026;
    late List<String?> calls;

    setUp(() {
      now = 2026;
      calls = <String?>[];
    });

    /// 按年份返回假数据，并记录调用顺序。
    Future<List<Drama>> Function(String?) fake(Map<String?, int> byYear) {
      return (String? y) async {
        calls.add(y);
        final n = byYear[y] ?? 0;
        return [for (var i = 0; i < n; i++) _d('${y}_$i', int.tryParse(y ?? '') ?? 0)];
      };
    }

    test('当年满一页就不再往前拉（只发 1 次请求）', () async {
      final out = await loadRecentYearTiers(fake({'2026': 20}), now: now);
      expect(calls, ['2026']);
      expect(out.length, 20);
    });

    test('当年不足阈值 → 拉去年补，凑够就停', () async {
      final out = await loadRecentYearTiers(
        fake({'2026': 5, '2025': 20, '2024': 20}),
        now: now,
      );
      expect(calls, ['2026', '2025']);
      expect(out.length, 25);
      // 当年在前，去年补在后
      expect(out.first.name, '2026_0');
      expect(out.last.name, '2025_19');
    });

    test('去年也没有 → 继续补前年，最多 3 档', () async {
      final out = await loadRecentYearTiers(
        fake({'2026': 2, '2025': 0, '2024': 3}),
        now: now,
      );
      expect(calls, ['2026', '2025', '2024']);
      expect(out.length, 5, reason: '年份用尽但不足阈值，不再无限往前拉');
    });

    test('三档全空且允许兜底 → 退回不限年份', () async {
      final out = await loadRecentYearTiers(
        fake({null: 9}),
        now: now,
      );
      expect(calls, ['2026', '2025', '2024', null]);
      expect(out.length, 9);
    });

    test('翻页时不兜底（第 2 页空了就是真到底了）', () async {
      final out = await loadRecentYearTiers(
        fake({null: 9}),
        now: now,
        fallbackToAllYears: false,
      );
      expect(calls, ['2026', '2025', '2024']);
      expect(out, isEmpty);
    });

    test('同一部片出现在两个年份档里只留一条', () async {
      Future<List<Drama>> fetch(String? y) async {
        calls.add(y);
        return [
          _d('dup', y == '2026' ? 2026 : 2025),
          _d('${y}_only', int.tryParse(y ?? '') ?? 0),
        ];
      }

      final out = await loadRecentYearTiers(fetch, now: now);
      expect(out.map((e) => e.name),
          ['dup', '2026_only', '2025_only', '2024_only']);
    });
  });
}
