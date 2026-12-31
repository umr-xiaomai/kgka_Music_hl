# 本地存储、原生通道与多平台能力矩阵

本文档补充[架构与变更边界](overview.md)和[下载文件归属决策](decisions/0001-download-ownership.md)，汇总全应用的持久化键值、各类清理操作的作用范围、原生 MethodChannel 契约以及六大平台的实际支持状态。

接口与外部依赖见[接口契约](../api/contracts.md)；交互规则见[播放与下载规则](../product/music-flows.md)和[其他业务域规则](../product/domain-rules.md)。

## 1. 清理入口与作用范围总览

修改存储键或新增清理按钮时，对照下表确认是否会影响用户账号、播放队列或本地音乐文件：

| 清理动作 | 代码入口 | 实际清理范围 | 刻意保留的数据 |
| --- | --- | --- | --- |
| 退出登录 | [SettingsPage](../../lib/ui/pages/settings_page.dart) → [AuthController.logout](../../lib/controllers/auth_controller.dart) | 会话凭据、喜欢列表缓存、当前账号歌单兼容缓存与空计数、`CacheService` 用户前缀（`cache_user_`、`cache_vip_`、`cache_playlist_`、`cache_album_`、`cache_artist_`） | 播放队列与进度、播放历史与统计、搜索历史、歌词缓存、下载与播放缓存、主题与播放设置 |
| 清除数据缓存 | 设置 → 缓存管理 → [CacheService.clearAllCache](../../lib/services/cache_service.dart) | `<AppSupport>/kv_cache/cache/` 目录、旧版 `ka_music_cached_playlists` 及其分账号镜像、所有 `cache_` 前缀偏好键（含首页、歌单、专辑、用户、VIP、在线与本地歌词缓存） | 播放队列与进度（独立命名空间 `playback_state`）、搜索/播放历史、播放统计、下载与播放缓存、所有设置项 |
| 清除播放缓存 | 设置 / 已下载页 → [DownloadController.clearPlayCache](../../lib/controllers/download_controller.dart) | 取消在途播放缓存任务，仅删除 `ka_music_play_cache_index` 登记且位于 `<Temp>/ka_music_play_cache/` 下、未被下载占用的直属普通文件，并清空缓存索引 | 手动下载文件与索引、目录发现只读文件、未登记残留文件 |
| 清空下载 | [DownloadedSongsPage](../../lib/ui/pages/downloaded_songs_page.dart) → [DownloadController.clearAllDownloads](../../lib/controllers/download_controller.dart) | 仅处理状态为 `downloaded` 的记录；仅当 `ownership`（SHA-256）存在且与当前文件匹配时连带删除音频及本次写入的 LRC，随后移除记录并重扫 | 进行中任务、暂不可用记录、目录发现只读文件、无指纹旧下载及已被外部修改的文件 |
| 专用清理入口 | 各业务页独立触发 | 搜索历史（[SearchPage](../../lib/ui/pages/search_page.dart)）、播放历史（[PlaybackHistoryPage](../../lib/ui/pages/playback_history_page.dart)）、播放统计（[PlaybackStatsPage](../../lib/ui/pages/playback_stats_page.dart)）、运行日志（[LogViewerPage](../../lib/ui/pages/log_viewer_page.dart)）、背景图（[PersonalizationSettingsPage](../../lib/ui/pages/personalization_settings_page.dart)）、本地排除目录（[LocalSongsPage](../../lib/ui/pages/local_songs_page.dart)）、启动自动清播放别名（[main.dart](../../lib/main.dart)） | 仅清理对应单类数据 |

账号不匹配时与主动退出共用清理逻辑，先记住原账号的歌单键，再移除会话（含 `ka_music_session_id`）与该账号的镜像。退出后旧刷新结果不能恢复凭据，见[会话清理回归](../../test/session_cleanup_test.dart)。[数据缓存回归](../../test/file_cache_store_test.dart)核对统计与清除范围一致。

---

## 2. 持久化键值与文件目录清单

### 2.1 `SharedPreferences` — 账号、偏好与业务数据

