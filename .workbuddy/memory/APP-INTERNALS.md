# 应用内层（明细）—— 4K追剧

主索引见 `MEMORY.md`。源/线路细节见 `SOURCES.md`。打包见 `PACKAGING.md`。

## 项目结构要点

- **插件配置不在 APK/zip 里**。`config/plugins/*.js` 与 `index.json` 由
  `plugin_loader.dart` 从 GitHub raw 镜像联网拉取（`kPluginConfigDir = 'config/plugins'`），
  缓存到 SharedPreferences。所以 `flutter_assets` 里没有 `kanju.js` 是正常的。
- 直播频道清单 `assets/live_channels.json` 是**打进去**的（`pubspec.yaml` 的 `assets:`
  唯一声明项），由 `code/tools/probe_live.py` 全量探活后生成，当前 2676 条。
- `Registry` 不内置任何源，所有源都来自 `config/plugins/*.js`。
- 源清单当前：31 个，24 启用 / 7 停用（明细见 `SOURCES.md`）。

## 插件网络层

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

## 验证新代码是否真进包

- Dart AOT 会裁掉未被 `is` 检查引用的标识符，**不能靠 grep 字段名判断**。
  要搜字符串字面量（中文串是 UTF-16LE，用 Python 按 `utf-16-le` 搜），
  或直接搜类名（如 `plugin_cookie_jar`）。
- **产物体积相同不代表没更新**：v1.11.15 与 v1.11.16 的 APK 字节数完全相同
  （AOT 段对齐所致），但 md5 与关键标识均不同。必须比 md5 / 搜标识，不能看体积。
- 插件脚本里的中文文案（如「加密专线」）在二进制里**搜不到是正常的** ——
  `config/plugins/*.js` 运行时联网拉取，不编译进包。

## 界面层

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

## 日志

- `lib/core/app_log.dart`：环形 2000 条 / 2s 落盘 / 2MB 滚动，
  用 `debugPrint = AppLog._handlePrint` 一次性劫持全项目日志，零改造。
- 诊断页 `lib/pages/log_page.dart`，入口在「我的」页。
- 排查用户端问题第一步：让对方进「诊断日志」→ 复制全部，比猜快得多。

## 集名（`DramaVideo.epLabel`）

- 优先级：`titleOld`（title 只是序号时）> 非序号 `title` > `第N集`。
  旧实现 `episode > 0 ? '第N集' : title` **无条件丢弃接口给的名字**，是综艺/
  直播认不出来的第二个根因。带后缀的「第1期上」不算序号，要保留。
- 判据函数 `_isOrdinalLabel`：空串 / 纯数字 / `第N集|期|话|回`。
- 跨源换集、历史记录、断点续播都靠这个标签对齐，改它要跑
  `test/ep_label_test.dart` + `test/source_picker_test.dart`。
- 真名普遍 ≥6 字，4 列网格会被截成一样的前缀。长名时详情页网格比例
  2.1→1.55、播放器选集 1.75→1.35，字号降一档、允许两行。

## 失效记录与换源（v1.11.26）

- `isSourceGone(sourceId)`（`lib/core/source/registry.dart`）判源是否已停用；
  空 sourceId 不标失效。
- `switchSearchKeyword()`（`lib/core/models.dart`）剥采集站副标题：
  按 `：:（([【` 切第一刀，不足 2 字退回原名。
- 记录失败要写 `[DETAIL]` 日志（源、id、错因），ErrorView 带 hint + 「换个源打开」。
