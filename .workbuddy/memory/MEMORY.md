# 项目长期记忆 —— 4K追剧（vivos7）

仓库根：`C:\Users\fengxin\WorkBuddy\vivos7`，Flutter 工程在 `code/flutter_app`，
GitHub 仓库 `muyuewang/4K-Zhuiju`。

## 索引导航

| 文档 | 内容 |
| --- | --- |
| `.workbuddy/memory/PACKAGING.md` | **打包与发版步骤（APK + Windows）**，含全部踩坑与失败速查表 |
| `.workbuddy/memory/YYYY-MM-DD.md` | 每日工作日志（append-only） |

## 硬性结论（容易重复踩的）

### 构建

- **Windows 一律不用 `flutter build windows`**。本机安全策略把 `reg.exe` 列入程序黑名单，
  `flutter doctor` 的 VS 检测直接崩溃，构建必失败。改用 CMake 三步法，详见 `PACKAGING.md`。
- CMake 三步法的前提是 `code/flutter_app/build/windows/x64/CMakeCache.txt` 存在。
  `build/` 被删除后此路不通，只能先放行 `reg.exe` 重建缓存。
- 构建前必须清掉重复的大小写代理变量（`HTTPS_PROXY` + `https_proxy` 同时存在会让
  MSBuild 抛 `ArgumentException`）。用 `env -u` 包裹命令。
- `data/app.so` 不能依赖 `flutter_assemble` 目标 —— 它会被误判「已是最新」跳过，
  必须直调 `flutter_tools/bin/tool_backend.dart`。
- 安装产物不用 `cmake --install`（不解析生成器表达式而报错），手工 `cp`。

### 发版

- `make_release.py` 会**先删同 tag 的旧 Release 再新建**。只补单个资产用
  `code/tools/upload_asset.py`，只改正文用 `PATCH /releases/{id}`。
- 版本号一律从 `pubspec.yaml` 读，脚本里不硬编码。

### 项目结构要点

- **插件配置不在 APK/zip 里**。`config/plugins/*.js` 与 `index.json` 由
  `plugin_loader.dart` 从 GitHub raw 镜像联网拉取（`kPluginConfigDir = 'config/plugins'`），
  缓存到 SharedPreferences。所以 `flutter_assets` 里没有 `kanju.js` 是正常的。
- 直播频道清单 `assets/live_channels.json` 是**打进去**的（`pubspec.yaml` 的 `assets:`
  唯一声明项），由 `code/tools/probe_live.py` 全量探活后生成。
- `Registry` 不内置任何源，所有源都来自 `config/plugins/*.js`。

### 插件网络层

- **挑战式验证**（首访 403 + `Set-Cookie`，带 cookie 重发才 200）已支持：清单开
  `"cookieJar": true`，宿主自动吸收并重发一次，**默认关闭**。必须「先吸收再看状态码」
  —— 挑战 cookie 恰恰在 403 那次下发，顺序反了永远拿不到。
- 该开关只能做**清单级**（整源共用一套会话），不能按请求开：cookie 是上一次请求
  下发的，两次请求不同步就跟不上。
- 这不违反「脚本不许碰 Cookie」：脚本注入凭证 ≠ 宿主回送服务端下发的会话值。
  `Host`/`Cookie`/`Authorization` 三层拦截照旧。
- **加源必须同步改** `test/plugin_index_validation_test.dart` 里的源总数断言。
- **宿主 Content-Type 覆盖（已修）**：`PluginFetch.fetch()` 曾只用清单 `bodyType`
  推导的 `req.contentType`，空串时补成表单类型，把签名钩子写在 headers 里的
  `Content-Type` **静默顶掉**。现已改为 headers 优先。凡「接口 200 但返回业务错误码」
  的 protobuf/binary 源，先怀疑这里。服务端对 json/octet-stream 一样放行，
  所以清单加 `bodyType: "json"` 可兼容未升级的旧包。
- **QuickJS 无 `TextDecoder`**，UTF-8 解码必须纯 JS 实现（`zhuiju.js` 的 `hexToText`）。
  走宿主 `b64e`/`b64d` 是 2 次 FFI × 集数，658 条 video 就撞穿 5000 次预算。
