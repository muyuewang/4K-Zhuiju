/// 线路探活：点开详情页后，实测「这条线路此刻到底播不播得出来」。
///
/// ## 为什么需要它
///
/// 看剧一部剧能下发 24~33 条线路，但实测（2026-12-09 全量探针，
/// 数据在 `dist/probe/`）其中固定有一批是死的：采集线的 CDN 域名不解析、
/// 回 502、或者换票后给一张占位图。它们**长得和好线路一模一样**，
/// 用户在详情页看到的只是 33 个胶囊，点哪个都是赌。
///
/// 服务端不给这个信息（`line_options` 里没有可用性字段），只能在客户端测。
///
/// ## 判定口径（照抄 Python 探针 `code/tools/probe_playback_matrix.py`）
///
///   1. `resolveUrl` 先取到真实地址（官方线要过一次 resolve-line）；
///   2. 真的去要一次数据：`Range: bytes=0-16383`，只看首字节；
///   3. 是 m3u8 就再往下走一层 —— 主清单 → 第一个变体 → **第一个分片**；
///   4. 只有分片也能取到才算「可播」。
///
/// 第 4 步不能省：只测清单会漏掉「清单 200 但分片全死」的线（西瓜资源
/// 那类）。但也不能无限往下钻，最多两层（主清单 + 分片）。
///
/// ## 三个必须踩住的坑
///
/// - **绝不发 Referer**。看剧的官方线走字节 CDN，带上片站 Referer 一律
///   403（2026-12-09 实测：裸请求 200 video/mp4，带 `Referer: kanju.ai`
///   403 text/html）。App 播放器本身也只发 UA，探针必须与播放条件一致，
///   否则会出现「测出来是死的、实际能播」这种最坏情况（上一版 Python
///   探针就因为 Session 级默认 Referer 误杀了 `高清-官方B`）。
/// - **206 是正常响应**（Range 请求的标准返回），不能当失败。
/// - **`image/*` 一律判死**：换票直接回 `.jpg` 的占位图、以及防盗链回图，
///   都是 200 + 图片。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';
import 'source/data_source.dart';

/// 探活结论。只有「可播 / 不可播」两态：中间态（比如「清单通了但分片慢」）
/// 对用户没有决策价值，反而让面板更吵。
enum LineHealth { ok, dead }

class LineProbeResult {
  final bool ok;

  /// 首字节耗时（毫秒）。`dead` 时是整条链路走完的耗时，不展示。
  final int ms;

  /// `m3u8` / `mp4` / 服务端给的 mime
  final String kind;

  /// 失败原因（给人看的一句话）
  final String note;

  const LineProbeResult({
    required this.ok,
    this.ms = 0,
    this.kind = '',
    this.note = '',
  });

  const LineProbeResult.good(int ms, String kind)
      : this(ok: true, ms: ms, kind: kind);

  const LineProbeResult.bad(String note) : this(ok: false, note: note);

  @override
  String toString() =>
      ok ? 'ok(${ms}ms,$kind)' : 'dead($note)';
}

/// 探活结果缓存。
///
/// 详情页 ↔ 播放页来回跳是高频操作，每次都重测一遍既慢又费流量
/// （官方线每条还要消耗一次 resolve-line）。同一个「剧 + 线路」在
/// 5 分钟内复用结论；换一部剧就是新的一批 CDN 地址，必须重测。
class LineProbeCache {
  LineProbeCache._();

  static const Duration ttl = Duration(minutes: 5);
  static final Map<String, _Entry> _map = {};

  static String keyOf(String dramaId, String line) => '$dramaId|$line';

  static LineProbeResult? get(String key) {
    final e = _map[key];
    if (e == null) return null;
    if (DateTime.now().difference(e.at) > ttl) {
      _map.remove(key);
      return null;
    }
    return e.result;
  }

  static void put(String key, LineProbeResult r) {
    // 无上限的缓存就是内存泄漏：用户连刷 200 部剧就会攒下几千条。
    if (_map.length > 400) {
      _map.removeWhere(
          (_, e) => DateTime.now().difference(e.at) > const Duration(minutes: 1));
      if (_map.length > 400) _map.clear();
    }
    _map[key] = _Entry(r, DateTime.now());
  }

  /// 只给测试用
  static void clear() => _map.clear();
}

class _Entry {
  _Entry(this.result, this.at);
  final LineProbeResult result;
  final DateTime at;
}

