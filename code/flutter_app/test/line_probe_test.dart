/// 线路探活的判定口径测试。
///
/// 为什么值得写：探活结论会直接决定「面板上哪条线被标成不可用、被排到
/// 最后、被跳过不选」。判错一边是**误杀好线路**（用户点不到能播的源），
/// 另一边是**放过死线路**（标着 200ms 结果转圈）。这两种错都只有真机上
/// 才能发现，代价高，所以用本地 HTTP 服务把每种响应形态钉死。
///
/// 2026-12-09 的教训：Python 端探针把「Session 级 Referer」当成了无害
/// 默认值，结果看剧的官方线（字节 CDN）全被判 403，一条能播的 720P 线
/// 被误杀。这里用 [server] 的 `sawReferer` 把「探活绝不发 Referer」
/// 变成断言，防止有人后来"顺手补一个 Referer 更安全"。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zhuiju/core/line_probe.dart';

/// 本地假源站：按路径返回不同的「真实世界形态」
class _FakeCdn {
  late HttpServer _server;
  final List<String> referers = [];
  final List<String> ranges = [];
  final List<String> paths = [];

  String get base => 'http://127.0.0.1:${_server.port}';

  bool get sawReferer => referers.any((r) => r.isNotEmpty);

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final p = req.uri.path;
    paths.add(p);
    referers.add(req.headers.value(HttpHeaders.refererHeader) ?? '');
    ranges.add(req.headers.value(HttpHeaders.rangeHeader) ?? '');
    final res = req.response;

    void send(int code, String type, [List<int>? body]) {
      res.statusCode = code;
      res.headers.contentType = ContentType.parse(type);
      if (body != null) res.add(body);
      res.close().ignore();
    }

    const okTs = <int>[0x47, 0x40, 0x11, 0x10, 0, 0, 0, 0];

    if (p == '/master.m3u8') {
      // 主清单 → 变体 → 分片，全通
      send(200, 'application/vnd.apple.mpegurl',
          utf8.encode('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900k\nv/idx.m3u8\n'));
    } else if (p == '/v/idx.m3u8') {
      send(200, 'application/vnd.apple.mpegurl',
          utf8.encode('#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\nseg0.ts\n'));
    } else if (p == '/v/seg0.ts') {
      res.statusCode = 206; // Range 请求的标准返回
      res.headers.contentType = ContentType.parse('video/mp2t');
      res.add(okTs);
      res.close().ignore();
    } else if (p == '/deadseg.m3u8') {
      // 清单正常，但分片 404 —— 只看清单就会误判成可播
      send(200, 'application/vnd.apple.mpegurl',
          utf8.encode('#EXTM3U\n#EXTINF:10,\nnosuch.ts\n'));
    } else if (p == '/nosuch.ts') {
      send(404, 'text/plain', utf8.encode('not found'));
    } else if (p == '/movie.mp4') {
      // 直出 mp4
      res.statusCode = 206;
      res.headers.contentType = ContentType.parse('video/mp4');
      res.add(Uint8List(64));
      res.close().ignore();
    } else if (p == '/holder.jpg') {
      // 换票后直接给占位图（看剧 1080P-官方Z 的真实形态）
      send(200, 'image/jpeg', Uint8List(32));
    } else if (p == '/blocked.mp4') {
      // 反向代理没配好 / 防盗链回网页
      send(200, 'text/html', utf8.encode('<html>forbidden</html>'));
    } else if (p == '/nope.mp4') {
      // 源站明确拒绝
      send(403, 'text/html', utf8.encode('<html>denied</html>'));
    } else {
      send(404, 'text/plain', utf8.encode('404'));
    }
  }
}

