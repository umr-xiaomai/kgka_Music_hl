# macOS 与 Android 业务与逻辑缺陷分阶段修复记录

> 基线分支为 `D/macos-integration`。本记录持续维护各阶段实现、自动验证与设备待验状态。
> 长期有效的架构与平台约束归档至[架构总览](../architecture/overview.md)与[存储与平台能力矩阵](../architecture/storage-and-platforms.md)；本文件仅追踪本次双端审查缺陷的分阶段修复进度、回归测试与验收证据。

## PR #218 设备与构建复验

2026-12-19 使用 Flutter 3.47.2。下表记录本轮实际执行的路径，阶段表中的构建和测试数字保留为历史证据。Android 使用全新 Android 14 ARM64 模拟器，1080 × 2340、440 dpi，应用为 Release 模式。通过登录页切换至本机 HTTP 服务，使用合成账号和五分钟 WAV。未调用真实账号和外部歌单。

| 场景 | 复现和修复 | 实际结果 |
| --- | --- | --- |
| 悬浮歌词 | 首次复测时后台服务已有一个通知动作，通知栏没有解锁入口。设置解锁后窗口仍有 `NOT_TOUCHABLE`。补充通知授权，统一两种解锁行为 | 拒绝通知时在设置页解锁，允许通知时从展开的系统通知解锁。两次都恢复拖动。空队列预览首屏和切回前台均有两行歌词，退出后查不到歌词服务和悬浮窗 |
| 系统媒体操作 | 用 `kgka://play` 点播三首测试曲目中的 A，用系统下一首依次切到 B、C。对 C 先触发外部收藏链接，再点击系统媒体卡片收藏 | 外部链接产生 0 次写入。媒体卡片只提交 1 次，请求携带歌单 ID 42 和 C 的 hash QAC，卡片切到取消收藏。仅验证客户端请求和本地反馈 |
| 本地文件与进程恢复 | 授权前本地库显示权限入口。授权后扫描一份 WAV，关闭 Wi-Fi、蜂窝网络和 API 端口转发，播放后暂停并结束应用进程 | 冷启动恢复同一首曲目、暂停态和 9,464 ms。系统媒体键继续后 AudioTrack 为 started，再暂停为 11,331 ms。模拟器禁用声音输出，未验证听感 |
| Android 系统深链 | 修复前，设置页收到 `kgka://player` 后回到首页。关闭 Flutter 默认深链导航，仅让原生通道分发。用最终 APK 重测 | 冷启动打开了本地播放页，暂停位置保持 2,597 ms。从设置页再次唤起并返回一次，仍在设置页。撤销音频权限时列表隐藏，重新授权后只有一首测试曲目 |
| macOS 原生窗口 | Apple Silicon、macOS 27.2 和 Xcode 27.3。在隔离副本使用独立 Bundle ID 与 Debug 沙盒，执行 [RunnerTests](../../macos/RunnerTests/RunnerTests.swift) | 1 项通过。真实 AppKit 窗口失焦后 IOKit 常亮断言释放，恢复焦点后按页面意图重新持有。关闭常亮时不会恢复 |
| Web | 原版桌面封面缓存的两个 64 位常量导致 dart2js 编译失败。对本机与 Web 分别导入文件缓存实现 | `flutter build web --no-pub --no-wasm-dry-run` 通过。本机 HTTP 服务托管后，Chrome 1100 × 800 显示登录页。原生重复缓存同一张图片只有一个文件，旧算法文件名和文件字节一致 |

[解锁通知](../testing/evidence/pr218-lyrics.jpg) · [媒体卡片](../testing/evidence/pr218-favorite.jpg) · [离线冷启动](../testing/evidence/pr218-player.jpg) · [Web 首屏](../testing/evidence/pr218-web.jpg)

构建检查通过。使用 `bash tool/check.sh --apk --macos` 核对静态分析、791 项 Flutter 测试、macOS 安装摘要、Android 和 macOS 产物。最后仅调整 Android 深链清单，重新执行 `bash tool/check.sh --apk` 通过。macOS 为 arm64 与 x86_64 通用包，Ad-hoc 签名。Android 为 arm64-v8a、5.0.0、versionCode 1，使用调试签名。测试包同版本覆盖安装不能证明发行升级兼容性。

**未发布。** 正式签名和升级、实体设备出声与蓝牙中断、桌面小部件、真实远端歌单、Intel Mac 及其他平台设备仍待验证。若出现错误收藏、旧状态抢播、文件误删或升级丢失数据，停止交付并按[发布与回退](../release/checklist.md)保留现场及恢复数据。

## 五阶段完成后的业务复核

