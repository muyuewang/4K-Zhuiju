/// 4K追剧 API 客户端
///
/// 已验证可用的端点（全部实测 HTTP 200）：
///   /api/proto/v5/drama/search     searchKeys(原文)/typeId1 + page/pagesize  → 列表
///   /api/proto/v5/drama/category   typeId1 + page/pagesize                  → 列表
///   /api/proto/v5/drama/popular    vodIds + page/pagesize                   → 列表
///   /api/proto/v5/drama/recommend  id + page/pagesize                       → 列表
///   /api/proto/v5/drama/getDetail  id                                       → 详情
///   /api/proto/v5/videoUsableUrl   vodPlayFrom + playUrl(URL编码)            → 播放地址
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'models.dart';
import 'protocol.dart';
import 'user_facing_error.dart';

class ApiException implements Exception {
  final int code;
  final String msg;
  ApiException(this.code, this.msg);
  @override
  String toString() => 'ApiException($code, $msg)';
}

class ZhuijuApi {
  ZhuijuApi._();
  static final ZhuijuApi instance = ZhuijuApi._();

  /// 橘汁接口根地址，编译进包里。
  ///
  /// 曾经是可远端下发的（`RemoteEndpoints` + `config/endpoints.json`），
  /// 2026-11-19 已全量下线：那份配置下发的 `juziapp.hzhcbkj.cn` 早已 502，
  /// 而下发机制本身也没解决过问题——域名换过一次，靠的还是发版。
  /// 现在这里就是唯一来源，换域名改这一行重新打包。
  ///
  /// 当前值 `vip1.hzhcbkj.cn` 于 2026-12-23 实测 HTTP 200（38 字节 = 域名对、
  /// 只缺签名头），由站点远端配置 `az4.txt` 下发。
  static const String defaultHost = 'https://vip1.hzhcbkj.cn';

  /// 兼容旧引用（测试与部分页面按 `host` 取默认值）。
  /// 新增代码请用 [defaultHost] 表达「内置默认」这个语义。
  static const String host = defaultHost;

  /// 当前实际使用的接口根地址。测试靠它改指向本地 server。
  static String baseUrl = defaultHost;

  /// 整条重试链的总期限。
  ///
  /// 抽成可写字段只为一件事：让 `test/api_cancel_on_timeout_test.dart`
  /// 能把 18 秒压到几百毫秒，否则一条用例要跑一分钟。生产路径不写它，
  /// 行为与原先的 `const Duration(seconds: 18)` 完全一致。
  static Duration retryDeadline = const Duration(seconds: 18);

  /// 固定设备指纹（与原 App 抓包一致，避免风控）
  static const String deviceId = '3342CF6E5B34747029419DBA6B159A35';
  static const String androidId = 'f00b0e69983f85a9';
  static const String vApp = '3070';

  late final Dio _dio = Dio(BaseOptions(
    // 收紧原因见 [_post] 的 deadline 注释：单请求最坏耗时会被重试放大，
    // 12s+25s 叠 3 次能拖到 111s，期间连接全被占着。
    connectTimeout: const Duration(seconds: 8),
    receiveTimeout: const Duration(seconds: 15),
    responseType: ResponseType.bytes,
    validateStatus: (_) => true,
  ));

  // ---------------- publicParams 构造 ----------------
  String _buildPublicParams() {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final r16 = randomToken(16);

    final map = <String, dynamic>{
      'country': 'CN',
      'vName': '3.0.7.0',
      'cpuId': 'Qualcomm%20Technologies%2C%20Inc%20MSM8998',
      'young': 0,
      'facturer': 'samsung',
      'pkg': 'com.asjdhjhd.mgd.p3',
      'uuid': deviceId,
      'resolution': '720x1280',
      'mac': '00%3Adb%3A1e%3A1b%3Aa8%3Ae8',
      'abid': '4365',
      'model': 'SM-N9700',
      'plat': 'android',
      'udid': deviceId,
      'dpi': '320',
      'net': '1',
      'lang': 'zh',
      'brand': 'samsung',
      'density': '2.0',
      'appName': '%E6%A9%98%E6%B1%81',
      'cpu': 'x86_64',
      'chid': '10000',
      'carrier': '%E7%A7%BB%E5%8A%A8',
      'v': '1',
      'tenantId': '',
      '_vOsCode': '28',
      'vOs': '9',
      'vApp': vApp,
      'device': '0',
      'androidID': androidId,
      // 签名三元组
      'timestamp': ts,
      'random_str': r16,
      'sig': rsaEncryptB64('$ts$r16$vApp'),
    };

    final sigA = aesEcbB64(kSafeSecret, '$ts$r16');
    map['sig2'] = sigA.substring(0, 8);
    map['sig3'] = sigA.substring(8);

    return jsonEncode(map);
  }

