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
///
/// ## 三态而不是两态（2026-12-10 用户报「误报得厉害」后改）
///
/// 原来只有「可播 / 不可播」。实测发现误判远比漏判致命：用户看到「不可用」
/// 就直接不点那条线了，而其实点进去几秒就能播。两类典型误杀：
///
///   1. **DASH 清单**：4K路线的 `bilibili` 线给的是 `.mpd`（XML），
///      开头的 `<?xml` 被「以 `<` 开头就当网页」判死。播放器本身支持 DASH。
///   2. **一次性抖动**：超时 / 连接重置 / 5xx / 403 突发限流。源站「边解析
///      边缓存」的冷门集，第一遍 404、几秒后重试就成 —— 探针只试一次。
///
/// 所以现在分三态：可播 / **未测出** / 不可播。「未测出」不贴红标签、不压暗、
/// 不触发自动换线，只参与排序（和未测的一样夹在中间）。只有**拿得准**的
/// 失败（404/410、返回图片、返回网页、返回接口数据、清单里没有分片）
/// 才允许说「不可用」。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';
import 'source/data_source.dart';

/// 探活结论。
///
/// [unknown] 是 2026-12-10 新加的一档：**我们没测出结果，不等于这条线是死的**。
/// 界面对它不贴标签、不压暗，排序上等同「未测」。
enum LineHealth {
  ok,
  dead,

  /// 试过了但没拿到定论（超时 / 连接重置 / 5xx / 403 / 取址失败）。
  /// 见文件头「三态而不是两态」。
  unknown,
}

class LineProbeResult {
  final LineHealth health;

  bool get ok => health == LineHealth.ok;

  /// **拿得准**的失败。界面上才允许画「不可用」、才允许触发自动换线。
  bool get dead => health == LineHealth.dead;

  /// 没测出定论：不贴标签、不换线，下次进页面还会重试。
  bool get unknown => health == LineHealth.unknown;

  /// 首字节耗时（毫秒）。`dead` 时是整条链路走完的耗时，不展示。
  final int ms;

  /// `m3u8` / `dash` / `mp4` / 服务端给的 mime
  final String kind;

  /// 失败原因（给人看的一句话）
  final String note;

  /// 这次失败值不值得再试一遍（超时、连接重置、5xx、403 限流）。
  ///
  /// 由 [_fetch]/[LineProber.probeMedia] 内部使用，不对外展示。
  final bool retryable;

  const LineProbeResult({
    required this.health,
    this.ms = 0,
    this.kind = '',
    this.note = '',
    this.retryable = false,
  });

  /// 可播，耗时 [ms]。
  const LineProbeResult.good(int ms, String kind)
      : this(health: LineHealth.ok, ms: ms, kind: kind);

  /// 拿得准的失败：[note] 会显示在胶囊旁。
  const LineProbeResult.bad(String note)
      : this(health: LineHealth.dead, note: note);

  /// 没测出定论（抖动、超时、说不清）。默认允许再试一次。
  const LineProbeResult.soft(String note, {bool retryable = true})
      : this(health: LineHealth.unknown, note: note, retryable: retryable);

  @override
  String toString() => switch (health) {
        LineHealth.ok => 'ok(${ms}ms,$kind)',
        LineHealth.dead => 'dead($note)',
        LineHealth.unknown => 'unknown($note)',
      };
}

/// 探活结果缓存。
///
/// 详情页 ↔ 播放页来回跳是高频操作，每次都重测一遍既慢又费流量
/// （官方线每条还要消耗一次 resolve-line）。同一个「剧 + 线路」在
/// 5 分钟内复用结论；换一部剧就是新的一批 CDN 地址，必须重测。
class LineProbeCache {
  LineProbeCache._();

  static const Duration ttl = Duration(minutes: 5);

  /// 「未测出」只缓存一会儿：它的结论本身就最不可靠，卡 5 分钟等于让
  /// 一次网络抖动在面板上留 5 分钟的痕。40 秒后重新进来会重测。
  static const Duration softTtl = Duration(seconds: 40);

  static final Map<String, _Entry> _map = {};

  static String keyOf(String dramaId, String line) => '$dramaId|$line';