- **`maxHostCalls = 5000`**，每次 `PluginRuntime.call` 重置。

### 验证新代码是否真进包

- Dart AOT 会裁掉未被 `is` 检查引用的标识符，**不能靠 grep 字段名判断**。
  要搜字符串字面量，或直接搜类名（如 `plugin_cookie_jar`）。
- **产物体积相同不代表没更新**：v1.11.15 与 v1.11.16 的 APK 字节数完全相同
  （AOT 段对齐所致），但 md5 与关键标识均不同。必须比 md5 / 搜标识，不能看体积。
- 插件脚本里的中文文案（如「加密专线」）在二进制里**搜不到是正常的** ——
  `config/plugins/*.js` 运行时联网拉取，不编译进包。

### 界面层（v1.11.20 起）

- **`Container(color:)` 包 `Row` 会拉出整宽横带**。`Row` 默认 `mainAxisSize.max`，
  在 Stack 的非 positioned 子项里撑满宽度。播放器中央按钮曾经因此一直拖着一条灰框。
  要给按钮垫底就只包按钮本身（`Center` + 圆底 + `BoxShadow`）。
- **Hero tag 必须带页面命名空间**：同一部剧会同时出现在多个 Tab（TabBarView 保活
  相邻页），同路由两个同 tag 的 Hero 会断言失败。用 `posterHeroTag(scope, id)`；
  搜索「全部」是多源混合，tag 还要带 sourceId（不同源 id 会撞号）。
- **Hero 落点必须在目标页第一帧存在**，所以 DetailPage 有 `initialCover` 参数从列表
  透传封面，且 loading 态骨架必须与最终版式同构（差 10px 转场结束整页会跳）。
- 设计 token 在 `lib/core/tokens.dart`（字号/圆角/间距/动效）、`lib/theme.dart`
  （`SemColor` 语义三色、`AppPalette` 主题扩展、`DesktopFadeTransitionsBuilder`）。
- 列表加载态用 `PosterGridSkeleton`，不再用 `Loading()`；卡片首次出现走 `AppearFade`
  （`_appeared` 集合去重，滚回来不重放）。

### 日志

- `lib/core/app_log.dart`：环形 2000 条 / 2s 落盘 / 2MB 滚动，
  用 `debugPrint = AppLog._handlePrint` 一次性劫持全项目日志，零改造。
- 诊断页 `lib/pages/log_page.dart`，入口在「我的」页。
- 排查用户端问题第一步：让对方进「诊断日志」→ 复制全部，比猜快得多。

### 看剧源（kanju）

- 取址是**两阶段**：`resolve/{episodeToken}` 出 33 条 `line_options`，官方线
  （10 条）的 `url` 是 `resolve://<票据>`，需再 POST `resolve-line` 换真实地址。
  别按 `http` 前缀过滤线路 —— 官方线可播率 100%，普通线只有 39%。
- **分类接口支持 `year`**（全项目唯一）：`/v1/browse/catalog?...&year=2026`
  实测 20/20 落在当年。清单开 `listYearFilter` + query 写 `"year": "{year}"`，
  值是宿主运行时取设备系统时间，**不写进配置**。其余源（4K路线/金鹰/云影）
  对 `year` 静默忽略（返回逐字节相同），别统一加。
- 还可以用 `genre=剧情`（生效）；`sort`/`region`/`years` 无效（静默忽略）。
- 探测脚本 `code/tools/probe_year_filter.py`；改字段或参数前先跑它，
  别靠猜。
- 当年条数不足 12（一页 20 的 60%）会往去年、前年补，**只补第 1 页**，
  翻页只看当年 —— 见 `lib/core/source/new_year_first.dart` 的
  `loadRecentYearTiers()`。阈值 `kYearBackfillBelow` 可调，别写死年份。

### 看剧源（zhuiju 橘汁）

- **列表与详情的 protobuf 字段号是两套，不能互通**：name 5→9、actor 12→25、
  remark 13→26、year 14→18。用错的表现极隐蔽 —— 接口正常返回、剧名也对，
  只是地区/年份/主演全空，会一直怀疑接口缺字段。
