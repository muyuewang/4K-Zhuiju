/// 插件索引的整体校验：31 个源必须全部能被宿主接受。
///
/// 单个源的脚本测试只验证「解析逻辑」，这里验证的是「配置本身」——
/// id 重复、脚本路径写错、signEntry 拼错、请求头黑名单命中……
/// 任何一种都会让该源在应用里凭空消失，而且没有任何提示。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/plugin/plugin_manifest.dart';
import 'package:zhuiju/core/plugin/plugin_runtime.dart';

void main() {
  test('index.json 里 31 个源全部合法且脚本齐全', () {
    final index = File('../../config/plugins/index.json');
    expect(index.existsSync(), isTrue);
    final raw = jsonDecode(index.readAsStringSync()) as Map;
    final list = raw['plugins'] as List?;
    expect(list, isNotNull);

    final ids = <String>{};
    for (final entry in list!) {
      final m = PluginManifest.fromJson(entry);
      expect(m, isNotNull, reason: '配置无法解析：$entry');
      expect(m!.id, isNotEmpty);
      expect(ids.add(m.id), isTrue, reason: 'id 重复：${m.id}');
      expect(m.validate(), isNull, reason: '${m.id} 校验失败：${m.validate()}');

      final script = File('../../${m.script}');
      expect(script.existsSync(), isTrue,
          reason: '${m.id} 的脚本不存在：${script.path}');
      final code = script.readAsStringSync();
      expect(code.trim().isNotEmpty, isTrue, reason: '${m.id} 的脚本是空的');
      expect(looksLikeInfiniteLoop(code), isFalse,
          reason: '${m.id} 的脚本含疑似死循环，宿主会拒绝装载');
    }

    expect(list.length, 31, reason: '31 个源必须全部插件化，一个都不能漏');
    // 2026-12-04 从 pages-direct-upload 站点（_worker.js 的 CMS_SITES）接入的 10 个源。
    // 实测：列表/分类/详情全部 200，其中 7 个首条 m3u8 拉通（206 + #EXTM3U）。
    // 最大/茅台/牛牛 的接口正常但播放 CDN 本机双通道不可达，属「能浏览不能播」，
    // 按既有原则保留，等真机反馈再决定去留。
    for (final id in const [
      'mdzy', 'xigua', 'wsyzy', 'hhzy', 'uku',
      'zuida', 'zy360', 'maotai', 'niuniu', 'mg',
    ]) {
      expect(ids.contains(id), isTrue, reason: '$id 缺失');
    }
    // 西瓜是唯一新增的 XML 源，脚本必须指向 maccms-xml.js，
    // 否则宿主用 JSON.parse 吃 XML 会静默返回空列表。
    for (final entry in list) {
      if ((entry as Map)['id'] == 'xigua') {
        expect(entry['script'], 'config/plugins/maccms-xml.js');
      }
    }
    // 用户明确点名的曾缺失源（三角洲已于 2026-11-19 剔除：
    // 上游 43.248.117.149:5656 连列表都回 502 upstream connect failed，整源已废）
    for (final id in const [
      'pianku', 'jisu', 'kvm4k', 'kanju', 'ddys'
    ]) {
      expect(ids.contains(id), isTrue, reason: '$id 仍然缺失');
    }
    // 已剔除的源不能悄悄回来
    expect(ids.contains('sanjiaozhou'), isFalse,
        reason: '三角洲已因整站 502 剔除，不该再出现在清单里');
    // 剧踪是 2026-11-19 新增：唯一一个需要 cookieJar（Cookie 挑战）的源
    expect(ids.contains('juzong'), isTrue, reason: '剧踪源缺失');
    // 橘汁 2026-11-17 因整站 502 移除，11-19 站点复活后按用户要求恢复。
    // 它是唯一一个 protobuf + RSA 签名（signEntry）的源，也是最容易因
    // 域名再次变更而静默失效的一个 —— 所以单独断言它存在。
    expect(ids.contains('zhuiju'), isTrue, reason: '橘汁源缺失');
    // 4K路线（福盈解析）2026-12-04 新增：唯一一个「详情给平台播放页、
    // 点播时再解析成真地址」的源，清单必须配 resolve，否则每一集都会
    // 拿网页地址去喂播放器（现象：全部线路黑屏无错）。
    expect(ids.contains('fuying4k'), isTrue, reason: '4K路线源缺失');
    for (final entry in list) {
      if ((entry as Map)['id'] == 'fuying4k') {
        expect(entry['resolve'], isNotNull,
            reason: '4K路线的每一集都是平台播放页，没 resolve 就播不了');
        expect(entry['script'], 'config/plugins/fuying4k.js');
      }
    }
  });

  /// 停用也是配置的一部分：必须留下「为什么关」。
  ///
  /// 2026-12-09 对 31 个源做了全量实测（两部剧 × 全部线路），9 个源确认不可用，
  /// 已置 `enabled: false`；剩下 22 个继续启用。
  /// 同日二次复核：魔都（mdzy）与 U酷（uku）各自至少一条剧能出可播线路，
  /// 重新开启 → 7 关 24 开。
  /// 2026-12-23 再做全量探活 + 播放矩阵：橘汁换到远端下发的新域名后恢复；
  /// 4K路线站方采集到期、魔都连续两次连接重置、索尼/茅台/MG DNS 污染、
  /// 西瓜采集接口回 HTML、4K影视代理 TLS 握手失败 → 停用这 7 个，17 开 14 关。
  /// 这里守两条：
  ///   1. 关掉的必须写 disabledReason / disabledAt，否则半年后没人敢删没人敢开；
  ///   2. 启用数量只守下限，站点恢复后重新开启不该被测试拦住。
  test('停用源必须写明原因，启用数量不低于健康基线', () {
    final index = File('../../config/plugins/index.json');
    final raw = jsonDecode(index.readAsStringSync()) as Map;
    final list = (raw['plugins'] as List).cast<Map>();

    final disabled = list.where((e) => e['enabled'] == false).toList();
    final enabled = list.where((e) => e['enabled'] != false).toList();

    for (final e in disabled) {
      expect((e['disabledReason'] as String?)?.trim().isNotEmpty, isTrue,
          reason: '${e['id']} 已停用却没有 disabledReason');
      expect(e['disabledAt'], isA<String>(),
          reason: '${e['id']} 已停用却没有 disabledAt');
    }

    expect(enabled.length, greaterThanOrEqualTo(17),
        reason: '启用源只剩 ${enabled.length} 个，像是配置被误删');

    // 最大资源的搜索接口忽略关键词（实测恒返回最新 20 条），
    // 必须保持「不可搜索」，否则它会以「搜什么都算命中」污染聚合结果。
    final zuida = list.firstWhere((e) => e['id'] == 'zuida');
    expect(zuida['searchUnsupported'], isTrue,
        reason: '最大资源的搜索是假的，不标记会把无关结果混进搜索结果');
  });

  /// 看剧的分类接口支持 `year=`（实测 20/20 条落在当年），是全项目
  /// **唯一**能真按年份筛的源。开关和占位符必须成对存在：
  /// 少一个的表现是「电视剧第一屏照旧混 2022/2023」，
  /// 而两边都看不出报错，只能靠这条断言拦住。
  test('看剧必须开启年份筛选，且 list 模板带 {year}', () {
    final index = File('../../config/plugins/index.json');
    final raw = jsonDecode(index.readAsStringSync()) as Map;
    final list = (raw['plugins'] as List).cast<Map>();
    final kanju = list.firstWhere((e) => e['id'] == 'kanju');

    expect(kanju['listYearFilter'], isTrue,
        reason: '关掉它，看剧分类页会重新出现 2022/2023 的老片');
    final query = ((kanju['list'] as Map)['query'] as Map);
    expect(query['year'], '{year}',
        reason: '宿主只在模板里出现 {year} 时才会替换，缺了等于没筛');
  });
}
