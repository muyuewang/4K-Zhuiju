/// 4K路线清单的「请求拼装」验证。
///
/// 这个源的成败有一半不在脚本里，而在**宿主怎么把播放页地址塞进
/// resolve 的 query**：页面地址里有 `://`、`?`、`=`、`&`，随便一个
/// 没编码就会把 query 切成两半——上游收到的是被截断的地址，
/// 返回「缺少URL」，而现象看起来像「这个源所有片子都解析失败」。
///
/// 另一半是 `ac=detail`：本源列表接口不带封面，清单里 list / search
/// 都改用了 detail 模式。这两条都是「改一行就静默坏掉」的配置，
/// 用测试钉住。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/plugin/plugin_fetch.dart';
import 'package:zhuiju/core/plugin/plugin_manifest.dart';

void main() {
  late PluginManifest manifest;

  setUpAll(() {
    final index = File('../../config/plugins/index.json');
    final raw = jsonDecode(index.readAsStringSync()) as Map;
    final entry = (raw['plugins'] as List)
        .cast<Map>()
        .firstWhere((e) => e['id'] == 'fuying4k');
    manifest = PluginManifest.fromJson(entry)!;
  });

  test('播放页地址进 resolve 时必须完整编码', () {
    const page =
        'https://v.youku.com/v_show/id_XNjU4NDQ4ODU2OA==.html?spm=a2h0k.11417342';
    final p = prepareRequest(
      manifest: manifest,
      req: manifest.resolveRequest!,
      // 与 RemoteJsSource.resolveUrl 传给 _fetch 的参数一致
      params: <String, String>{'url': page, 'id': '2650', 'episode': '1'},
    );

    // 不写死域名：这个站的线路域名换得比别的源勤（2026-12-07 就整站换过一次，
    // 老域名 kuyingju.cc 被站方标记「未开通」，接口全 404）。断言「拼到当前
    // baseUrl 上」即可，别让换域名本身把测试弄红。
    expect(p.url, startsWith('${manifest.baseUrl}/api/fuyingapi.php?'));
    final q = Uri.parse(p.url).queryParameters;
    expect(q['fy'], '4k');
    // 关键：解码回来必须与原地址逐字符相同（`==` `.html?spm=` 一个都不能丢）
    expect(q['url'], page);
  });

  test('列表 / 搜索都用 ac=detail（list 模式没有封面）', () {
    final list = prepareRequest(
      manifest: manifest,
      req: manifest.listRequest!,
      params: <String, String>{'page': '2', 'category': '7'},
    );
    final lq = Uri.parse(list.url).queryParameters;
    expect(lq['ac'], 'detail');
    expect(lq['fy'], '4k');
    expect(lq['t'], '7');
    expect(lq['pg'], '2');

    final search = prepareRequest(
      manifest: manifest,
      req: manifest.searchRequest!,
      params: <String, String>{'page': '1', 'keyword': '凡人修仙传'},
    );
    final sq = Uri.parse(search.url).queryParameters;
    expect(sq['ac'], 'detail');
    expect(sq['wd'], '凡人修仙传');
  });

  test('详情按 ids 取，且仍带 fy=4k', () {
    final p = prepareRequest(
      manifest: manifest,
      req: manifest.detailRequest!,
      params: <String, String>{'id': '60230'},
    );
    final q = Uri.parse(p.url).queryParameters;
    expect(q['ac'], 'detail');
    expect(q['ids'], '60230');
    expect(q['fy'], '4k');
  });

  test('请求带 Referer：上游按来源放行', () {
    final p = prepareRequest(
      manifest: manifest,
      req: manifest.resolveRequest!,
      params: <String, String>{'url': 'https://www.iqiyi.com/v_1.html'},
    );
    // Referer 必须跟主域名同源。写成旧域名时上游看到的是「来自别处」，
    // 这类站对来源敏感，排查起来只会怀疑签名。
    expect(p.headers['Referer'], '${manifest.baseUrl}/');
  });

  test('备用域名可用且去重（换线时宿主能自动切）', () {
    final bases = manifest.baseCandidates;
    expect(bases.first, manifest.baseUrl, reason: '主域名必须排在第一个');
    expect(bases.length, greaterThan(1),
        reason: '4K路线常年换域名，至少要留一个备用根地址');
    expect(bases.toSet().length, bases.length, reason: '候选里不能有重复域名');
    for (final b in bases) {
      final u = Uri.parse(b);
      expect(u.scheme, 'https', reason: '候选只允许 https：$b');
      expect(u.host, isNotEmpty, reason: '候选缺主机名：$b');
    }
  });
}