| 分类 | 键名 / 前缀 | 持有模块 | 内容与约束 |
| --- | --- | --- | --- |
| 账号会话 | `ka_music_token`、`ka_music_t1`、`ka_music_session_id`、`ka_music_user_id` | [AuthController](../../lib/controllers/auth_controller.dart) | 登录凭据与用户 ID；退出登录清除 |
| 账号歌单兼容 | `ka_music_liked_hashes`、`ka_music_cached_playlists_<uid>`、`ka_music_playlist_empty_count_<uid>` | [AuthController](../../lib/controllers/auth_controller.dart) | 喜欢 hash 列表、歌单摘要双写镜像、连续空响应防闪空计数 |
| VIP 签到 | `settings.auto_claim_vip_enabled`、`settings.auto_claim_vip_last_run_key`、`settings.auto_claim_vip_last_{message,status,time}` | [VipBackgroundTask](../../lib/services/vip_background_task.dart) | 自动签到开关（默认 `true`）及单日幂等记录（退出登录不清除） |
| 服务与主题 | `settings.custom_api_base_url`；`theme.{seed_color,bg_enabled,bg_image_path,bg_opacity,landscape_enabled,car_mode_enabled,font_scale,mode,liquid_glass_enabled,car_mode_scale}` | [AppConfig](../../lib/config/app_config.dart)、[ThemeController](../../lib/controllers/theme_controller.dart) | 自定义 API 地址、外观与车机缩放配置 |
| 播放页封面 | `theme.player_bg_blur`、`theme.cover_crossfade_enabled` | [ThemeController](../../lib/controllers/theme_controller.dart) | 模糊半径为 0–80 逻辑像素，每档 5。首次读取时按原视觉特效开关保存为 30 或 0，此后独立保存。切歌过渡默认开启 |
| 搜索 / 历史 / 统计 | `search_history`（上限 20）、`playback_history`（上限 500）、`playback_stats` | [SearchHistoryService](../../lib/services/search_history_service.dart)、[PlaybackHistoryService](../../lib/services/playback_history_service.dart)、[PlaybackStatsService](../../lib/services/playback_stats_service.dart) | 统计读写串行执行，历史记录在写入或清空成功后刷新「最近」封面。三类记录均有独立清除入口，退出登录或清数据缓存时保留。旧键 `settings.show_hot_search` 启动时自动移除 |
| 播放与音频设置 | `settings.{audio_quality,smart_quality_enabled,adaptive_quality_enabled,allow_lossless_on_bluetooth,playback_speed,player_volume,player_muted,add_listening_time_enabled,auto_play_on_startup,resume_last_playlist_on_startup,auto_play_on_device_connected,auto_pause_on_device_disconnect,audio_interruption_enabled,auto_resume_after_interruption,keep_screen_on,lyric_blur_enabled,player_game_enabled,lyric_offset_ms,mini_player_favorite_enabled}`、`playback.paused_by_disconnect` | [PlayerController](../../lib/controllers/player_controller.dart) | 播放引擎、独立音量（`0.0~1.0`）与静音态分开持久化、打断恢复与断连保护标志（智能音质遵从已存偏好） |
| 待同步听歌时长 | `settings.pending_listen_time_ms.<userId>` | [PlayerController](../../lib/controllers/player_controller.dart) | 按账号保存毫秒数，退出后仅原账号可续计。旧全局键 `settings.pending_listen_time_ms` 无法确认归属，保留但不再上报，不影响本地统计 |
| 音效与歌词设置 | `settings.{equalizer_enabled,equalizer_levels,equalizer_preset,bass_boost_enabled,bass_boost_strength,volume_normalization_enabled,desktop_lyrics_enabled,desktop_lyrics_settings,bluetooth_lyrics_enabled,bluetooth_lyrics_title_sync_enabled}`、`settings.{lyric_scale,lyric_display_mode}` | [PlayerController](../../lib/controllers/player_controller.dart)、[PlayerPage](../../lib/ui/pages/player_page.dart) | 均衡器/音效参数、桌面与蓝牙歌词设置（macOS 复用 `desktop_lyrics_enabled` 控制顶部状态栏歌词）、应用内歌词字号（`0.7~1.6`）与模式 |
| 下载与本地音乐 | `settings.{play_cache_limit,play_lossless_cache_limit,download_name_title_first,download_save_lyrics_file,custom_download_dir,local_music_excluded_folders,local_music_custom_folders,local_music_desktop_initialized}`、`ka_music_downloads_index`、`ka_music_play_cache_index` | [DownloadController](../../lib/controllers/download_controller.dart)、[DownloadIndex](../../lib/services/download_index.dart)、[DownloadService](../../lib/services/download_service.dart)、[LocalMusicController](../../lib/controllers/local_music_controller.dart) | 播放缓存上限默认 300MB（`-1` 无限制）；下载索引含可选 `ownership` 与 `playbackStamp`，旧下载的 `playbackSha256` 只用于确认播放关联，不授予删除权；桌面端本地音乐支持自定义根目录扫描 |

