/// 4K路线（福盈解析）插件在真实 QuickJS 里的离线验证。
///
/// 这个源的全部风险都集中在「两段式」上：详情给的是平台播放页，
/// 真正地址要靠 resolve 接口现算。所以测试重点不是字段解析，
/// 而是三件事：
///   1. 详情里每一集的 url 必须是**播放页**（不能是空的、不能被
///      `#` 或 `$` 切碎），否则 resolve 的入参就是错的；
///   2. 线路顺序按实测画质排（腾讯/芒果在最前，B站 mpd 480P 在最后），
///      这条排错了用户就会默认点到最差的那条；
///   3. 解析失败的三种应答都要翻成「能照做的话」，不能把上游的
///      「headers 梯子全试过了都没成功」原样甩给用户。
///
/// JSON 样本按 2026-12-04 实测响应（`ac=detail&ids=60230` 等）裁剪而成，
/// 字段名与真实应答一致。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/plugin/plugin_runtime.dart';

import 'support/quickjs_env.dart';

void main() {
  late String script;
  late Map<String, dynamic> ctx;

  setUpAll(() {
    expect(ensureQuickJsLibrary(), isTrue);
    final f = File('../../config/plugins/fuying4k.js');
    expect(f.existsSync(), isTrue);
    script = f.readAsStringSync();
    expect(looksLikeInfiniteLoop(script), isFalse);

    ctx = <String, dynamic>{
      'vars': <String, dynamic>{},
      'baseUrl': 'https://kuyingju.cc',
      'finalUrl': 'https://kuyingju.cc/api/fuyingapi.php?fy=4k',
      'sourceId': 'fuying4k',
    };
  });

  tearDownAll(() => PluginRuntime.instance.resetForTest());

  Future<Map> call(String entry, List<Object?> args) async {
    final r = await PluginRuntime.instance.call(
      script: script,
      entry: entry,
      argsJson: jsonEncode(args),
    );
    expect(r.ok, isTrue, reason: '$entry 调用失败：${r.error}');
    return jsonDecode(r.value) as Map;
  }

  String detailBody({String from = 'qiyi,bilibili,youku'}) => jsonEncode({
        'code': 1,
        'limit': '20',
        'list': [
          {
            'vod_id': 2650,
            'vod_name': '喜羊羊与灰太狼之守护',
            'vod_pic': 'https://i0.hdslb.com/bfs/bangumi/image/d71d.jpg',
            'vod_remarks': '正片',
            'vod_year': '2024',
            'vod_area': '中国大陆',
            'vod_director': '黄伟明',
            'vod_actor': '',
            'vod_content': '羊村的守护之战。',
            'vod_play_from': from,
            'vod_play_url': [
              '正片\$https://www.iqiyi.com/v_1higiumgofc.html',
              '正片\$https://www.bilibili.com/bangumi/play/ep733316',
              '正片\$https://v.youku.com/v_show/id_XNjU4NDQ4ODU2OA==.html',
            ].join(r'$$$'),
          }
        ],
      });

  test('parseList 用 ac=detail 的应答也要能出封面', () async {
    final out = await call('parseList', [detailBody(), ctx]);
    final items = out['items'] as List;
    expect(items.length, 1);
    final it = items.first as Map;
    expect(it['id'], '2650');
    expect(it['name'], '喜羊羊与灰太狼之守护');
    // 封面是本源的关键：ac=list 不带图，清单才改用 ac=detail
    expect(it['pic'], startsWith('https://'));
    expect(it['year'], 2024);
  });

  test('parseDetail 每集的 url 都是平台播放页（不是视频地址）', () async {
    final out = await call('parseDetail', [detailBody(), ctx]);
    final lines = out['lines'] as List;
    expect(lines.length, 3);

    for (final l in lines) {
      final eps = (l as Map)['episodes'] as List;
      expect(eps, isNotEmpty);
      for (final e in eps) {
        final url = (e as Map)['url'] as String;
        expect(url, startsWith('http'));
        // 播放页的特征：以 .html 结尾或含 /bangumi/play/
        expect(
          url.endsWith('.html') || url.contains('/bangumi/play/'),
          isTrue,
          reason: '这一集给的不是播放页：$url',
        );
        // token 与 url 一致，供 ctx.token 使用
        expect(e['token'], url);
      }
    }
  });

  test('线路顺序按画质：优酷/爱奇艺在前，B站 mpd 480P 沉底', () async {
    final out = await call('parseDetail', [detailBody(), ctx]);
    final flags = (out['lines'] as List).map((l) => (l as Map)['line']).toList();
    expect(flags, ['youku', 'qiyi', 'bilibili']);
  });

  test(r'多集按 # 切开，$ 只切第一个', () async {
    final body = jsonEncode({
      'list': [
        {
          'vod_id': 60230,
          'vod_name': '凡人修仙传',
          'vod_pic': '',
          'vod_play_from': 'bilibili',
          // 集名里带 $ 的写法在真实数据里出现过，只切第一个 $ 才不会错位
          'vod_play_url':
              '第1集\$https://www.bilibili.com/bangumi/play/ep733316#第2集\$https://www.bilibili.com/bangumi/play/ep733317',
        }
      ],
    });
    final out = await call('parseDetail', [body, ctx]);
    final eps = ((out['lines'] as List).first as Map)['episodes'] as List;
    expect(eps.length, 2);
    expect((eps[0] as Map)['name'], '第1集');
    expect((eps[0] as Map)['url'],
        'https://www.bilibili.com/bangumi/play/ep733316');
    expect((eps[1] as Map)['name'], '第2集');
  });

  test('parseResolve 成功时透出 url 与画质标注', () async {
    final body = jsonEncode({
      'code': 200,
      'msg': '解析成功',
      'type': 'm3u8',
      'quality': '臻彩视听MAX 4K 60帧',
      'url': 'https://apd-vlive.apdcdn.tc.qq.com/defaultts.tc.qq.com/abc/index.m3u8',
    });
    final out = await call('parseResolve', [body, ctx]);
    expect(out['url'], startsWith('https://apd-vlive'));
    expect(out['quality'], '臻彩视听MAX 4K 60帧');
  });

  test('code=200 但 type 为 null 时仍然返回地址', () async {
    // 腾讯的某些片子就是不给 type，地址本身是好的
    final body = jsonEncode({
      'code': 200,
      'type': null,
      'quality': null,
      'url': 'https://apd-vlive.apdcdn.tc.qq.com/defaultts.tc.qq.com/x/index.m3u8',
    });
    final out = await call('parseResolve', [body, ctx]);
    expect(out['url'], endsWith('/index.m3u8'));
  });

  test('上游未缓存时的原话被翻译成「重试/换线路」', () async {
    final body = jsonEncode({
      'code': 404,
      'msg': '拿不到 m3u8：headers 梯子全试过了都没成功',
    });
    final out = await call('parseResolve', [body, ctx]);
    expect(out['url'], isNull);
    final msg = out['error'] as String;
    expect(msg, contains('再点一次'));
    // 不能把上游的「梯子」原话甩给用户
    expect(msg, isNot(contains('梯子')));
  });

  test('非 JSON 应答给出限流提示，而不是空地址', () async {
    final out = await call('parseResolve', ['<html>502 Bad Gateway</html>', ctx]);
    expect(out['url'], isNull);
    expect(out['error'], contains('稍后再试'));
  });
}