- 封面地址在 `CoverImage` 容器的**字段 2**（字段 1 为空）。取错的表现是列表
  全部无封面而搜索页正常。列表 `type` 在字段 9，不是 8。
- **API 域名由站点远端配置下发**，不写死在客户端。换域名只改清单 `baseUrl`，不用发版。
- 报错码速判：返回 **38 字节** = 域名对了只缺签名头；`HTTP=000`/超时 = 连不上。
- 改字段号时别重写探测脚本，`code/tools/diag_zhuiju_fields.js` 与
  `diag_zhuiju_detail.js` 直接 dump 全字段；`probe_zhuiju_lines.js` 统计线路可播率。
- **剧集（字段 29）里：字段 2 是序号，字段 3 才是真名**。普通剧集两者常常都是
  「第1集」所以看不出差别，综艺和直播完全不同：`[2]"1" [3]"20261010(第1期上)"`、
  `[2]"1" [3]"CCTV1综合"`。只读字段 2 的表现是「96 集综艺全变第1集…第96集、
  26 个台全变第1集…第26集」。dump 用 `code/tools/diag_zhuiju_video_fields.js <id>`。

### 集名（`DramaVideo.epLabel`）

- 优先级：`titleOld`（title 只是序号时）> 非序号 `title` > `第N集`。
  旧实现 `episode > 0 ? '第N集' : title` **无条件丢弃接口给的名字**，是综艺/
  直播认不出来的第二个根因。带后缀的「第1期上」不算序号，要保留。
- 判据函数 `_isOrdinalLabel`：空串 / 纯数字 / `第N集|期|话|回`。
- 跨源换集、历史记录、断点续播都靠这个标签对齐，改它要跑
  `test/ep_label_test.dart` + `test/source_picker_test.dart`。
- 真名普遍 ≥6 字，4 列网格会被截成一样的前缀。长名时详情页网格比例
  2.1→1.55、播放器选集 1.75→1.35，字号降一档、允许两行。

### 4K路线（fuying4k，平台页解析源）

- **「详情给平台网页」不构成接入障碍**：清单配 `resolve` 即可，宿主会把
  `{url}` 换成 `video.path` 再发一次（`prepareRequest` 用
  `Uri.encodeQueryComponent` 编码，页面地址里的 `?`/`&`/`==` 不会切坏）。
  脚本只需摘 `body.url`。不需要 ticket、不需要会话。
- **`vod_play_from` 的分隔符因站而异**：这个源用**逗号**，通用 MacCMS 用
  `$$$`（play_url 仍是 `$$$`）。拆错的表现是线路名显示成
  `qiyi,bilibili,youku`。写新解析脚本时先看一眼原始字段。
- **`ac=list` 常常不带 `vod_pic`**（此源全空）。要列表有海报就把
  list / search 改成 `ac=detail`，代价是响应变大（20 条 30~300KB）。
- 解析地址带签名+有效期，**不能缓存**；上游边解析边缓存，冷门集首次
  常 404「拿不到 m3u8」，几秒后重试即成功 —— 这类原话要翻成可照做的提示。
- 画质按平台：腾讯/芒果 4K，优酷/爱奇艺 720P，B 站 mpd 480P → 线路排序
  把 bilibili 压最后。mpd 在 Android 可播（`media3-exoplayer-dash` 在依赖里）。
- **域名会整体搬家，而且老域名不报错**：2026-12-07 全站 404，根因是站方把
  `kuyingju.cc` 标成「未开通」——根路径照常 302，只有 `/api/fuyingapi.php`
  404。判据在它自己的发布页 `kuyingju.cn/app.js` 的 `CONFIG.routes`。
  换域名跑 `code/tools/check_fuying4k.py --apply`（探列表+真解析，取最快，
  自动写 baseUrl/fallbacks/Referer 并 +1 version），别再手工试。
- **`baseUrlFallbacks` 救不了这类 404**：`remote_js_source._fetch` 只在
  **网络层失败**（超时/连接重置/DNS）时切域名，4xx/5xx 直接抛，怕把报错接口
  乘以域名数重打。所以「站点主动停用域名」只能改配置，别指望它自动恢复。