### 2.2 `FileCacheStore` 与独立文件目录

| 存储路径 / 命名空间 | 持有模块 | 键值或文件格式 | TTL / 容量与清理 |
| --- | --- | --- | --- |
| `<AppSupport>/kv_cache/cache/`（命名空间 `cache`，写失败回退 SP） | [CacheService](../../lib/services/cache_service.dart)、[FileCacheStore](../../lib/services/file_cache_store.dart) | `c_<fnv1a8>_<key>.cache`，包络 `{savedAt, payload}`；键包括 `cache_home`（30m，按载荷内的账号和本地日期复用）、`cache_playlist_<id>` / `_full`（24h）、`cache_album_<id>` / `_full`（24h）、`cache_user_playlists_<uid>`（30m）、`cache_user_<uid>` / `cache_vip_<uid>`（24h）、`cache_lyric_<hash>`（30d）、`cache_local_lyric_v1_<path>`（按文件签名失效）；`cache_artist_` 为预留前缀 | 退出登录清用户相关前缀；清除数据缓存清空全目录 |
| `<AppSupport>/kv_cache/playback_state/`（命名空间 `playback_state`） | [PlaybackStateStore](../../lib/services/playback_state_store.dart) | `playback.state_snapshot`（来源队列/当前曲/模式/来源/navigation/fallbackId）与 `playback.current_position`（每 5s 写盘）；兼容读取旧 SP 键 `playback.{queue,current_song,mode}` 及迁移标记 `playback.legacy_cleanup_done` | 与数据缓存隔离，清数据缓存与退出登录均保留 |
| `<Temp>/ka_music_play_cache/` | [DownloadService](../../lib/services/download_service.dart) | 播放缓存音频、临时 `.part` / `.etag` 和顺播期间独占的 `.stream-*/audio.part` | 按 `settings.play_cache_limit` LRU 裁剪；清除播放缓存按索引清理 |
| 自定义下载目录 / Android `/storage/emulated/0/Download/KA Music` / macOS `~/Downloads/KA Music` / `<AppDocs>/KA Music` | [DownloadService](../../lib/services/download_service.dart)、[DownloadScheduler](../../lib/services/download_scheduler.dart) | 用户下载音频、伴随 `.lrc`、临时 `.part` / `.etag` / 隔离基线目录 `.ka_pending_*` | 受[文件归属决策](decisions/0001-download-ownership.md)保护 |
| `<Temp>/ka_music_local_covers/` | [LocalMusicController](../../lib/controllers/local_music_controller.dart) | 桌面端本地音频提取的内嵌专辑封面缓存（按内容哈希去重） | 临时目录，供界面与系统媒体控制展示 |
| `<AppSupport>/logs/`（回退 `<AppDocs>/logs/`） | [LogService](../../lib/services/log_service.dart) | `app_YYYYMMDD.log`（超 5MB 滚动） | 启动自动删除 7 天前日志；日志页可清空；导出副本位于系统下载目录 `KA Music/logs` 或 `KA Music Logs` |
| `<Temp>/ka_music_play_alias/` | [LocalPlaybackPath](../../lib/services/local_playback_path.dart) | Windows 非 ASCII 路径播放符号链接/副本 | 每次启动自动清空 |
| `<Temp>/kamusic_widget_cover_<key>.jpg` | [WidgetSyncService](../../lib/services/widget_sync_service.dart) | Android 桌面小部件当前曲封面 | 切歌时删除上一曲临时封面 |
| `<AppDocs>/bg_custom.<ext>` | [ThemeController](../../lib/controllers/theme_controller.dart) | 自定义全局背景图片 | 清除背景图时删除（注意更换不同扩展名图片时会遗留旧扩展名文件） |
| Android 原生 `kamusic_widget_state`、`lyrics_overlay_prefs` | `WidgetStateStore.kt`、`LyricsOverlayService.kt` | 小部件显示快照、桌面歌词位置与样式 | 不由 Flutter 清理流程删除（登出时通过小部件同步覆写 `loggedIn=false`） |