2026-12-19 复核版本通过 `bash tool/check.sh --apk --macos`，静态分析无问题，812 项测试及 macOS 安装摘要检查通过。Android Release APK 50.0 MB（arm64-v8a，debug 签名），macOS Release 96.5 MB（x86_64、arm64，Ad-hoc 签名），两端产物校验通过。下方各阶段的测试数是历史记录。

本节为设备复验前的历史记录。最新验证范围见上方 PR #218 记录。

| 入口 | 复核与处理 |
| --- | --- |
| 下载初始化与关联 | 隔离目录复现启动误删同前缀备份，撤销启动递归清理。模拟平台写入返回 false 时原实现报告成功，现还原原索引、保留文件及重试入口 |
| 系统媒体控制 | 复现 A、B 插入待播 X 后选择 X 却播放 B。系统选曲与发布复用待播插入规则。通知和小部件使用同一已发布歌曲执行收藏 |
| 歌单和会话 | 重复页或提前结束按读取失败处理，保留已有收藏，防止半份结果进入完整缓存或导入去重。批量确认后会话变更时停止执行 |
| Android 媒体库 | 撤权使旧扫描和专辑图请求失效。通道测试覆盖撤权后重授、旧扫描最后返回 |
| Android 悬浮窗 | 独立 Android 14 模拟器使用临时调试入口打开实际预览页。已目视核对首屏两行歌词、后台返回后的预览，退出后系统查不到悬浮窗及歌词服务。未使用个人账号 |
| 测试开销 | 保留音频中断测试 69 项，其中 23 项使用测试时钟。同机单次独立运行耗时从 42.75 秒降到 19.60 秒，非全套耗时。复用静默播放器与无磁盘缓存测试设施，移除源码字符串断言。双端验收一次执行公共检查 |

## 业务回归重整

本轮 `bash tool/test.sh` 运行 14 个场景，耗时 5.48 秒。`bash tool/test.sh rules` 运行 95 项，耗时 3.60 秒。六个专项合并去重与全部 82 个测试文件一致。最终 `bash tool/check.sh` 静态分析无问题，791 项测试和 macOS 安装摘要检查通过，Flutter 测试阶段显示 32 秒，命令总耗时 44.56 秒。以上均为本机单次观测，不作为通过门槛。

阶段三至五的临时文件名只保留在下方历史记录中。日常从[业务场景和分组说明](../testing/acceptance.md)进入，播放、账号、歌单、浏览、设置及下载回归按职责维护。合并相同输入的音质断言和重复的队列操作，保留四端待播、预取、历史和暂停清空检查。

- 用真实导入面板、账号控制器和接口解析替代直接指定新歌单和写入成功的桩。验证搜索中停止不补写，写入中停止等待本首结果。下载测试通过本地 HTTP 分段传输，关闭服务并重建控制器后，核对音频引擎收到的本地文件。
- 在隔离副本同时引入四处错误，默认检查捕获了全部四类。系统队列误用原始下标导致选 X 播 B，切源失败后通知仍显示 A 却提交了 B 的收藏，云盘请求走了 `/song/url`，导入读曲目时传了账号内 ID。正式工作区未引入这些改动。
- 音频中断专项保留 69 项。路由恢复改用测试时钟，避免每次同时构造桌面和移动播放器。该文件同机单次耗时由上轮的 19.60 秒降至 10.10 秒。失联文件场景等待提示、触发退后台并读取磁盘快照，前台自动保存保留独立验证。
- 设备和发布状态见文首。模拟音频引擎、HTTP 响应和平台通道的检查无法证明实际出声、线上账号写入或原生窗口显示。

## 阶段总览与状态

