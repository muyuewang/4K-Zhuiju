# 项目长期记忆 —— 4K追剧（vivos7）

仓库根 `C:\Users\fengxin\WorkBuddy\vivos7`，Flutter 工程在 `code/flutter_app`，
GitHub 仓库 `muyuewang/4K-Zhuiju`。

## 索引

| 文档 | 内容 |
| --- | --- |
| `.workbuddy/memory/PACKAGING.md` | 打包与发版步骤（APK + Windows），含全部踩坑与失败速查表 |
| `.workbuddy/memory/SOURCES.md` | 各源协议细节（kanju / 橘汁 / 4K路线）、探活口径、停用记录 |
| `.workbuddy/memory/APP-INTERNALS.md` | 插件网络层、界面层、日志、集名、失效记录 |
| `.workbuddy/memory/YYYY-MM-DD.md` | 每日工作日志（append-only） |

## 最容易重复踩的五条

1. **Windows 一律不用 `flutter build windows`**（本机安全策略把 `reg.exe` 列黑名单，
   `flutter doctor` 的 VS 检测直接崩）。走 CMake 三步法，见 `PACKAGING.md`。
2. **构建前清掉大小写两套代理变量**（`HTTPS_PROXY` + `https_proxy` 并存会让 MSBuild
   抛 `ArgumentException`），用 `env -u` 包裹。
3. **判断产物是否更新只看 md5 + 搜字符串标识**，不看体积、不看 `zhuiju.exe` 时间戳；
   中文串在 AOT 里是 UTF-16LE。
4. **插件配置联网拉取，不在安装包里** —— 改源不用发版，别去找 `flutter_assets/kanju.js`。
5. **只有拿得准的失败才许标「不可用」**，抖动一律「未测出」，见 `SOURCES.md`。

## 构建补充

- CMake 三步法的前提是 `code/flutter_app/build/windows/x64/CMakeCache.txt` 存在；
  `build/` 被删后此路不通，只能先放行 `reg.exe` 重建缓存。
- `data/app.so` 不能依赖 `flutter_assemble` 目标（会被判「已是最新」跳过），
  必须直调 `flutter_tools/bin/tool_backend.dart`。
- 安装产物不用 `cmake --install`（不解析生成器表达式而报错），手工 `cp`。

## 发版

- 版本号一律从 `pubspec.yaml` 读，脚本里不硬编码。
- `make_release.py` 会**先删同 tag 的旧 Release 再新建**；只补单个资产用
  `code/tools/upload_asset.py`，只改正文用 `PATCH /releases/{id}`。
- **测试跑着时别改 `pubspec.yaml`/`version.dart`**：`version_sync_test` 会因编译期
  常量折叠假红。

## 环境速查

| 项 | 值 |
| --- | --- |
| Flutter SDK | `C:\flutter_sdk` |
| CMake | `C:\Program Files\CMake\bin\cmake.exe`（不在 PATH） |
| VS 2022 | `C:\Program Files\Microsoft Visual Studio\2022\Community`，生成器 `Visual Studio 17 2022` / x64 |
| 雷电模拟器 adb | `D:\leidian\LDPlayer9\adb.exe`，目标 `127.0.0.1:5555` |
| adb 路径坑 | Git Bash 会把 `/data/local/tmp` 转成 Windows 路径 → `export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'` |