队列快照的可选 `navigation` 保存待播歌曲、历史步骤与游标、当前选择、随机剩余顺序和 FM 标志。普通步骤用来源下标，临时步骤另存歌曲及返回位置。旧快照按原列表和当前歌曲恢复，无法倒推旧列表中哪些歌来自点播。文件与偏好备用记录共用此结构，`fallbackId` 接替规则及独立进度格式不变。

---

## 3. 原生 MethodChannel 契约表

当前仓库共定义 **15 条**自定义 `MethodChannel`（无 `EventChannel` / `BasicMessageChannel`）：10 条 Android 通道（其中 3 条在 macOS 上已有原生实现）、4 条 Windows 通道、1 条 macOS 专属系统通道；iOS / Linux / Web 无自定义通道。

| 通道名 | 方向 | 方法与关键参数 / 返回值 | Dart 侧 | 原生侧 | 支持平台 |
| --- | --- | --- | --- | --- | --- |
| `kgka_music_hl/download_digest` | Dart → Native（分线程池） | `sha256(path)` 或 `sha256({path, idleTimeoutMs})` → `Uint8List`（32B），读取停滞超时报 `digest_timeout` | [file_sha256_io.dart](../../lib/services/file_sha256_io.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) | 仅 Android（Apple 走 FFI `CommonCrypto`，Windows / Linux 走 Dart Isolate） |
| `kgka_music_hl/deep_link` | 双向 | Dart→Native: `getInitialLink()` → `String?`<br>Native→Dart: `onDeepLink(uri)` | [deep_link_service.dart](../../lib/services/deep_link_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt)、[MacOSPlatformBridge.swift](../../macos/Runner/MacOSPlatformBridge.swift)（`kgka://`） | Android、macOS |
| `kgka_music_hl/widget` | 双向 | Dart→Native: `hasWidgets()` → `bool`、`update({hasSong, title, artist, album, playing, positionMs, durationMs, coverPath, liked, loggedIn})` → `bool`<br>Native→Dart: `onWidgetsChanged(bool)`（无小部件时跳过同步、封面下载与落盘） | [widget_sync_service.dart](../../lib/services/widget_sync_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) → `MusicWidgetProvider.kt` | 仅 Android |
| `kgka_music_hl/screen` | Dart → Native | `setKeepScreenOn(bool)` | [player_page.dart](../../lib/ui/pages/player_page.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt)、[MacOSPlatformBridge.swift](../../macos/Runner/MacOSPlatformBridge.swift)（播放页请求常亮且主窗口可见、未最小化并持有键盘焦点时才持有 `IOPMAssertion`） | Android、macOS |
| `kgka_music_hl/device` | Dart → Native | `isAutomotive()` → `bool`、`sdkInt()` → `int`、`getAudioOutputDeviceTypes()` → `Map<String, int>`（Android 输出设备 `id -> AudioDeviceInfo.type`，供路由监视器补齐 LE Audio 类型） | [device_info_service.dart](../../lib/services/device_info_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) | 仅 Android |
| `kgka_music_hl/audio_effects` | Dart → Native | `getEqualizerConfig({audioSessionId})`；`configureEqualizer({audioSessionId, enabled, levels})`；`configureBassBoost({audioSessionId, enabled, strength})`；`configureVolumeNormalization({audioSessionId, enabled})`（API 28+） | [audio_effects_service.dart](../../lib/services/audio_effects_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) | 仅 Android |
| `kgka_music_hl/local_music` | Dart → Native | `hasPermission()`、`requestPermission()`、`getLocalSongs()`、`getAlbumArt({albumId})`、`openFolder({path})`（用系统选择器打开主存储目录，返回是否成功发起） | [local_music_controller.dart](../../lib/controllers/local_music_controller.dart)、[artwork.dart](../../lib/ui/widgets/artwork.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) | 仅 Android（桌面端走纯 Dart 目录扫描 + `audio_metadata_reader`） |
| `kgka_music_hl/desktop_lyrics` | 双向 | Dart→Native: `checkPermission`、`requestPermission`、`show`、`hide`、`updateLyrics`、`updatePlayState`、`isVisible`、`updateKaraokeProgress`、`updateSettings`、`setAppForeground`<br>Native→Dart: `onVisibilityChanged({visible, userClosed})`、`onSettingsChanged({locked, passthrough})`。Android 的 `show` 随标题和歌手发送 `current`、`next`、`isPlaying`，窗口可见后再同步最新歌词与进度 | [desktop_lyrics_service.dart](../../lib/services/desktop_lyrics_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) ↔ `LyricsOverlayService.kt`；[MacOSPlatformBridge.swift](../../macos/Runner/MacOSPlatformBridge.swift)（`NSStatusItem`） | Android（悬浮窗）、macOS（顶部状态栏实时歌词） |
| `kgka_music_hl/macos_system` | 双向 | Dart→Native: `ready`、`revealInFinder({path})`、`startWindowDrag`、`toggleWindowZoom`、`showMainWindow`、`pickDirectory({title?})`、`saveFile({fileName, bytes, title?})`<br>Native→Dart: `onMenuCommand(command)` | [macos_system_service.dart](../../lib/services/macos_system_service.dart) ↔ [platform_file_dialog.dart](../../lib/services/platform_file_dialog.dart) | [MacOSPlatformBridge.swift](../../macos/Runner/MacOSPlatformBridge.swift)（含 `NSOpenPanel` / `NSSavePanel`） | 仅 macOS |
| `kgka_music_hl/super_lyric` | Dart → Native | `isAvailable`、`registerPublisher`、`unregisterPublisher`、`sendLyric(...)`、`sendStop`、`debugState` | [super_lyric_service.dart](../../lib/services/super_lyric_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt)（`SuperLyricApi:3.4`） | 仅 Android |
| `kgka_music_hl/bluetooth_lyrics` | Dart → Native | `broadcastMetaChanged(...)`（5 类广播）、`broadcastPlayStateChanged(...)`（3 类广播） | [bluetooth_lyrics_service.dart](../../lib/services/bluetooth_lyrics_service.dart) | [KaMusicEnginePlugin.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt) | 仅 Android |
| `kgka_music_hl/short_path` | Dart → Native | `getShortPath({path})` → `{path}`（Win32 `GetShortPathNameW`） | [local_playback_path.dart](../../lib/services/local_playback_path.dart) | [short_path.cpp](../../windows/runner/short_path.cpp) | 仅 Windows |
| `kgka_music_hl/caption` | 双向 | Dart→Native: `getMetrics()` → `{captionHeight, buttonWidth, dpi}`、`isMaximized()` → `bool`、`setEnabled({enabled})`、`minimize()`、`toggleMaximize()`、`close()`、`startDragMove()`<br>Native→Dart: `onMaximizedChanged({maximized})`、`onMetricsChanged({captionHeight, buttonWidth, dpi})`（DPI 变化且度量改变时推送） | [caption_service.dart](../../lib/services/caption_service.dart) | [caption.cpp](../../windows/runner/caption.cpp) | 仅 Windows |
| `kgka_music_hl/tray` | 双向 | Dart→Native: `install()` → `bool`、`remove()`、`setMenu({items})`、`setToolTip({tooltip})`<br>Native→Dart: `onMenuCommand(key)`、`onActivate`、`onUnavailable`（Explorer 重启后重建图标失败） | [tray_service.dart](../../lib/services/tray_service.dart) | [tray.cpp](../../windows/runner/tray.cpp) | 仅 Windows |
| `kgka_music_hl/window` | 双向 | Dart→Native: `setClosePolicy({hideOnClose})`、`hide()`、`show()`、`isVisible()` → `bool`、`close()`<br>Native→Dart: `onCloseRequested`（关闭即退出时原生侧有 6 秒兜底：Dart 未回调 `close()` 就强制销毁窗口，须大于 Dart 各步超时之和 5 秒） | [window_service.dart](../../lib/services/window_service.dart) | [tray.cpp](../../windows/runner/tray.cpp)（`WindowHost`） | 仅 Windows |