| 阶段 | 主题 | 范围 | 当前状态 | 自动检查 / 构建证据 | 真机待验项 |
| --- | --- | --- | --- | --- | --- |
| 阶段一 | Critical 止损修复 | `S1-1` ~ `S1-4`（全部 4 项 Critical + `cacheKeyFor` 小写统一） | 已完成（自动检查与双端 Release 构建通过） | `bash tool/check.sh --macos`、`bash tool/check.sh --apk`（`flutter analyze` 0 问题、767/767 测试与 `test_install_macos.sh` 通过）；新增 `desktop_lyrics_test.dart`、`download_cache_conflict_test.dart`、`library_batch_delete_test.dart` 回归用例 | Android 桌面小部件收藏与桌面歌词后台、macOS APFS 重叠目录真机复核 |
| 阶段二 | macOS 与 Android 平台核心 Major 修复 | `S2-1` ~ `S2-15`（macOS 7 项 + Android 8 项 + 跨端帧回调 IPC） | 已完成（自动检查与双端 Release 构建通过） | `bash tool/check.sh --macos`（`KA Music.app` 96.4MB，`verify_macos.sh` 通过）+ `bash tool/check.sh --apk`（`app-release.apk` 49.9MB，`verify_apk.sh` 通过；`flutter analyze` 0 问题，767/767 测试通过）；新增/扩展 `desktop_shortcut_focus_test.dart`、`macos_download_library_test.dart`、`player_volume_test.dart`、`desktop_lyrics_test.dart`、`deep_link_test.dart`、`player_interaction_test.dart`、`widget_sync_service_test.dart`、`android_platform_fixes_test.dart` | macOS 原生全屏关闭/中文 IME 组合态/标题栏拖动/Dock 恢复；Android 悬浮窗通知栏解锁/SuperLyric 真实服务/Android 11–12 Scoped Storage 与文件管理器跳转 |
| 阶段三 | 双端共享核心引擎 Major 修复 | `S3-1` ~ `S3-4`（播放状态机、媒体控制、冷启动/VIP/DeepLink、下载云盘/索引/清理） | 已完成（自动检查通过） | `bash tool/check.sh`（`flutter analyze` 0 问题、777/777 测试与 `test_install_macos.sh` 通过）；新增 `test/stage3_core_engine_test.dart` 覆盖 `S3-1`~`S3-4` | 耳机/蓝牙焦点切换、单曲循环长播、私有云盘下载 |
| 阶段四 | 双端共享业务域 Major 修复 | `S4-1` ~ `S4-5`（账号会话、歌单写入、缓存屏障、网易云边界、导入/分页/主题/弹窗/日志） | 已完成（自动检查通过） | `bash tool/check.sh`（`flutter analyze` 0 问题、802/802 测试与 `test_install_macos.sh` 通过）；新增 `test/stage4_business_domain_test.dart`（25 条）覆盖 `S4-1`~`S4-5` | 扫码/手机号切号、大歌单导入与取消、换自定义背景图 |
| 阶段五 | Minor 缺陷清理与收尾 | `S5-1` ~ `S5-5`（全部 5 组 Minor 与死代码/冗余权限清理） | 已完成（自动检查与双端 Release 构建通过） | `bash tool/check.sh --macos`（`KA Music.app` 96.5MB，`verify_macos.sh` 通过）+ `bash tool/check.sh --apk`（`app-release.apk` 49.9MB，`verify_apk.sh` 通过；`flutter analyze` 0 问题、813/813 测试与 `test_install_macos.sh` 通过）；新增 `test/stage5_minor_cleanup_test.dart`（11 条）覆盖 `S5-1`~`S5-5` | 双端完整冒烟验收（macOS 状态栏像素截断/文件面板、Android 悬浮窗多行卡拉 OK 与车载矮屏） |

---

## 阶段一：Critical 止损修复

目标：消除 100% 崩溃、Android 8–15 后台服务违规、大小写不敏感存储误删下载文件，以及歌单批量误删/误删「我喜欢」四项交付阻塞缺陷。

| 编号 | 级别 / 平台 | 缺陷摘要与关键位置 | 修复方案与验收标准 | 状态 |
| --- | --- | --- | --- | --- |
| `S1-1` | Critical · Android | 桌面小部件点收藏向 `MediaBrowserCompat` 传入 `ReceiverRestrictedContext` 必抛 `ReceiverCallNotAllowedException`，且 `goAsync()` 无超时与重复 `finish` 保护（`WidgetFavoriteReceiver.kt`） | 改用 `context.applicationContext`；用 `AtomicBoolean` 封装 `finishOnce()` 幂等断开并 `finish()`；`connect()` 包裹 `try/catch`；主线程加 5s 超时兜底。Kotlin Release 构建通过 | 已完成（Kotlin 编译通过，待真机验） |
| `S1-2` | Critical · Android | 桌面歌词后台全量调 `startService()` 违反 Android 8–15 限制；非显示路径误拉起空跑前台服务；Dart 侧漏捕 `PlatformException`（`MainActivity.kt`、`LyricsOverlayService.kt`、`desktop_lyrics_service.dart`） | 仅 `show` 且有 `SYSTEM_ALERT_WINDOW` 权限时用 `ContextCompat.startForegroundService` 并捕获 `IllegalStateException`/`SecurityException`；进程内状态守卫，未运行时非显示动作不拉起服务，`updateSettings` 直写 `SharedPreferences`；`onStartCommand` 改 `START_NOT_STICKY` 且 `intent == null` `stopSelf()`；Dart 所有方法捕获 `PlatformException` 并补单测 | 已完成（单测 + Kotlin 编译通过，待真机验） |
| `S1-3` | Critical · macOS / Android | `DownloadIndex` / `DownloadService` / `DownloadRecovery` 仅 Windows 折叠大小写且 `fileNameFor`/`cacheKeyFor` 未小写化 `hash`，APFS/Android 外存缓存清理可永久误删下载文件，跨入口取消下载失效（`download_index.dart`、`download_service.dart`、`download_scheduler.dart`、`download_recovery.dart`） | 保持现有 `fileNameFor` 命名兼容，将 `cacheKeyFor` 统一小写 `hash`（兼容旧缓存索引迁移读取，`cancelDownload` 优先用 `entry!.song`）；`DownloadIndex` 与 `download_recovery.dart` 在 macOS/Windows/Android 按大小写折叠匹配；`_activeDownloadPaths` 与 `_writing` 同步按大小写折叠防护；补大小写差异路径保护与跨大小写取消下载回归测试 | 已完成（自动测试通过） |
| `S1-4` | Critical · 双端共享 | `LibraryPage` 批量删歌单按可变索引 `_selectedIndices` 定位，且未拦截删除「我喜欢」，`_deletingPlaylists` 未 `setState`（`library_page.dart`、`auth_controller.dart`） | 选中状态改用 `Set<String>` 存储稳定 `listId ?? id`；多选态禁用排序/新建；确认弹窗展示待删歌单名；`_deletingPlaylists` 纳入 `setState()`；`LibraryPage` 禁止勾选 `isLikedPlaylist` 并在 `AuthController.deleteOrUncollectPlaylist` 强制拦截「我喜欢」；补单测与组件测试 | 已完成（自动测试通过） |

