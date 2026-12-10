# 源与线路（明细）—— 4K追剧

主索引见 `MEMORY.md`。本文只放各源协议细节、探活口径、停用记录。

## 看剧源（kanju）

- 取址是**两阶段**：`resolve/{episodeToken}` 出 33 条 `line_options`，官方线
  （10 条）的 `url` 是 `resolve://<票据>`，需再 POST `resolve-line` 换真实地址。
  别按 `http` 前缀过滤线路 —— 官方线可播率 100%，普通线只有 39%。
- **分类接口支持 `year`**（全项目唯一）：`/v1/browse/catalog?...&year=2026`
  实测 20/20 落在当年。清单开 `listYearFilter` + query 写 `"year": "{year}"`，
  值是宿主运行时取设备系统时间，**不写进配置**。其余源（4K路线/金鹰/云影）
  对 `year` 静默忽略（返回逐字节相同），别统一加。
- 还可以用 `genre=剧情`（生效）；`sort`/`region`/`years` 无效（静默忽略）。
- 探测脚本 `code/tools/probe_year_filter.py`；改字段或参数前先跑它，别靠猜。
- 当年条数不足 12（一页 20 的 60%）会往去年、前年补，**只补第 1 页**，
  翻页只看当年 —— 见 `lib/core/source/new_year_first.dart` 的
  `loadRecentYearTiers()`。阈值 `kYearBackfillBelow` 可调，别写死年份。
- 签名：`HMAC-SHA256(METHOD\npath?query\nts\nnonce, KJ_KEY)`，
  **path?query 必须用编码后实际发出的那串**（先手工 urlencode 再签，
  交完整 URL 给 requests 且 params=None）；换票结果在 `line.url` 不是顶层 `url`。
- 站方脏数据：官方换票可返回字节 CDN 的 `xxx.jpg~tplv-xxxx-image.image`，
  响应里 `url_kind` 仍写 `mp4`。判据 = 路径扩展名（.jpg/.png/.webp…）+ 含
  `-image.image`；不做 HEAD 预检。已三层拦截（脚本 + 宿主 resolve + 播放器自动换线）。

## 看剧源（zhuiju 橘汁）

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

## 4K路线（fuying4k，平台页解析源）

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
- 探针文件名时间戳要到秒，只到分钟会让两次跑互相覆盖。
- 探针只测 `enabled: true` 的源 —— 停用的源不会再浪费每轮几分钟。

## 停用源的规矩（2026-12-09 首轮清退）

- 判定「不可用」必须先分**是源死了还是探针不行**。2026-12-09 就误杀过三个：
  `xigua`（XML 的 `<dd flag>` 我的探针没解析出来，其实可播）、
  `juzong`（403 是 Cookie 挑战，宿主 `cookieJar` 重试一次就 200）、
  `yuny`（单次 500 是抖动，同参数重试即 200）。**误杀比漏杀贵得多**，别信单次结果。
- 关源要写 `enabled: false` + `disabledAt` + `disabledReason`（写清实测出来的
  具体现象：DNS 污染 / 403 Just a moment / m3u8 502 / 播放 CDN 不解析……），
  `test/plugin_index_validation_test.dart` 会守这两个字段。
- 2026-12-09 停用 7 个（当前 31 个源里 24 启用）：`bofeng` `liangzi` `dytt`
  （DNS 污染到 Facebook/Google IP）、`maoyan`（全部集数的播放地址都在
  `play.maoyanplay.top`，该域名已不解析）、`jszyapi`（Cloudflare 人机挑战）、
  `qdys2`（采集接口全 404）、`pianku`（搜索要滑块验证，线路全是平台网页）。
- `zuida` 不是坏源而是**搜索是假的**：`wd`/`search` 参数全被忽略，恒回最新 20 条，
  已标 `searchUnsupported: true`，只用于分类浏览。这类「假搜索」源必须标记，
  否则会以「搜什么都算命中」污染聚合结果。