- Android 系统播放通知由 `audio_service` 维护。在部分系统上，SystemUI 将 MediaStyle 分配到控制中心并从通知列表过滤。Android 11 及以上的 OPPO、realme、一加、vivo、iQOO，以及明确返回 `use_control_panel=1` 的小米系设备，另由 [PlaybackShadeNotification](../../android/app/src/main/kotlin/com/hoilai/mm/music/PlaybackShadeNotification.kt) 观察同一媒体会话，向「通知中心播放控制」渠道发布一条静默通知。机型判断是兼容策略，不能直接检测通知列表是否过滤。独立通知需要普通通知权限，不绕过已关闭的播放渠道。暂停保留，停止或服务销毁时撤销。按键复用桌面小部件的媒体键通路。收起和展开布局共用媒体会话提供的缩略图，封面迟到时单独更新。标题优先读媒体元数据中的 `kaTrackTitle`，蓝牙逐句歌词不会覆盖歌名。
- Android 的桌面歌词使用独立前台通知。开启悬浮歌词时才请求通知授权。通知不可见时仍可在歌词设置页解除位置锁定并恢复触摸。更新入口使用外部浏览器，旧版 APK 安装通道已移除。
- **补充回调机制**：Android 小部件收藏按钮通过 `WidgetFavoriteReceiver.kt` 连接 `AudioService` 发送 `MediaSession` 自定义动作 `"toggleFavorite"`，由 [MusicAudioHandler.customAction](../../lib/services/music_audio_handler.dart) 转发回 [main.dart](../../lib/main.dart) 对媒体会话已发布的酷狗歌曲切换喜欢。
- Windows 桌面集成新增 3 个 `SharedPreferences` 键（均带 `settings.` 前缀，与其它设置项一致）：`settings.caption_bar_enabled`（透明窗口顶栏，默认关闭）、`settings.tray_enabled`（托盘总开关）、`settings.close_to_tray`（关闭窗口时最小化到托盘）。托盘与顶栏的改动都需要重启应用生效；关闭策略在启动时下发一次并缓存，避免每次关窗都要跨引擎往返。
- 透明顶栏开启后 caption 从非客户区变为客户区，由 Flutter 在窗口内绘制同高顶栏。**非最大化时只有左/右/下三边可缩放**，上边缘不参与 `WM_NCHITTEST` 的缩放命中 —— 这是为了把上边缘让给顶栏拖拽与窗口按钮。