  // ---------------- 请求体构造 ----------------
  Uint8List _buildBody(Map<String, String> params) {
    final kv = params.entries.map((e) => '${e.key}=${e.value}').join('&');
    final ts = DateTime.now().millisecondsSinceEpoch;
    final r8 = randomToken(8);
    final fake20 = randomToken(20);

    final b64 = aesEcbB64(kSafeCode, '$kv$ts');
    final merged = '$r8$b64';
    final enc1 = merged.substring(0, 20);
    final enc2 = merged.substring(20);

    final w = PbWriter()
      ..str(1, enc1)
      ..str(2, enc2)
      ..str(3, fake20)
      ..i64(4, ts)
      ..str(5, r8);
    return w.takeBytes();
  }

  // ---------------- 通用 POST ----------------
  /// 带重试的 POST。
  ///
  /// 这个接口跑在移动网络下，一次瞬时丢包就会让整页变成错误页，
  /// 用户只能手动点重试。这里对「网络类异常」自动重试 2 次（共 3 次尝试），
  /// 业务错误（code != 200）不重试——那是服务端明确拒绝，重试没意义。
  Future<Uint8List> _post(String path, Map<String, String> params) async {
    const maxAttempt = 3;

    final deadline = DateTime.now().add(retryDeadline);
    Object? lastErr;

    for (var attempt = 0; attempt < maxAttempt; attempt++) {
      if (attempt > 0) {
        if (DateTime.now().isAfter(deadline)) break;
        // 0.4s → 1.2s，短退避即可；用户还在等页面出来
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt * 3));
      }

