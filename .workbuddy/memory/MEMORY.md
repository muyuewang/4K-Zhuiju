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

## 环境速查

| 项 | 值 |
| --- | --- |
| Flutter SDK | `C:\flutter_sdk` |
| CMake | `C:\Program Files\CMake\bin\cmake.exe`（不在 PATH） |
| VS 2022 | `C:\Program Files\Microsoft Visual Studio\2022\Community`，生成器 `Visual Studio 17 2022` / x64 |
| 雷电模拟器 adb | `D:\leidian\LDPlayer9\adb.exe`，目标 `127.0.0.1:5555` |
| adb 常见坑 | Git Bash 会把 `/data/local/tmp` 转成 Windows 路径 → `export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'` |