---

## 阶段二：macOS 与 Android 平台核心 Major 修复

目标：修复 macOS 原生窗口/菜单/快捷键/状态栏/本地扫描/音质展示缺陷、Android 悬浮窗/SuperLyric/音效/本地音乐/小部件/DeepLink/Scoped Storage 缺陷，以及双端 60–120Hz 帧回调 IPC 性能问题。

### 2A. macOS 原生与桌面壳层

| 编号 | 级别 / 平台 | 缺陷摘要与关键位置 | 修复方案与验收标准 | 状态 |
| --- | --- | --- | --- | --- |
| `S2-1` | Major · macOS | 原生全屏下 `Cmd+W`/红叉直接 `orderOut(nil)` 产生黑屏幽灵 Space（`MainFlutterWindow.swift`） | 检测 `.fullScreen` 时设 `hideAfterExitingFullScreen` 并先调 `toggleFullScreen(nil)`，在 `windowDidExitFullScreen` 中再 `orderOut(nil)` 与刷新休眠断言；窗口重新唤起时取消该标志 | 已完成（macOS Release 构建通过，待真机验） |
| `S2-2` | Major · macOS | 透明标题栏用 `GestureDetector(onPanStart)` 异步调 `performDrag`，违背 AppKit `.leftMouseDown` 契约（`macos_window_drag_area.dart`、`MacOSPlatformBridge.swift`） | Dart 改用 `Listener(onPointerDown)` 立即触发并由双击窗口时间窗处理双击缩放；原生侧通过本地鼠标事件监听器记录最近 `.leftMouseDown` 并校验左键仍按下后再调 `performDrag(with:)` | 已完成（单测 + macOS Release 构建通过，待真机验） |
| `S2-3` | Major · macOS | 主菜单与状态栏指令绑在 `AppShell`：登出后播控全失灵、恢复期 `Cmd+,`/`Cmd+F` 越权进页、重复触发无限叠栈、就绪前队列无界（`main.dart`、`app_shell.dart`、`MacOSPlatformBridge.swift`） | 菜单监听上移至 `_KaMusicAppState`，播控直接调 `_player`，导航统一走 `isLoggedIn && !isRestoring` 守卫与栈顶去重；原生 `pendingMenuCommands` 去重并设上限 8；补组件测试 | 已完成（自动测试 + macOS Release 构建通过） |
| `S2-4` | Major · macOS | `AppShortcutScope` 劫持输入框 `Cmd+Up/Down` 与中文 IME 组合态 `Esc`（`app_shell.dart`） | 音量快捷键改用 `_NonEditingCallbackAction`；`_EscapeIntent` 在 `EditableText` 处于 IME `composing` 时放行，普通编辑聚焦态先 `unfocus()` 并回落焦点至作用域再二次 `Esc` 退页；补快捷键焦点回归测试 | 已完成（自动测试通过，中文 IME 待真机验） |
| `S2-5` | Major · macOS | 状态栏关闭歌词与 `setAppForeground` 竞态遗留孤儿 `NSStatusItem`；隐藏窗口后 `kgka://search` 不唤起主窗口；有关于面板时 Dock 无法恢复主窗口（`player_controller.dart`、`main.dart`、`AppDelegate.swift`、`MainMenu.xib`） | `_handleDesktopLyricsVisibility` 置 `false` 后补发 `hide()`，`showsInForeground` 跳过 `setAppForeground` 重复 `show` 并加同步序号；`main.dart` 外部搜索与菜单入口调 `showMainWindow()`；`applicationShouldHandleReopen` 校验主窗口可见性；「窗口」菜单增「显示主窗口」 | 已完成（自动测试 + macOS Release 构建通过，待真机验） |
| `S2-6` | Major · macOS | 递归扫描遇失效父目录同名记录跳过有效音频并中止移动恢复；`_mergeDesktopSongs` 未按规范物理路径去重；内嵌封面缓存无上限泄漏且非原子写盘（`download_recovery.dart`、`local_music_controller.dart`） | `download_recovery.dart` 对单条失效 `parent` 单独捕获并跳过而不中止扫描；`_mergeDesktopSongs` 与桌面扫描改用规范物理路径键（macOS/Windows 折叠大小写）；`ka_music_local_covers` 原子临时文件写盘并在完整扫描后清理孤儿文件；补单测 | 已完成（自动测试通过） |
| `S2-7` | Major · macOS | `currentActualQualityLabel` 误传全局偏好 `audioQuality` 致展示矛盾；隐藏的 `adaptiveQualityEnabled` 默认生效（`player_controller.dart`） | `currentActualQualityLabel` 改为传 `_activePlaybackQuality ?? audioQuality`；`_decideQuality()` 对不支持自适应开关的平台跳过隐藏降档；补单测 | 已完成（自动测试通过） |