  static LineProbeResult? get(String key) {
    final e = _map[key];
    if (e == null) return null;
    if (DateTime.now().difference(e.at) > e.ttl) {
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
    _map[key] = _Entry(r, DateTime.now(),
        r.health == LineHealth.unknown ? softTtl : ttl);
  }

  /// 只给测试用
  static void clear() => _map.clear();
}

class _Entry {
  _Entry(this.result, this.at, [this.ttl = LineProbeCache.ttl]);
  final LineProbeResult result;
  final DateTime at;
  final Duration ttl;
}

/// 按探活结论重排线路面板。
///
/// 顺序：可播（首字节耗时升序）→ 未测 / 未测出（保持传入顺序）→ 判死。
///
/// 「未测」刻意夹在中间而不是最前：详情页只探前 N 条，未测的基本都是
/// 排在末尾、用户本来也翻不到的线路。把它们顶到第一屏，等于让用户先看
/// 一堆没有任何信息的胶囊。
///
/// 「未测出」也走这一档：它可能是好线（超时 / 限流），只是我们没测准。
/// 把它和「拿得准的死线」一起沉底，等于用一次网络抖动量罚用户。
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
    if (p == null || p.unknown) return 1;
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

/// 按「用户点选那一刻屏幕上的顺序」输出。
///
/// 为什么需要单独一个函数：**锁顺序不能退回站点原序**。
///
/// 2026-12-10 用户截图报「选中快的线路后，整个线路的排版顺序都会变一下」：
/// 当时 [orderByProbe] 排好的面板（`pylg 129ms` 在最前），用户一点，
/// 逻辑就切到「已交互，别动」分支直接返回 `names` —— 那是**源站原始顺序**，
/// 于是整排线路在点击的同一帧跳回原样，位置全变。用户点的是"最好的那条"，
/// 眼睛却因此丢失了刚才记住的坐标。
///
/// 正确做法是把「看起来的顺序」冻成快照。切集后线路集合会变
/// （看剧每集 17~31 条不等），所以：
///
///   - 快照里的线这一集还有 → 保持快照里的位置；
///   - 这一集新增的（快照里没有）→ 按原序追加到末尾。
///
/// 新增的绝不插进中间：用户眼熟的那一片要保持原样，生面孔放最后
/// 也不会误点。
List<String> orderByLocked(List<String> locked, List<String> names) {
  if (locked.isEmpty) return names;
  final live = names.toSet();
  final out = <String>[];
  for (final n in locked) {
    // remove 返回 true 表示这一集还有这条线；顺带从 live 里摘掉，
    // 剩下的就是需要追加的新线。
    if (live.remove(n)) out.add(n);
  }
  if (live.isEmpty) return out;
  for (final n in names) {
    if (live.contains(n)) out.add(n);
  }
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

  /// 单条线路的总预算。超过就当「未测出」—— 面板上挂一条永远转圈的
  /// 线路比给个超时更糟：用户会一直等它。
  ///
  /// 从 9s 提到 12s 是为了容纳「失败重试一次」：超时 5s + 重试 5s 在这之内。
  static const Duration budget = Duration(seconds: 12);

  static const Duration _resolveTimeout = Duration(seconds: 6);
  static const Duration _mediaTimeout = Duration(seconds: 5);

  /// 重试前的等待。太短没意义（CDN 还在限流），太长会吃掉预算。
  static const Duration _retryDelay = Duration(milliseconds: 450);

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
  /// 永不抛异常：任何失败都折成 [LineProbeResult]，调用方不需要
  /// try/catch（并发池里一个异常就会把整批结果吞掉）。
  static Future<LineProbeResult> probe({
    required DataSource source,
    required DramaVideo video,
  }) async {
    try {
      return await _probeInner(source, video).timeout(budget);
    } on TimeoutException {
      return const LineProbeResult.soft('超时');
    } catch (e) {
      return LineProbeResult.soft(_short(e));
    }
  }

  static Future<LineProbeResult> _probeInner(
      DataSource source, DramaVideo video) async {
    String url;
    try {
      url = await source.resolveUrl(video).timeout(_resolveTimeout);
    } on TimeoutException {
      return const LineProbeResult.soft('取址超时');
    } catch (e) {
      // 取址失败**不能直接判死**。两个实测出来的反例：
      //   - 4K路线「边解析边缓存」：冷门集第一遍回 404「拿不到 m3u8」，
      //     隔几秒重试就成功（2026-11 记录在案）；
      //   - 看剧的官方线换票偶尔回 401 / TCP 10053 重置。
      // 这些只代表「这次没拿到」，不代表这条线不可用。先重试一次。
      try {
        await Future<void>.delayed(_retryDelay);
        url = await source.resolveUrl(video).timeout(_resolveTimeout);
      } catch (_) {
        return LineProbeResult.soft(_short(e));
      }
    }
    if (!url.startsWith('http')) {
      return const LineProbeResult.soft('取到的地址无法播放');
    }
    return probeMedia(url);
  }

  /// 只测地址本身（不含取址），公开是为了让诊断脚本/测试能单独调。
  ///
  /// 抖动类失败（超时、连接重置、5xx、401/403）会**自动重试一次**。
  /// 一次失败就下结论是这次误报的主要来源之一：探针本身 4 路并发，
  /// 一次打 4 条到同一个 CDN 被限流回 403 很常见。
  static Future<LineProbeResult> probeMedia(String url,
      {Duration? timeout}) async {
    final first = await _probeMediaOnce(url, timeout);
    if (!first.retryable) return first;
    await Future<void>.delayed(_retryDelay);
    return _probeMediaOnce(url, timeout);
  }

  static Future<LineProbeResult> _probeMediaOnce(String url,
      [Duration? timeout]) async {
    final sw = Stopwatch()..start();
    final t = timeout ?? _mediaTimeout;
    var cur = url;

    for (var depth = 0; depth < 3; depth++) {
      final r = await _fetch(cur, t);
      if (r.status == 0) return LineProbeResult.soft(r.note);

      final code = r.status;
      if (code == 404 || code == 410) {
        return LineProbeResult.bad('HTTP $code 地址失效');
      }
      if (code == 401 || code == 403) {
        // 可能是防盗链，也可能只是并发探测打出来的限流。拿不准 → 未测出。
        return LineProbeResult.soft('HTTP $code 拒绝访问');
      }
      if (code >= 500) return LineProbeResult.soft('HTTP $code 服务端异常');
      if (code >= 400) return LineProbeResult.bad('HTTP $code');

      final ct = r.ctype;
      if (ct.startsWith('image/')) {
        return const LineProbeResult.bad('返回图片（占位图）');
      }

      // ---- DASH 清单，必须先于「以 < 开头当网页」那条判据 ----
      //
      // 4K路线的 `bilibili` 线回的是 `xxx.mpd`，2xx + XML：
      //   <?xml version="1.0" encoding="UTF-8"?><MPD xmlns="urn:mpeg:dash:…"
      // 原来那句 `text.trimLeft().startsWith('<')` 把它当网页判死，可播放器
      // （libmpv / ExoPlayer）对 DASH 是一等公民支持。2026-12-10 用户报的
      // 「B站标记不可用、点进去几秒就播」就是它。
      if (_isDash(r)) {
        sw.stop();
        return LineProbeResult.good(sw.elapsedMilliseconds, 'dash');
      }

      if (ct.contains('html') || _looksLikeHtml(r.text)) {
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
        if (s.status == 0) return LineProbeResult.soft('分片${s.note}');
        if (s.status >= 500) {
          return LineProbeResult.soft('分片 HTTP ${s.status}');
        }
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

  /// 是不是 DASH 清单（`.mpd`）。
  ///
  /// 三条判据取并集。只看一条都会漏：CDN 常把 `.mpd` 标成
  /// `application/octet-stream`（4K路线就是），而正文可能还没读到 `<MPD`
  /// 就被 Range 截断。
  static bool _isDash(_Resp r) {
    if (r.ctype.contains('dash')) return true;
    if (r.text.contains('<MPD')) return true;
    return r.text.trimLeft().startsWith('<?xml') && r.url.endsWith('.mpd');
  }

  /// 正文是不是 HTML。
  ///
  /// **不能**用「以 `<` 开头」判断：XML（DASH 清单、部分站点的错误页）
  /// 也以 `<` 开头，那样会把能播的 DASH 线一起判死。只认真正的 HTML
  /// 起始标记。
  static bool _looksLikeHtml(String text) {
    final s = text.trimLeft().toLowerCase();
    return s.startsWith('<!doctype') ||
        s.startsWith('<html') ||
        s.startsWith('<head') ||
        s.startsWith('<body');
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
        url,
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
  const _Resp(this.status, this.ctype, this.text, this.note, [this.url = '']);
  final int status;
  final String ctype;
  final String text;
  final String note;

  /// 实际请求的那串地址。判定 DASH 时要看扩展名（CDN 常把 .mpd 标成
  /// application/octet-stream，只看响应头会漏）。
  final String url;
}