- 测试**不要写死域名**（`fuying4k_manifest_resolve_test` 已改成断言
  `manifest.baseUrl`），否则每次换域名测试就红，还得改两处。

## 全源体检（probe_playback_matrix / probe_zhuiju_matrix）

- 入口：`code/tools/probe_playback_matrix.py`（通用源）、`probe_zhuiju_matrix.js`
  （橘汁，vm 跑 zhuiju.js 复用其 sign/parse）、`summarize_probe.py`、
  `render_probe_html.py`。产物在 `dist/probe/`。
- **口径四条**（不照做结论会错）：①「可见线路」按 `dropIndirectLines` 还原，
  网页线在 App 里看不到，不能算失败；②「可播」要求清单 200 且首个分片可取，
  只测清单会漏「转圈不出画面」；③ **206 是正常 Range 响应**，
  返回 `image/jpeg` 要判失败（防盗链常回图片）；④ **Referer 要先裸试再补**。
- **探针自带 Referer 会误杀字节 CDN 线**（2026-12-09 用户当场纠正）：
  看剧 `高清-官方B` 走 `bdxiguavod/onewsvod/toutiaovod`，带
  `Referer: https://kanju.ai/` → 403，不带 → 200 `video/mp4`。
  死因是 `mk_session()` 把清单 `defaultHeaders` 灌进 Session，
  `headers={'Accept':'*/*'}` 盖不掉；要写 `'Referer': None`（显式不发）。
  `probe_media` 已改成「裸试 → 401/403 才补 Referer」，并记 `referer` 字段。
  推论：pages-knaju-ai 的 `/高清\s*[-—]\s*官方/` 黑名单会误杀好线，别抄。
- 2026-12-09 快照：31 源里 10 个两剧都能播，可见线路 129 条可播 80 条，
  其中 62 条来自看剧 + 橘汁，22 个采集站合计只有 18 条。
- 看剧签名：`HMAC-SHA256(METHOD\npath?query\nts\nnonce, KJ_KEY)`，
  **path?query 必须用编码后实际发出的那串**（先手工 urlencode 再签，
  交完整 URL 给 requests 且 params=None）；换票结果在 `line.url` 不是顶层 `url`。
- 探针文件名时间戳要到秒，只到分钟会让两次跑互相覆盖。
- 探针只测 `enabled: true` 的源 —— 停用的源不会再浪费每轮几分钟。

### 停用源的规矩（2026-12-09 首轮清退）

- 判定「不可用」必须先分**是源死了还是探针不行**。2026-12-09 就误杀过三个：
  `xigua`（XML 的 `<dd flag>` 我的探针没解析出来，其实可播）、
  `juzong`（403 是 Cookie 挑战，宿主 `cookieJar` 重试一次就 200）、
  `yuny`（单次 500 是抖动，同参数重试即 200）。**误杀比漏杀贵得多**，别信单次结果。
- 关源要写 `enabled: false` + `disabledAt` + `disabledReason`（写清实测出来的
  具体现象：DNS 污染 / 403 Just a moment / m3u8 502 / 播放 CDN 不解析……），
  `test/plugin_index_validation_test.dart` 会守这两个字段。
- 2026-12-09 停用 9 个：`bofeng` `liangzi` `dytt`（DNS 污染到 Facebook/Google IP）、
  `mdzy`（连接被拒）、`maoyan`（全部集数的播放地址都在 `play.maoyanplay.top`，
  该域名已不解析）、`jszyapi`（Cloudflare 人机挑战）、`qdys2`（采集接口全 404）、
  `uku`（ukm3u8 回 502）、`pianku`（搜索要滑块验证，线路全是平台网页）。
  剩 22 个启用。
- `zuida` 不是坏源而是**搜索是假的**：`wd`/`search` 参数全被忽略，恒回最新 20 条，
  已标 `searchUnsupported: true`，只用于分类浏览。这类「假搜索」源必须标记，
  否则会以「搜什么都算命中」污染聚合结果。
- 判断域名死没死别看根路径：`qdys2` 主页 200 但 `/api.php/provide/vod` 全 404，
  `kuyingju.cc` 当年也是这个形态（根 302、接口 404）。**要打接口，不要打首页。**