---

## 4. 六平台能力与 CI 支持矩阵

以下状态均按当前依赖配置、原生实现与 CI 工作流核验，不以跨平台声明推断可用性：

| 能力项 | Android | iOS | Windows | macOS | Linux | Web |
| --- | --- | --- | --- | --- | --- | --- |
| 播放与后台保活 | 完整（`just_audio` + `audio_service` 前台服务） | 完整（`UIBackgroundModes: audio`） | 仅前台（`just_audio_windows`，无 `audio_service` 原生实现） | 完整（`just_audio` + `audio_service` 控制中心 + 关闭窗口隐藏后台保活 + ATS 放行），待完整 Xcode 打包实机复验 | 已接入 `just_audio_media_kit` 和 `audio_service_mpris`，待 Linux 实机验证 | 可构建并启动，在线功能依赖跨域策略，未验证后台播放 |
| 音频焦点与路由监听 | 完整（焦点 + `becomingNoisy` + 路由监控 + 断连保护） | 完整（`audio_session` + 路由监控） | 不支持（无 `audio_session` 实现） | 不支持（`audio_session` macOS 无原生实现；设置页已隐藏对应开关） | 不支持 | 不支持 |
| 音效 / 均衡器 / 音量均衡 | 完整（API 28+ 音量均衡） | 不支持 | 不支持 | 不支持（设置页已隐藏；新增独立应用内音量滑块与静音） | 不支持 | 不支持 |
| 系统本地音乐扫描 | 完整（MediaStore + 排除目录） | 不支持 | 自定义目录扫描（纯 Dart `audio_metadata_reader`） | 完整（默认 `~/Music` + 自动合并下载扫描结果 + 自定义目录添加/排除 + 内嵌封面缓存） | 自定义目录扫描（纯 Dart `audio_metadata_reader`） | 不支持 |
| 下载与目录恢复 | 完整（公共下载目录 + 应用目录 + 自定义目录） | 沙盒目录支持（不支持打开所在文件夹） | 完整（含落盘后二次 SHA-256 校验与资源管理器定位） | 完整（非沙盒，默认 `~/Downloads/KA Music` + 兼容旧 `Documents` + 访达精准定位） | 文件 IO，播放依赖 libmpv | 不支持 |
| 桌面歌词 / 蓝牙歌词 / SuperLyric | 完整 | 不支持 | 不支持 | 顶部状态栏实时歌词与快捷播控（`NSStatusItem`） | 不支持 | 不支持 |
| 桌面小部件 / Deep Link / 应用更新 | 完整 | 不支持 | 不支持 | `kgka://` Deep Link + `IOPMAssertion` 播放页防休眠（无小部件） | 不支持 | 不支持 |
| SHA-256 摘要加速 | Java `MessageDigest`（通道未注册时回退 Dart） | Apple `CommonCrypto` FFI | Dart Isolate | Apple `CommonCrypto` FFI | Dart Isolate | 隔离 FFI，不提供本机文件校验 |
| 非 ASCII 路径播放适配 | 原生支持 | 原生支持 | 8.3 短路径 + 临时别名目录两级回退 | 原生支持 | 原生支持 | N/A |
| CI 自动化构建 | [flutter-ci.yml](../../.github/workflows/flutter-ci.yml)（全量检查 + APK 验签） | [ios-build.yml](../../.github/workflows/ios-build.yml)（临时重建 `ios/` + 未签名 IPA） | [windows-build.yml](../../.github/workflows/windows-build.yml)（分析 + 3 组测试 + x64 ZIP） | [macos-build.yml](../../.github/workflows/macos-build.yml)（全量检查 + Ad-hoc 签名 + DMG 打包） | 无 CI | 无 CI |