### 2B. Android 原生、跨端帧回调与平台核心

| 编号 | 级别 / 平台 | 缺陷摘要与关键位置 | 修复方案与验收标准 | 状态 |
| --- | --- | --- | --- | --- |
| `S2-8` | Major · 双端共享（Android / macOS） | `addPersistentFrameCallback` 60–120Hz 每帧推送 `updateKaraokeProgress` 且无 `_disposed` 守卫（macOS 空跑 IPC、Android 每帧 `startService`）；Android 切行不清零锚点、暂停不回写进度（`player_controller.dart`、`desktop_lyrics_service.dart`、`LyricsOverlayService.kt`） | 移除 `addPersistentFrameCallback` 每帧 IPC，改为仅在切行/seek/播放态切换/偏移调整/首次显示时按平台下发锚点（macOS 通过 `supportsKaraokeProgress == false` 跳过）；Android 原生补切行清零与暂停回写当前进度；补单测 | 已完成（单测 + 双端 Release 构建通过，待真机验） |
| `S2-9` | Major · Android | 桌面歌词悬浮窗锁定后加 `FLAG_NOT_TOUCHABLE` 自身无法解锁，且 `LYRICS_SETTINGS_CHANGED` 广播无人监听（`LyricsOverlayService.kt`、`MainActivity.kt`、`player_controller.dart`、`desktop_lyrics_settings_page.dart`） | `MainActivity` 监听 `ACTION_SETTINGS_CHANGED` 广播并回传 `PlayerController` 持久化与刷新设置页；锁定时隐藏悬浮窗按钮并在前台服务通知加「解锁悬浮窗」（`ACTION_UNLOCK`）Action；补组件与通道回调测试 | 已完成（单测 + APK 构建通过，待真机验） |
| `S2-10` | Major · Android | SuperLyric 自愈注册死锁，且暂停/切到无歌词纯音乐漏发 `sendStop()`（`MainActivity.kt`、`player_controller.dart`） | 仅在 `SuperLyricHelper.isPublisherRegistered() == true` 时置 `superLyricRegistered = true`（抽取 `ensureSuperLyricRegistered()`）；`playerStateStream` 暂停、切歌与无歌词曲目主动调用 `_superLyric.sendStop()`；补单测 | 已完成（单测 + APK 构建通过，待真机验） |
| `S2-11` | Major · Android | `smoothPosition` 忽略 `playbackSpeed` 致歌词变速回跳；Android 横屏/车机退回原始 `LyricView` 违背 LYRIC-02 且菜单不一致（`player_controller.dart`、`player_page.dart`） | `smoothPosition` 外推增量乘以 `playbackSpeed`；Android 横屏/车机统一接入 `BlurredLyricView` 与「回到当前歌词」按钮，`_PlayerLyricController.syncPosition` 全平台同步打断浏览，对齐音乐游戏菜单项可见性；补单测与组件测试 | 已完成（自动测试通过） |
| `S2-12` | Major · Android | `MainActivity.onDestroy()` 遗漏释放 `DynamicsProcessing`；均衡器 `Slider` 越界断言崩溃；Android 8/不支持设备音量均衡静默假生效（`MainActivity.kt`、`audio_effects_sheet.dart`、`player_controller.dart`、`settings_page.dart`） | `onDestroy()` 补 `releaseDynamicsProcessing()`；`equalizerConfig()` 未启用时释放临时探测实例；恢复/刷新配置/预设与 `Slider` 统一 clamp 范围；`configureVolumeNormalization` 在 API < 28 早返 `false`（API ≥ 28 无会话时允许延后生效），返回 `false` 时回滚状态并提示；补单测与组件测试 | 已完成（单测 + APK 构建通过，待真机验） |
| `S2-13` | Major · Android | 本地音乐主线程大图 I/O 与 Binder 超限、Android 10+ 废弃封面 URI 失效、`BakedCoverImage` 不支持 `content://`、丢 `albumName`、撤权不清库、权限挂起与 `MANAGE_EXTERNAL_STORAGE` 变更不重扫（`MainActivity.kt`、`local_music_controller.dart`、`artwork.dart`、`baked_cover_image.dart`、`main.dart`） | `local_music` 查询与缩略图迁 `localMusicExecutor` 后台线程，API 29+ 优先 `ContentResolver.loadThumbnail` 压缩输出；`_ContentUriImage` 增 64 项 LRU 缓存/竞态保护/`cacheWidth`/`errorBuilder`；`BakedCoverImage` 增 `_AndroidContentAlbumArtProvider` 支持 `content://`；补 `albumName`；撤权清库；`onDestroy` 回收 `pendingPermissionResult`；前台恢复同步检测 `Permission.manageExternalStorage` 变化触发重扫 | 已完成（单测 + APK 构建通过，待真机验） |
| `S2-14` | Major · Android | `kgka://favorite` 对外部浏览器放行造成收藏篡改；Android `kgka://player` 冷启动/二级页无法进播放页；小部件弱网切歌信息错配、缺本地/网易云封面（含媒体通知）且 4x4 重传 640KB Bitmap（`deep_link_service.dart`、`app_shell.dart`、`widget_sync_service.dart`、`MusicWidgetProvider.kt`、`music_audio_handler.dart`） | 全平台阻断外部 `kgka://favorite`；Android 与 macOS 统一 `kgka://player` 等待恢复与二级页推 `PlayerRoute`；小部件与 `MusicAudioHandler._artFor` 补齐网易云请求头/HTTPS 及本地 `content://`/`file://` 封面，拉封面 `await` 后校验 `_started && identical(player.systemMediaSong, song)` 与冷却重试，原生 4x4 封面控至 256px `RGB_565` 并对 `updateAppWidget` 包 `try/catch` 降级重试；补单测与组件测试 | 已完成（自动测试 + APK 构建通过，待真机验） |
| `S2-15` | Major · Android | Android 11–12 Scoped Storage 权限误判致公共目录写入静默回退私有目录且设置页失实；日志导出硬编码公共目录在 Android 11+ 报错；「打开文件夹」传 `file://` 必抛 `FileUriExposedException`（`device_info_service.dart`、`MainActivity.kt`、`download_service.dart`、`log_service.dart`、`log_viewer_page.dart`、`downloaded_songs_page.dart`） | 新增 `kgka_music_hl/device` `sdkInt` 通道接口，Android API ≥ 30 公共直写仅看 `MANAGE_EXTERNAL_STORAGE`（仅 API ≤ 29 回退 `Permission.storage`）；`LogViewerPage` 接入 `PlatformFileDialog.saveFile`（Android SAF / macOS `NSSavePanel`）且 `LogService` 公共目录落盘前做探针可写校验；「打开文件夹」弃用 `file://`，改为编码 `DocumentsContract` URI 并包 `try/catch` 失败时复制路径提示；补单测 | 已完成（单测 + APK 构建通过，待真机验） |