      // 每次尝试都用一个**独立的** CancelToken。
      //
      // 不能全程共用一个：一旦某次尝试被 cancel，同一个 token 上后续的
      // 请求会被 dio 立刻拒掉，重试就彻底失效了。
      final token = CancelToken();
      try {
        final remain = deadline.difference(DateTime.now());
        if (remain <= Duration.zero) break;
        return await _postOnce(path, params, token).timeout(remain);
      } on ApiException {
        rethrow; // 业务错误，重试无用
      } catch (e) {
        // ★ 本轮修复的核心 ★
        //
        // `.timeout()` 只让**这里**不再等，底层的 Dio 请求和它的 socket
        // 仍然活着。原来没有 cancel，于是每次「界面已经报错」之后，
        // 进程里都还挂着一条真实连接：连接已建立就继续憋着等响应
        // （receiveTimeout 级别的），还在握手就继续握。用户反复下拉
        // 刷新 → 僵尸连接越攒越多 → 本地端口和 NAT 会话表被占满 →
        // 新的 SYN 发不出去也没人回 → connect() 卡满 8 秒 → 界面上
        // 就是「连接超时，请检查网络」。杀掉 App 会把所有 socket 一次
        // 性还给系统，所以「重开就秒出」。
        //
        // 这里无条件 cancel：无论这次尝试是超时、SocketException 还是
        // 其它异常，那条连接都已经没有继续存在的理由了。
        if (!token.isCancelled) {
          token.cancel('attempt ${attempt + 1} aborted: $e');
        }
        lastErr = e;
        if (!_isRetryable(e)) rethrow;
        debugPrint('[API] $path attempt ${attempt + 1}/$maxAttempt failed: $e');
      }
    }
    throw lastErr ??
        TimeoutException('接口重试超时', retryDeadline);
  }

  /// 只有连接层问题值得重试；超时/断开/无网络都算
  bool _isRetryable(Object e) {
    if (e is SocketException) return true;
    if (e is TimeoutException) return true;
    if (e is DioException) {
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.connectionError:
        case DioExceptionType.unknown:
          return true;
        default:
          return false;
      }
    }
    return false;
  }

  Future<Uint8List> _postOnce(
      String path, Map<String, String> params, CancelToken token) async {
    final body = _buildBody(params);
    final resp = await _dio.post<List<int>>(
      '$baseUrl$path',
      data: body,
      cancelToken: token,
      options: Options(
        headers: {
          'Content-Type': 'application/x-protobuf',
          'Accept': 'application/x-protobuf',
          'User-Agent': 'okhttp/3.12.1',
          'publicParams': _buildPublicParams(),
        },
      ),
    );

    final raw = resp.data;
    if (raw == null) {
      throw ApiException(resp.statusCode ?? -1, '空响应 HTTP ${resp.statusCode}');
    }
    final bytes = Uint8List.fromList(raw);
    if (bytes.isEmpty) {
      throw ApiException(resp.statusCode ?? -1, 'HTTP ${resp.statusCode} 无内容');
    }

    // 解 ApiResult{code, msg, data}
    final fs = PbReader(bytes).readAll();
    final code = pbInt(fs, 1) ?? -1;
    final msg = pbString(fs, 2) ?? '';
    if (code != 200) {
      throw ApiException(code, msg.isEmpty ? '请求失败($code)' : msg);
    }
    final data = pbBytesAll(fs, 3);
    if (data.isEmpty) return Uint8List(0);
    return data.first;
  }

  // ---------------- 列表类接口 ----------------
  /// 通用分页列表解析：body 里 repeated DramaBean 在 field 1
  Future<List<Drama>> _list(String path, Map<String, String> params) async {
    final body = await _post(path, params);
    if (body.isEmpty) return const [];
    final fs = PbReader(body).readAll();
    final items = <Drama>[];
    for (final seg in pbBytesAll(fs, 1)) {
      try {
        items.add(Drama.fromBytes(seg));
      } catch (_) {
        // 跳过异常条目
      }
    }
    return items;
  }

  /// 搜索（searchKeys 传原始中文，不做 URL 编码——已实测）
  ///
  /// [extra] 用于透传尚未确认的筛选/排序参数。这些参数是对方服务端
  /// 下发的，我们这套接口是否认它们必须实测（见 test/api_probe_test.dart），
  /// 所以先留一个不做校验的入口，避免为每个假设参数都改一次方法签名。
  Future<List<Drama>> search(String keyword,
      {int page = 1, int pageSize = 20, String? typeId1,
      Map<String, String>? extra}) {
    final p = <String, String>{
      'page': '$page',
      'pagesize': '$pageSize',
    };
    if (keyword.isNotEmpty) p['searchKeys'] = keyword;
    if (typeId1 != null && typeId1.isNotEmpty) p['typeId1'] = typeId1;
    if (extra != null) p.addAll(extra);
    return _list('/api/proto/v5/drama/search', p);
  }

  /// 分类列表
  Future<List<Drama>> category(String typeId1,
          {int page = 1, int pageSize = 20}) =>
      _list('/api/proto/v5/drama/category', {
        'typeId1': typeId1,
        'page': '$page',
        'pagesize': '$pageSize',
      });

  /// 热门（需 vodIds，逗号分隔）
  Future<List<Drama>> popular(String vodIds,
          {int page = 1, int pageSize = 20}) =>
      _list('/api/proto/v5/drama/popular', {
        'vodIds': vodIds,
        'page': '$page',
        'pagesize': '$pageSize',
      });

  /// 相关推荐
  Future<List<Drama>> recommend(int id, {int page = 1, int pageSize = 20}) =>
      _list('/api/proto/v5/drama/recommend', {
        'id': '$id',
        'page': '$page',
        'pagesize': '$pageSize',
      });

  // ---------------- 详情 ----------------
  /// [id] 统一用字符串入参：上层只认「数据源给的 id」，不关心它是
  /// protobuf 的 int 还是 kanju 的 `av_` 长串。橘汁这边转回 int。
  Future<DramaDetail> detail(String id) async {
    final n = int.tryParse(id);
    if (n == null) {
      throw ApiException(-1, '无效的剧集 id：$id');
    }
    final body = await _post('/api/proto/v5/drama/getDetail', {'id': '$n'});
    if (body.isEmpty) throw ApiException(200, '详情为空');
    return DramaDetail.fromBytes(body);
  }

  // ---------------- 播放地址 ----------------
  /// 用 DramaVideo 的 source + path 换取真实播放地址
  Future<PlayInfo> playUrl(String source, String path) async {
    final body = await _post('/api/proto/v5/videoUsableUrl', {
      'vodPlayFrom': source,
      'playUrl': Uri.encodeComponent(path),
    });
    if (body.isEmpty) throw ApiException(200, '播放地址为空');
    return PlayInfo.fromBytes(body);
  }

  /// 直接可用的直链判定：path 本身是 http(s) 的 m3u8/mp4
  static bool isDirectUrl(String path) =>
      path.startsWith('http://') || path.startsWith('https://');

}