void main() {
  late _FakeCdn cdn;

  setUpAll(() async {
    cdn = _FakeCdn();
    await cdn.start();
  });

  tearDownAll(() async {
    await cdn.stop();
  });

  group('probeMedia 判定', () {
    test('主清单 → 变体 → 分片全通 → 可播', () async {
      final r = await LineProber.probeMedia('${cdn.base}/master.m3u8');
      expect(r.ok, isTrue, reason: r.note);
      expect(r.kind, 'm3u8');
      // 三层都真的请求过
      expect(cdn.paths, contains('/v/idx.m3u8'));
      expect(cdn.paths, contains('/v/seg0.ts'));
    });

    test('清单 200 但分片 404 → 不可播（只测清单会漏判）', () async {
      final r = await LineProber.probeMedia('${cdn.base}/deadseg.m3u8');
      expect(r.ok, isFalse);
      expect(r.note, contains('分片'));
      expect(r.note, contains('404'));
    });

    test('直出 mp4 的 206 是正常响应，不能当失败', () async {
      final r = await LineProber.probeMedia('${cdn.base}/movie.mp4');
      expect(r.ok, isTrue, reason: r.note);
      expect(r.kind, 'mp4');
    });

    test('返回 image/* 判死（占位图 / 防盗链回图）', () async {
      final r = await LineProber.probeMedia('${cdn.base}/holder.jpg');
      expect(r.ok, isFalse);
      expect(r.note, contains('图片'));
    });

    test('200 但内容其实是网页 → 判死', () async {
      final r = await LineProber.probeMedia('${cdn.base}/blocked.mp4');
      expect(r.ok, isFalse);
      expect(r.note, contains('网页'));
    });

    test('403 判死，且文案带状态码', () async {
      final r = await LineProber.probeMedia('${cdn.base}/nope.mp4');
      expect(r.ok, isFalse);
      expect(r.note, contains('403'));
    });

    test('连不上（端口关闭）判死而不是抛异常', () async {
      final r = await LineProber.probeMedia('http://127.0.0.1:1/x.mp4');
      expect(r.ok, isFalse);
      expect(r.note, isNotEmpty);
    });
  });

  group('请求形态', () {
    test('绝不发 Referer', () async {
      // 看剧官方线走字节 CDN：带片站 Referer 一律 403（2026-12-09 实测）。
      // 这条断言守的是「探针与播放器请求条件一致」。
      cdn.referers.clear();
      await LineProber.probeMedia('${cdn.base}/master.m3u8');
      expect(cdn.sawReferer, isFalse,
          reason: '探活请求里出现了 Referer：${cdn.referers}');
    });

    test('用 Range 只取首部字节，不整段下载', () async {
      cdn.ranges.clear();
      await LineProber.probeMedia('${cdn.base}/movie.mp4');
      expect(cdn.ranges, isNotEmpty);
      expect(cdn.ranges.first, startsWith('bytes=0-'));
    });
  });

  group('orderByProbe 排序', () {
    const fast = LineProbeResult.good(120, 'm3u8');
    const slow = LineProbeResult.good(2400, 'mp4');
    const dead = LineProbeResult.bad('HTTP 502');

    test('可播按耗时升序排在最前', () {
      final out = orderByProbe(
        ['A', 'B', 'C', 'D'],
        {'A': slow, 'B': dead, 'C': fast},
      );
      expect(out, ['C', 'A', 'D', 'B']);
    });

    test('未测的夹在中间，保持原顺序', () {
      final out = orderByProbe(['x1', 'x2', 'x3'], {'x2': dead});
      expect(out, ['x1', 'x3', 'x2']);
    });

    test('没有结论时原样返回（不能因为探活把顺序打乱）', () {
      final names = ['A', 'B', 'C'];
      expect(orderByProbe(names, const {}), names);
    });

    test('全部判死时顺序不变，不会乱跳', () {
      final out = orderByProbe(
        ['A', 'B', 'C'],
        {'A': dead, 'B': dead, 'C': dead},
      );
      expect(out, ['A', 'B', 'C']);
    });
  });

  group('LineProbeCache', () {
    setUp(() => LineProbeCache.clear());

    test('同键命中，写进去的结论原样取出', () {
      const r = LineProbeResult.good(88, 'mp4');
      final k = LineProbeCache.keyOf('drama1', '线路A');
      LineProbeCache.put(k, r);
      expect(LineProbeCache.get(k), same(r));
    });

    test('剧不同 → 键不同（同一线路在不同剧上的地址不同）', () {
      final a = LineProbeCache.keyOf('drama1', '线路A');
      final b = LineProbeCache.keyOf('drama2', '线路A');
      expect(a, isNot(b));
    });
  });
}