---

## 阶段三：双端共享核心引擎 Major 修复

| 编号 | 级别 / 平台 | 缺陷摘要与关键位置 | 修复要点 | 状态 |
| --- | --- | --- | --- | --- |
| `S3-1` | Major · 双端共享 | 播放状态机：单曲循环 `_completionConsumed` 锁死；私人 FM / 切音质误用 `PlayOrigin.automatic` 拒播；高潮/定时/切歌失败覆写 `PauseCause.user`；`seek` 不清 `_climaxEndTime`（`player_controller.dart`） | 单曲循环 seek 复位 `_completionConsumed`；用户触发私人 FM/切音质用 `PlayOrigin.userTap`；非用户暂停传 `userInitiated: false`；`seek()` 清 `_climaxEndTime` | 已完成（自动测试通过） |
| `S3-2` | Major · 双端共享 | `MusicAudioHandler` 加载失败先发 `mediaItem`、`_play()` 重试不复查闸门、`seek()` 绕过 `PlayerController`、`skipToQueueItem` 未覆写、非酷狗展示通知收藏按钮（`music_audio_handler.dart`） | 切源成功后再发 `mediaItem`（失败保留原状态）；重试与移动端激活会话后复查闸门；`seek()` 转发 `PlayerController`；实现 `skipToQueueItem`；仅 `kugou` 展示通知收藏 | 已完成（自动测试通过） |
| `S3-3` | Major · 双端共享 | 冷启动 `_restorePlaybackState()` 与 `_auth.restore()` 并发；`VipBackgroundTask` 偏好竞态与切号串号；`DeepLinkService` `control` 不等恢复与 `play` 缺登录守卫（`main.dart`、`vip_background_task.dart`、`deep_link_service.dart`） | `latestListenSongs()` 等 `localCredentialsRestored` 就绪；`VipBackgroundTask` 等 `_prefsReady` 并按账号代次隔离；`DeepLinkService` `control` 等待 `playbackRestored`、`play` 补登录守卫 | 已完成（自动测试通过） |
| `S3-4` | Major · 双端共享 | 云盘歌曲下载走 `/song/url`；`DownloadIndex.relink` 被 `failed` 阻断且持久化失败未回滚；`persistDownloads()` 无串行化绕过缓存写队列；批量删除/清缓存/LRU 缺单文件异常隔离（`download_scheduler.dart`、`download_index.dart`、`download_controller.dart`、`download_ownership.dart`） | `isCloudDrive` 走 `cloudSongUrl`；`relink` 允许覆盖 `failed` 且落盘失败回滚；持久化队列统一内聚 `DownloadIndex`；删盘/LRU 单条异常隔离 | 已完成（自动测试通过） |