/// 把 Dio 的异常转成人话
///
/// 界面上的错误提示必须是「用户能据此行动」的一句话。
/// 原来兜底直接返回 `e.toString()`，用户会看到
/// `ClientException with SocketException: Failed host lookup: ...`
/// 这种东西——既看不懂，也不知道下一步该干嘛（重试？换源？检查网络？）。
String friendlyError(Object e) {
  if (e is ApiException) return e.msg;
  // 「消息本身就是人话」的异常优先原样返回。
  //
  // 必须放在 SocketException / DioException 判断**之前**：插件层的
  // 失败原因（「橘汁：请求时间戳过期」「这条线路需要二次解析，但清单
  // 没配 resolveLine」）是脚本作者针对具体场景写的中文，比下面任何一句
  // 通用文案都更有用。之前没有这条分支，它们全被兜底换成「出错了，
  // 请重试」，排查时最值钱的一句话就这么丢了。
  if (e is UserFacingException) {
    final msg = e.message.trim();
    if (msg.isNotEmpty) return msg;
  }
  if (e is SocketException) return '网络不可达，请检查网络或切换线路';
  if (e is TimeoutException) return '请求超时，请重试或切换线路';
  if (e is DioException) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return '连接超时，请检查网络';
      case DioExceptionType.sendTimeout:
        return '发送超时，请重试';
      case DioExceptionType.receiveTimeout:
        return '接收超时，请重试';
      case DioExceptionType.connectionError:
        return '连接失败，服务器可能不可达';
      case DioExceptionType.badResponse:
        final code = e.response?.statusCode ?? 0;
        if (code == 403) return '源站拒绝访问（403）';
        if (code == 404) return '接口不存在（404）';
        if (code >= 500) return '服务器出错（$code），请稍后重试';
        return '请求失败（$code）';
      case DioExceptionType.cancel:
        return '请求已取消';
      case DioExceptionType.badCertificate:
        return '证书校验失败，请检查网络环境';
      case DioExceptionType.transformTimeout:
        return '数据处理超时，请重试';
      case DioExceptionType.unknown:
        // 这一档最常见的两种：服务端直接掐连接（RemoteDisconnected /
        // `connection closed by peer`）和底层 TLS 错误，Dio 都归进 unknown，
        // 界面上只剩一句什么都没说的「网络异常」。
        // 2026-12-09 排查一格剧播不了时就卡在这里 —— 日志里没有任何线索。
        // 原始原因打出来，用户反馈时「诊断日志」里就能直接看到。
        debugPrint('[API] Dio unknown: type=${e.type} '
            'error=${e.error} msg=${e.message}');
        return '网络异常，请重试';
    }
  }
  // 兜底：具体异常写日志（开发时能看到完整堆栈），界面上只给人话。
  // 把 toString() 直接甩给用户等于没提示，还暴露内部实现细节。
  debugPrint('[API] 未归类异常: $e');
  return '出错了，请重试';
}