/// 按探活结论重排线路面板。
///
/// 顺序：可播（首字节耗时升序）→ 未测（保持传入顺序）→ 判死。
///
/// 「未测」刻意夹在中间而不是最前：详情页只探前 N 条，未测的基本都是
/// 排在末尾、用户本来也翻不到的线路。把它们顶到第一屏，等于让用户先看
/// 一堆没有任何信息的胶囊。
///
/// 抽成顶层函数是为了能写单测 —— 这是「用户看到的顺序」，
/// 排在哪个位置会直接影响用户点哪条线，不能让它在 widget 里无处可测。
List<String> orderByProbe(
  List<String> names,
  Map<String, LineProbeResult> probes,
) {
  if (probes.isEmpty) return names;
  final idx = <String, int>{
    for (var i = 0; i < names.length; i++) names[i]: i,
  };
  int tier(String n) {
    final p = probes[n];
    if (p == null) return 1;
    return p.ok ? 0 : 2;
  }

  final out = List<String>.from(names);
  out.sort((a, b) {
    final c = tier(a).compareTo(tier(b));
    if (c != 0) return c;
    final pa = probes[a];
    final pb = probes[b];
    if (pa != null && pb != null && pa.ok && pb.ok) {
      final m = pa.ms.compareTo(pb.ms);
      if (m != 0) return m;
    }
    return (idx[a] ?? 0).compareTo(idx[b] ?? 0);
  });
  return out;
}

class LineProber {
  LineProber._();

  /// 与播放器 `player_page.dart` 完全一致的 UA。
  ///
  /// 不能用 `Dart/xxx` 这种默认值：部分源站按 UA 分流，探针和播放器
  /// 一旦不同，测出来的结论就不适用于实际播放。
  static const String ua = 'Mozilla/5.0 (Linux; Android 9; SM-N9700) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  /// 单条线路的总预算。超过就当探测失败 —— 面板上挂一条永远转圈的
  /// 线路比给个「超时」更糟：用户会一直等它。
  static const Duration budget = Duration(seconds: 9);

  static const Duration _resolveTimeout = Duration(seconds: 5);
  static const Duration _mediaTimeout = Duration(seconds: 4);

  /// 共享连接池。懒加载，确保 `NetProxy.install()` 已经生效
  /// （它挂的是 `HttpOverrides.global`，必须在 HttpClient 构造之前装好）。
  static HttpClient? _client;