### 平台验收条件

- macOS 检查非沙盒配置（[Release.entitlements](../../macos/Runner/Release.entitlements)）、[Info.plist](../../macos/Runner/Info.plist) 的 ATS 与 `kgka://` 声明，使用 `bash tool/check.sh --macos` 与 `bash tool/package_macos_dmg.sh` 构建并校验 Ad-hoc 签名；个人分发用户可通过 `tool/install_macos.sh`（支持 `--cn` 国内镜像加速）或 `xattr -cr "/Applications/KA Music.app"` 放行后，实机复验登录、酷狗 HTTP 源/网易云封面控制中心、状态栏歌词、窗口隐藏保活与访达定位。
- Linux 在安装 libmpv 且有会话 D-Bus 的桌面运行。确认前台播放、暂停、切歌、系统 MPRIS 控件和本地文件。仅 Linux 注册 [just_audio_media_kit](https://pub.dev/packages/just_audio_media_kit)，Windows 仍使用原后端。
- Web 运行 `flutter build web --no-wasm-dry-run`，通过 HTTP 服务打开构建目录。桌面封面缓存按平台条件导入，[本机实现](../../lib/services/desktop_cover_cache_io.dart)保留原文件名算法，[浏览器实现](../../lib/services/desktop_cover_cache_web.dart)不访问本机路径。浏览器只使用在线播放入口，队列和数据缓存回退到偏好存储。隐藏依赖本机路径的音乐库、下载、自定义背景和日志文件导出。联网部署要求见[接口边界](../api/contracts.md)。