---

## 阶段四：双端共享业务域 Major 修复

| 编号 | 级别 / 平台 | 缺陷摘要与关键位置 | 修复要点 | 状态 |
| --- | --- | --- | --- | --- |
| `S4-1` | Major · 双端共享 | `AuthController.refreshSession()` 漏写 `_sessionIdKey`；`loginWithSession()` 缺代次保护；`LoginPage` 切回手机号未停扫码轮询且无防重入/代次（`auth_controller.dart`、`login_page.dart`） | 持久化 `_sessionIdKey`；登录全链路加代次校验；切 tab 停表并改串行代次轮询 | 已完成（自动测试通过） |
| `S4-2` | Major · 双端共享 | 4 项歌单写操作与列表刷新混在同一异常域；`FileCacheStore.removeWhere` 不等写队列；`CacheService.remove` 未探测跳过删盘；扫码空 UID 残留缓存 key（`auth_controller.dart`、`file_cache_store.dart`、`cache_service.dart`） | 写操作隔离刷新异常；`removeWhere` 等匹配写链；`CacheService.remove` 先探测；空 UID 归一且登出按前缀清 key | 已完成（自动测试通过） |
| `S4-3` | Major · 双端共享 | 网易云/本地曲目越界「查看歌手」「添加到歌单」与 `AuthController` 泄漏；`playlistSongs(fetchAll)` 无页数上限与重复页校验、按过滤后判空截断；`ImportPlaylistSheet` 取消滞后/导入「我喜欢」失步/下拉崩溃/漏 `unconfirmed` + `likedCount` 滞后（`clickable_artist_text.dart`、`song_action_sheets.dart`、`music_api.dart`、`import_playlist_sheet.dart`、`auth_controller.dart`） | 公共入口拦截非酷狗来源并必传 `auth`；翻页加页数上限/重复页校验/`rawItemCount`；补齐导入取消、收藏同步、下拉校验、统计与计数同步 | 已完成（自动测试通过） |
| `S4-4` | Major · 双端共享 | 云盘/歌手/歌单分页截断与失败滑动重试风暴、离线缓存页码错乱；`RadioPage` 缓存失败 `Future` 与未捕异常；`RankPage._reloadAll` 闪白；`CommentPage` 刷新竞态、`KugouCommentService` 越界实体 `RangeError`、`NeteaseCommentService` 尾页误报风控 | 分页改 `rawItemCount` 并拦截 `_loadMoreError`；离线缓存置 `_hasMore = false`；`RadioPage` 仅缓存成功结果并隔离异常；`RankPage` 静默刷新；评论加请求序号/码点校验/首页面风控限定 | 已完成（自动测试通过） |
| `S4-5` | Major · 双端共享 | `ThemeController.load()` 字体缩放漏读；自定义背景图缓存不刷新/含点号目录复制崩/预览透明度硬编码；`SongActionSheets` 120ms 未检 `context.mounted`；`LogService` 滚动日志排序倒置与并发 `flush`（`theme_controller.dart`、`main.dart`、`personalization_settings_page.dart`、`song_action_sheets.dart`、`log_service.dart`） | 移出 `_fontScale` 读取；时间戳文件名或驱逐缓存 + basename 解析 + 实时透明度；弹窗改 `pop(action)` + `mounted` 检查；修正日志正序排序与并发 `flush` 复用 | 已完成（自动测试通过） |