- 判断域名死没死别看根路径：`qdys2` 主页 200 但 `/api.php/provide/vod` 全 404，
  `kuyingju.cc` 当年也是这个形态（根 302、接口 404）。**要打接口，不要打首页。**

## 线路探活与自动换线

- `lib/core/line_probe.dart`：详情页对前 12 条线路并发（4 路）实测，结果贴到
  胶囊上（`132ms` / `不可用`）、按耗时排序，默认源被实测判死时自动挪到第一条可播。
  **用户手动点过线路后不再重排**（手指底下的位置跳动会点错）。
- 判定口径与 Python 探针一致：取址 → Range 首字节 → m3u8 再钻一层
  （主清单 → 变体 → 第一个分片）。**绝不发 Referer**、206 算成功、`image/*` 判死。
  `test/line_probe_test.dart` 有一条断言专门盯 `sawReferer == false`。
- 预算：单条 12s、详情页总 18s、最多 12 条（12s × 3 波 > 14s 会出现
  「第一波吃光预算、后面 8 条一条没测」）。官方线每条要过一次 resolve-line，
  探全量既慢又费配额。
- `LineProbeCache`（剧 id + 线路名，TTL 5min）是静态的，播放器换源面板直接读它，
  所以两处标记一致；详情页↔播放页来回跳不重测。软结论（unknown）TTL 只有 40s。
- `player_page._autoSwitchLine()`：点播起播失败自动跳下一条，**最多 3 条 / 25 秒**。
  不设上限的话断网时会无限重试。另有 `_onRuntimeError` 处理「播到一半挂掉」
  （`video_player` 只置 `value.hasError`，不抛异常，原来画面静止什么都不提示）。
- 直播的自动换线走另一套（`_lineIdx`，同一个源内多条地址轮转），别合并。

### 误报比漏报贵（2026-12-10 用户报「误报得厉害」）

用户截图：4K路线的「B站」线标着**不可用**、「实测全部不可播」，点进去**几秒就播**。
根因两条，都在客户端探针，不在源：

1. **DASH 清单被当成网页**。4K路线 `bilibili` 线回的是 `xxx.mpd`，
   2xx + `application/octet-stream`，正文 `<?xml …><MPD xmlns="urn:mpeg:dash:…"`。
   旧判据 `text.trimLeft().startsWith('<')` →「返回网页，不是视频」直接判死。
   **播放器（libmpv / ExoPlayer）对 DASH 是一等公民支持**，所以实际能播。
   `_isDash` 三条判据取并集（响应头含 dash / 正文含 `<MPD` / 正文 `<?xml`
   且 URL 以 `.mpd` 结尾），HTML 只认 `<!doctype|<html|<head|<body`。
2. **一次性抖动被钉成死线**。403 常常是 4 路并发探测打出来的限流；5xx、超时、
   连接重置是 CDN 抖动。现在抖动类**自动重试一次**（450ms 后），仍不行就记「未测出」。

由此引入第三态：`LineHealth { ok, dead, unknown }`。
**只有拿得准的失败才许说「不可用」**：404/410、`image/*`、返回网页、返回接口数据、
清单里没有分片。其余一律 `unknown` —— 不贴标签、不压暗、不触发自动换线，
排序上与「未测」同档（`orderByProbe` tier 1）。

- 诊断脚本：`code/tools/diag_fuying4k_probe.js "<剧名>" [--url-only]`、
  `diag_zhuiju_probe.js "<剧名>"`、`diag_kanju_episode.py "<剧名>" [--ep 12-08] [--deep]`。
  都复刻 App 的探针口径，逐条打印 status/ct/耗时/首段字节，
  是判「源坏了还是探针坏了」的第一手证据。

## 面板锁序（v1.11.26）

- `orderByLocked(locked, names)` 冻结「屏幕上已排好的顺序」：消失的摘掉、新增的
  追加末尾，绝不插进中间。改线路面板顺序前先看这条。
- 选中态**不能加粗**（w400 固定）、`129ms`/`不可用` 要有固定宽度槽
  （手机 38 / TV 50），否则 `Wrap` 重新折行，整排抖动。
