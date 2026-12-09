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
}