## 线路探活与自动换线（v1.11.21）

- `lib/core/line_probe.dart`：详情页对前 12 条线路并发（4 路）实测，结果贴到
  胶囊上（`132ms` / `不可用`）、按耗时排序，默认源被实测判死时自动挪到第一条可播。
  **用户手动点过线路后不再重排**（手指底下的位置跳动会点错）。
- 判定口径与 Python 探针一致：取址 → Range 首字节 → m3u8 再钻一层
  （主清单 → 变体 → 第一个分片）。**绝不发 Referer**、206 算成功、`image/*` 判死。
  `test/line_probe_test.dart` 有一条断言专门盯 `sawReferer == false`。
- 预算 14s / 12 条：官方线每条要过一次 resolve-line，探全量既慢又费配额。
- `LineProbeCache`（剧 id + 线路名，TTL 5min）是静态的，播放器换源面板直接读它，
  所以两处标记一致；详情页↔播放页来回跳不重测。

### 误报比漏报贵（2026-12-10 用户报「误报得厉害」）

用户截图：4K路线的「B站」线标着**不可用**、「实测全部不可播」，点进去**几秒就播**。
根因两条，都在客户端探针，不在源：

1. **DASH 清单被当成网页**。4K路线 `bilibili` 线回的是 `xxx.mpd`，
   2xx + `application/octet-stream`，正文 `<?xml …><MPD xmlns="urn:mpeg:dash:…"`。
   旧判据 `text.trimLeft().startsWith('<')` →「返回网页，不是视频」直接判死。
   **播放器（libmpv / ExoPlayer）对 DASH 是一等公民支持**，所以实际能播。
   现在 `_isDash` 三条判据取并集（响应头含 dash / 正文含 `<MPD` / 正文 `<?xml`
   且 URL 以 `.mpd` 结尾），HTML 只认 `<!doctype|<html|<head|<body`。
2. **一次性抖动被钉成死线**。403 常常是 4 路并发探测打出来的限流；5xx、超时、
   连接重置是 CDN 抖动。现在抖动类**自动重试一次**（450ms 后），仍不行就记「未测出」。

由此引入第三态：`LineHealth { ok, dead, unknown }`。
**只有拿得准的失败才许说「不可用」**：404/410、`image/*`、返回网页、返回接口数据、
清单里没有分片。其余一律 `unknown` —— 不贴标签、不压暗、不触发自动换线，
排序上与「未测」同档（`orderByProbe` tier 1）。软结论缓存 TTL 只有 40s（好/死 5min），
免得一次抖动在面板上留 5 分钟痕。单条预算 9s→12s，详情页总预算 14s→18s
（12s × 3 波 > 14s 会出现「第一波吃光预算、后面 8 条一条没测」）。

- 诊断脚本：`code/tools/diag_fuying4k_probe.js "<剧名>" [--url-only]`、
  `diag_zhuiju_probe.js "<剧名>"`。都复刻 App 的探针口径，逐条打印
  status/ct/耗时/首段字节，是判「源坏了还是探针坏了」的第一手证据。

- `player_page._autoSwitchLine()`：点播起播失败自动跳下一条，**最多 3 条 / 25 秒**。
  不设上限的话断网时会无限重试。另有 `_onRuntimeError` 处理「播到一半挂掉」
  （`video_player` 只置 `value.hasError`，不抛异常，原来画面静止什么都不提示）。
- 直播的自动换线走另一套（`_lineIdx`，同一个源内多条地址轮转），别合并。

## 环境速查

| 项 | 值 |
| --- | --- |
| Flutter SDK | `C:\flutter_sdk` |
| CMake | `C:\Program Files\CMake\bin\cmake.exe`（不在 PATH） |
| VS 2022 | `C:\Program Files\Microsoft Visual Studio\2022\Community`，生成器 `Visual Studio 17 2022` / x64 |
| 雷电模拟器 adb | `D:\leidian\LDPlayer9\adb.exe`，目标 `127.0.0.1:5555` |
| adb 常见坑 | Git Bash 会把 `/data/local/tmp` 转成 Windows 路径 → `export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'` |