---

## 阶段五：Minor 缺陷清理与收尾

| 编号 | 级别 / 平台 | 缺陷摘要与关键位置 | 修复要点 | 状态 |
| --- | --- | --- | --- | --- |
| `S5-1` | Minor · macOS | 状态栏歌词切歌残存旧词、内部换行未折叠、按字数估算失准、无曲目占位缺失及 `addToQueue` 未同步；桌面横屏播放页左侧 60px 隐形滑动遮挡条（`MacOSPlatformBridge.swift`、`player_controller.dart`、`app_shell.dart`） | 切歌重置 `currentLyric`；折叠内部空白/换行并改为 AppKit 字体实际像素宽度二分截断；补「暂无播放曲目」占位与空队列 `addToQueue` 同步；桌面端移除左侧 60px 滑动条 | 已完成（自动测试 + macOS Release 构建通过，待真机验） |
| `S5-2` | Minor · macOS | `NSOpenPanel`/`NSSavePanel` 无防重入锁；`saveFile` 缺失 `bytes` 时静默空写且主线程同步写盘（`MacOSPlatformBridge.swift`） | 新增 `isFilePanelPresented` 防重入守卫；`saveFile` 强校验 `bytes` 参数并将原子写盘迁至后台队列 | 已完成（macOS Release 构建通过，待真机验） |
| `S5-3` | Minor · Android | 桌面歌词预览页前后台切换不恢复、无歌曲时无法预览；`overlay_lyrics.xml` 对 `LinearLayout` 写了无效 `android:maxWidth`；`KaraokeTextView` 单行绘制不换行且越界无裁剪（`desktop_lyrics_settings_page.dart`、`player_controller.dart`、`overlay_lyrics.xml`、`KaraokeTextView.kt`） | 根应用统一控制前后台，首次显示携带两行歌词与播放态，收到窗口可见回调后重发最新状态；无歌曲/无歌词预览显示示例文本；移除无效 `LinearLayout` 属性并在 `KaraokeTextView` 改用 `StaticLayout` 支持多行换行、省略号、屏幕宽度上限与逐行进度裁剪 | 已完成（自动测试 + APK 构建通过，待真机验） |
| `S5-4` | Minor · Android | 废弃 `kgka_music_hl/update` 通道与 Manifest 残留 `REQUEST_INSTALL_PACKAGES`/`FileProvider`；Android 缺失 `zh_CN` 本地化；Android 播放页常亮绕过路由与前后台校验；蓝牙广播缺失播放器 `duration` 回退；`CarLeftPlayerPanel` 矮屏溢出（`MainActivity.kt`、`AndroidManifest.xml`、`main.dart`、`player_page.dart`、`player_controller.dart`、`car_left_player_panel.dart`） | 清理废弃更新通道、下载广播接收器、`update_file_paths.xml` 及 `REQUEST_INSTALL_PACKAGES` 权限；全平台启用 `zh_CN` 本地化；Android 常亮统一校验 `_isAppVisible && _isRouteCurrent`；蓝牙广播回退播放器 `duration`；`CarLeftPlayerPanel` 改为矮屏自适应布局 + `SingleChildScrollView` 兜底 | 已完成（自动测试 + APK 构建通过，待真机验） |
| `S5-5` | Minor · 双端共享 | `LocalSongIdentity._isUnknown` 漏 `'本地音乐'`；`DownloadService.discover` 未去尾斜杠；扫描目录未展示继承排除；异常退出遗留暂存目录、启动重扫并发跳过、`setPlayLosslessCacheLimit(0)` 未取消在途缓存、已下载页切歌高亮不刷新；空操作「按创建时间」排序、自定义 API URL 无校验且文案写「重启后生效」、`PlaybackHistoryService` 大小写重复与并发写、`AboutPage` 外链未捕获异常 | 补 `'本地音乐'`；统一去尾斜杠。复审后撤销按前缀清理，保留无法证明归属的目录；补 `excludedAncestorOf` 继承排除展示；修复启动并发重扫、`setPlayLosslessCacheLimit(0)` 取消逻辑与已下载页 `AnimatedBuilder` 高亮；移除无用排序项；补 `AppConfig.validateCustomBaseUrl` 与「已立即生效」文案；`PlaybackHistoryService` 大小写去重并串行化；`AboutPage` 外链加 `try/catch` | 已完成（自动测试通过） |