  static HttpClient get _http => _client ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 4)
    ..idleTimeout = const Duration(seconds: 10)
    ..autoUncompress = true;

  /// 释放共享连接池。
  ///
  /// 为什么要留这个出口：`HttpClient` 的每条连接在**建连那一刻**就按当时
  /// 的 `findProxy` 决定了走不走代理，之后再改环境变量，池子里的老连接
  /// 不会自己改道。用户在桌面端开关代理之后如果继续复用，请求会从旧出口
  /// 出去（表现为「改了代理但没生效，重启 App 才好」）。
  ///
  /// 顺带满足 `test/net_resource_leak_guard_test.dart` 的写法要求：
  /// 凡是自己 new 了 HttpClient 的文件，就必须有一个 close(force: true)
  /// 的出口，否则这个池子没人能收。
  static void shutdown() {
    _client?.close(force: true);
    _client = null;
  }

  /// 探一条线路。
  ///
  /// 永不抛异常：任何失败都折成 [LineProbeResult.bad]，调用方不需要
  /// try/catch（并发池里一个异常就会把整批结果吞掉）。
  static Future<LineProbeResult> probe({
    required DataSource source,
    required DramaVideo video,
  }) async {
    try {
      return await _probeInner(source, video).timeout(budget);
    } on TimeoutException {
      return const LineProbeResult.bad('超时');
    } catch (e) {
      return LineProbeResult.bad(_short(e));
    }
  }

  static Future<LineProbeResult> _probeInner(
      DataSource source, DramaVideo video) async {
    String url;
    try {
      url = await source.resolveUrl(video).timeout(_resolveTimeout);
    } on TimeoutException {
      return const LineProbeResult.bad('取址超时');
    } catch (e) {
      // 数据源抛的是 ApiException / 网络异常，message 已经够具体
      return LineProbeResult.bad(_short(e));
    }
    if (!url.startsWith('http')) {
      return const LineProbeResult.bad('取到的地址无法播放');
    }
    return probeMedia(url);
  }

  /// 只测地址本身（不含取址），公开是为了让诊断脚本/测试能单独调。
  static Future<LineProbeResult> probeMedia(String url,
      {Duration? timeout}) async {
    final sw = Stopwatch()..start();
    final t = timeout ?? _mediaTimeout;
    var cur = url;

    for (var depth = 0; depth < 3; depth++) {
      final r = await _fetch(cur, t);
      if (r.status == 0) return LineProbeResult.bad(r.note);

      final code = r.status;
      if (code == 401 || code == 403) {
        return LineProbeResult.bad('HTTP $code 拒绝访问');
      }
      if (code == 404 || code == 410) {
        return LineProbeResult.bad('HTTP $code 地址失效');
      }
      if (code >= 400) return LineProbeResult.bad('HTTP $code');

      final ct = r.ctype;
      if (ct.startsWith('image/')) {
        return const LineProbeResult.bad('返回图片（占位图）');
      }
      if (ct.contains('html') || r.text.trimLeft().startsWith('<')) {
        return const LineProbeResult.bad('返回网页，不是视频');
      }
      if (ct.contains('json')) {
        return const LineProbeResult.bad('返回接口数据，不是视频');
      }

      final isHls = ct.contains('mpegurl') || r.text.contains('#EXTM3U');
      if (!isHls) {
        // 直出 mp4 / flv：拿到 2xx 且不是上面那些伪装，就算可播
        sw.stop();
        return LineProbeResult.good(sw.elapsedMilliseconds, _kindOf(ct));
      }

      // ---- 是播放清单，往下走一层 ----
      final uri = _firstUri(r.text);
      if (uri == null) {
        return const LineProbeResult.bad('清单里没有可用分片');
      }
      final isMaster = r.text.contains('#EXT-X-STREAM-INF');
      cur = _abs(cur, uri);

      if (!isMaster) {
        // 这一层给的就是分片地址，真的取一次
        final s = await _fetch(cur, t, maxBytes: 2048);
        if (s.status == 0) return LineProbeResult.bad('分片${s.note}');
        if (s.status >= 400) return LineProbeResult.bad('分片 HTTP ${s.status}');
        if (s.ctype.startsWith('image/')) {
          return const LineProbeResult.bad('分片返回图片');
        }
        sw.stop();
        return LineProbeResult.good(sw.elapsedMilliseconds, 'm3u8');
      }
      // 主清单：cur 已换成第一个变体，循环再来一次
    }
    return const LineProbeResult.bad('清单层级异常');
  }

  static String _kindOf(String ct) {
    if (ct.contains('mp4')) return 'mp4';
    if (ct.contains('flv')) return 'flv';
    if (ct.contains('mpeg')) return 'mpg';
    if (ct.contains('octet-stream')) return 'media';
    return ct.isEmpty ? 'media' : ct;
  }

  static String? _firstUri(String text) {
    for (final raw in const LineSplitter().convert(text)) {
      final l = raw.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      return l;
    }
    return null;
  }

  static String _abs(String base, String ref) {
    try {
      return Uri.parse(base).resolve(ref).toString();
    } catch (_) {
      return ref;
    }
  }

  static String _short(Object e) {
    var s = e.toString();
    // ApiException.toString 带类名前缀，剥掉后才是给人看的那句
    final i = s.indexOf(': ');
    if (s.startsWith('ApiException') && i > 0) s = s.substring(i + 2);
    return s.length > 40 ? '${s.substring(0, 40)}…' : s;
  }

  static Future<_Resp> _fetch(String url, Duration timeout,
      {int maxBytes = 16384}) async {
    Uri uri;
    try {
      uri = Uri.parse(url);
    } catch (_) {
      return const _Resp(0, '', '', '地址格式错误');
    }
    if (!uri.isScheme('http') && !uri.isScheme('https')) {
      return const _Resp(0, '', '', '地址不是 http');
    }

    HttpClientRequest req;
    try {
      req = await _http.getUrl(uri).timeout(timeout);
    } on TimeoutException {
      return const _Resp(0, '', '', '连接超时');
    } on SocketException catch (e) {
      return _Resp(0, '', '', _socketNote(e));
    } catch (e) {
      return _Resp(0, '', '', _short(e));
    }

    req.headers.set(HttpHeaders.userAgentHeader, ua);
    req.headers.set(HttpHeaders.acceptHeader, '*/*');
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-$maxBytes');
    // **不要在这里加 Referer**。见文件头注释：字节 CDN 见了片站 Referer
    // 直接 403，而播放器本身也不发。
    req.followRedirects = true;
    req.headers.removeAll(HttpHeaders.refererHeader);

    try {
      final resp = await req.close().timeout(timeout);
      final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      final buf = BytesBuilder(copy: false);
      try {
        await for (final chunk in resp.timeout(timeout)) {
          buf.add(chunk);
          if (buf.length >= maxBytes) break;
        }
      } on TimeoutException {
        // 头已经回来了，只是体没读完：对「是不是图片/清单」的判断
        // 来说已读到的部分足够，不算失败。
      } catch (_) {}
      return _Resp(
        resp.statusCode,
        ct,
        utf8.decode(buf.takeBytes(), allowMalformed: true),
        '',
      );
    } on TimeoutException {
      return const _Resp(0, '', '', '读取超时');
    } on SocketException catch (e) {
      return _Resp(0, '', '', _socketNote(e));
    } catch (e) {
      return _Resp(0, '', '', _short(e));
    }
  }

  static String _socketNote(SocketException e) {
    final msg = e.osError?.message ?? e.message;
    if (msg.contains('Failed host lookup')) return '域名不解析';
    if (msg.contains('Connection refused')) return '连接被拒绝';
    if (msg.contains('reset')) return '连接被重置';
    return '连接失败';
  }
}

class _Resp {
  const _Resp(this.status, this.ctype, this.text, this.note);
  final int status;
  final String ctype;
  final String text;
  final String note;
}
