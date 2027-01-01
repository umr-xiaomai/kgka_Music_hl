# 本地存储 Schema 与迁移台账

从[架构总览](overview.md)定位写入方。本文按实际读写和清理入口登记键、文件和升级行为，平台通道与按钮范围见[存储与平台矩阵](storage-and-platforms.md)。

## 存储键总表

`lib/` 中可读、可写或明确检查清理的 `SharedPreferences` 键共 **93 项**。其中 83 项由业务模块直接访问（含播放状态备用键），另有 10 项业务缓存可回退到同名偏好。按键名去重，81 个固定名、12 个动态模式，尖括号表示运行时替换的部分。JSON 均以 `String` 保存。

另登记 1 个已停用的全局听歌时长键，含它共 94 项。清理前缀、JSON 内部字段和 Android 原生偏好独立说明，不计入 Flutter 键数。

### 账号、服务、签到与历史（19 项）

| 键名或模式 | 类型 | 读写方与用途 |
| --- | --- | --- |
| `ka_music_token`、`ka_music_t1`、`ka_music_session_id`、`ka_music_user_id` | String | [AuthController](../../lib/controllers/auth_controller.dart) 恢复会话，退出或账号核对失败清会话时移除 |
| `ka_music_liked_hashes` | JSON 数组 | AuthController 保存喜欢列表的歌曲 hash，切号或退出清除 |
| `ka_music_playlist_empty_count_<userId>` | int | 按账号累计歌单连续空响应，第一次空可沿用非空缓存 |
| `ka_music_cached_playlists_<userId>` | JSON 数组 | 旧歌单摘要，按账号迁入主缓存 |
| `ka_music_cached_playlists`、`ka_music_playlist_empty_count` | 旧键 | 退出时按完整键名及带下划线的前缀清理，前者也纳入数据缓存统计和清理 |
| `settings.custom_api_base_url` | String | [AppConfig](../../lib/config/app_config.dart) 保存规范化地址，清空或恢复默认地址时移除 |
| `settings.auto_claim_vip_enabled` | bool | [VipBackgroundTask](../../lib/services/vip_background_task.dart) 自动领取开关，默认开启 |
| `settings.auto_claim_vip_last_run_key` | String | 最近完成的身份与本地日期组合，身份可回退到会话标识或令牌，按敏感数据处理 |
| `settings.auto_claim_vip_last_message`、`settings.auto_claim_vip_last_status`、`settings.auto_claim_vip_last_time` | String | 最近领取消息、状态名和 ISO 8601 时间，退出不清签到记录 |
| `search_history` | JSON 数组 | [SearchHistoryService](../../lib/services/search_history_service.dart) 最近 20 个搜索词，支持单删与清空 |
| `playback_history` | JSON 数组 | [PlaybackHistoryService](../../lib/services/playback_history_service.dart) 按歌曲 hash 忽略大小写去重，最多 500 首 |
| `playback_stats` | JSON 对象 | [PlaybackStatsService](../../lib/services/playback_stats_service.dart) 次数、时长、按实体键统计的歌手/歌曲排行及 `artistLabels`/`songLabels` 展示名映射（兼容旧版直接以名称作键）、首次播放及预取和降档统计 |
| `settings.show_hot_search` | 旧键 | [SearchUiSettings](../../lib/services/search_ui_settings.dart) 启动检查并移除，热搜固定开启 |

### 主题与布局（12 项）

[ThemeController](../../lib/controllers/theme_controller.dart) 读写以下偏好。只有未保存车机模式时才使用设备检测结果。

| 键名 | 类型 | 作用 |
| --- | --- | --- |
| `theme.seed_color` | int | ARGB 主题色 |
| `theme.mode` | String | 亮色、暗色或跟随系统 |
| `theme.bg_enabled`、`theme.landscape_enabled`、`theme.car_mode_enabled` | bool | 自定义背景、横屏、车机模式 |
| `theme.bg_image_path` | String | 自定义图片副本路径，清除背景时移除 |
| `theme.bg_opacity`、`theme.font_scale`、`theme.car_mode_scale` | double | 背景不透明度、字号和车机缩放 |
| `theme.liquid_glass_enabled`、`theme.cover_crossfade_enabled` | bool | 视觉特效和封面过渡 |
| `theme.player_bg_blur` | double | 播放页背景模糊半径，0 到 80，每档 5 |

### 播放、音效与歌词（34 项）

前 32 项由 [PlayerController](../../lib/controllers/player_controller.dart) 管理。最后两项由[播放页](../../lib/ui/pages/player_page.dart)的不同布局共用。

| 键名或模式 | 类型 | 作用 |
| --- | --- | --- |
| `settings.audio_quality` | String | 用户选择的音质 API 值 |
| `settings.smart_quality_enabled`、`settings.adaptive_quality_enabled` | bool | 智能音质、自适应音质 |
| `settings.limit_bluetooth_quality`、`settings.allow_lossless_on_bluetooth` | bool | 当前蓝牙限制和旧版允许无损开关，含义相反 |
| `settings.playback_speed`、`settings.player_volume` | double | 倍速与基准音量 |
| `settings.player_muted`、`settings.volume_normalization_enabled` | bool | 静音与音量均衡 |
| `settings.auto_play_on_startup`、`settings.resume_last_playlist_on_startup` | bool | 首页自播和恢复上次歌单，设置时互斥 |
| `settings.auto_play_on_device_connected`、`settings.auto_pause_on_device_disconnect` | bool | 外设接入播放、断开暂停 |
| `playback.paused_by_disconnect` | bool | 跨重启保留断连暂停状态，限制自动起播 |
| `settings.audio_interruption_enabled`、`settings.auto_resume_after_interruption` | bool | 音频打断处理与恢复 |
| `settings.equalizer_enabled`、`settings.bass_boost_enabled` | bool | 均衡器、低音增强 |
| `settings.equalizer_preset`、`settings.equalizer_levels` | String、JSON 数组 | 预设名、各频段增益 |
| `settings.bass_boost_strength` | double | 低音增强强度 |
| `settings.keep_screen_on`、`settings.lyric_blur_enabled`、`settings.player_game_enabled` | bool | 常亮、歌词模糊、播放器游戏 |
| `settings.mini_player_favorite_enabled` | bool | 仅保留写入方法，启动时固定显示收藏按钮，不读取该值 |
| `settings.lyric_offset_ms` | int | 歌词偏移毫秒数 |
| `settings.desktop_lyrics_enabled`、`settings.desktop_lyrics_settings` | bool、JSON 对象 | 桌面歌词开关与[悬浮窗样式](../../lib/services/desktop_lyrics_service.dart)，macOS 状态栏歌词复用开关 |
| `settings.bluetooth_lyrics_enabled`、`settings.bluetooth_lyrics_title_sync_enabled` | bool | 蓝牙歌词与标题同步 |
| `settings.add_listening_time_enabled`、`settings.pending_listen_time_ms.<userId>` | bool、int | 听歌时长开关、按账号保存的待上报毫秒数 |
| `settings.lyric_scale`、`settings.lyric_display_mode` | double、String | 歌词字号缩放和显示模式名 |

### 下载、播放缓存与本地音乐（12 项）

| 键名 | 类型 | 读写方与用途 |
| --- | --- | --- |
| `settings.play_cache_limit`、`settings.play_lossless_cache_limit` | int | [DownloadController](../../lib/controllers/download_controller.dart) 按字节保存，有损默认 300 MiB、无损默认 800 MiB，`-1` 不限、`0` 禁用对应池 |
| `settings.download_name_title_first`、`settings.download_save_lyrics_file` | bool | DownloadController 设置文件名顺序和另存歌词开关，[DownloadScheduler](../../lib/services/download_scheduler.dart) 在写标签前读取歌词开关 |
| `settings.custom_download_dir` | String | [DownloadService](../../lib/services/download_service.dart) 保存自定义根目录，恢复默认时移除 |
| `ka_music_downloads_index` | JSON 数组 | [DownloadIndex](../../lib/services/download_index.dart) 写已完成下载及暂不可用原件（轻量 sidecar 元数据），字段为 `song`、`quality`、`filePath`、`downloadedAt`；静默忽略旧版 `playbackStamp` 且不再写回 |
| `ka_music_play_cache_index`、`ka_music_play_cache_index_v2` | JSON 数组 | 主索引与兼容索引，记录 `cacheKey`、`song`、`quality`、`filePath`、`size`（字节）和 `cachedAt` |
| `settings.local_music_excluded_folders`、`settings.local_music_custom_folders` | List&lt;String&gt; | [LocalMusicController](../../lib/controllers/local_music_controller.dart) 排除目录和桌面扫描根目录 |
| `settings.local_music_hidden_track_paths` | List&lt;String&gt; | LocalMusicController 保存[隐藏歌曲](../specs/0001-local-songs-selection.md)的规范化路径。目录排除后过滤，保留音频、歌词、下载索引和播放队列 |
| `settings.local_music_desktop_initialized` | bool | 桌面目录已初始化，防止清空后重新添加默认目录 |

### 队列与进度（6 项）

[PlaybackStateStore](../../lib/services/playback_state_store.dart) 以独立文件为主，前两项可回退到同名偏好。退出登录、清数据缓存均保留播放状态。

| 键名 | 类型 | 内容 |
| --- | --- | --- |
| `playback.state_snapshot` | JSON 对象 | `queue`、`currentSong`、`mode`，可带 `origin`、[导航状态](../../lib/core/playback_queue.dart) `navigation` 和 `fallbackId` |
| `playback.current_position` | JSON 对象或旧 int | [进度](../../lib/models/playback_state.dart)保存 `hash`、`ms` 和可选 `fallbackId`，播放中每 5 秒检查保存 |
| `playback.queue`、`playback.current_song`、`playback.mode` | JSON 数组、JSON 对象、String | 旧版分散字段，分别保存歌曲列表、当前歌曲和模式名 |
| `playback.legacy_cleanup_done` | bool | 旧队列清理完成标记，独立于进度 |

### 数据缓存（10 项）

[CacheService](../../lib/services/cache_service.dart) 以 `{savedAt, payload}` 包装 JSON 对象，`savedAt` 是毫秒时间戳。表内键也是文件存储不可用时的偏好键。过期判断由读取方使用。

| 键名或模式 | 读写方 | 内容与复用条件 |
| --- | --- | --- |
| `cache_home` | [首页](../../lib/ui/pages/home_page.dart) | 完整首页快照，按 `payload.userId` 隔离，同账号、本地当天且不足 30 分钟可免请求 |
| `cache_user_<userId>`、`cache_vip_<userId>` | AuthController | 用户资料、会员信息，24 小时 |
| `cache_user_playlists_<userId>` | AuthController | 歌单摘要 `playlists`，30 分钟 |
| `cache_playlist_<userId>_<id>`、`cache_album_<id>` | [歌单详情页](../../lib/ui/pages/playlist_detail_page.dart) | 详情含 `songs`、`complete` 和可选 `info`，24 小时，专辑优先取 `albumId`，缺失取 `id` |
| `cache_playlist_<userId>_<id>_full`、`cache_album_<id>_full` | 歌单详情页 | 完整曲目 `songs`，24 小时，按已知曲数与歌曲标识核对 |
| `cache_lyric_<hash>` | PlayerController | 在线歌词 `lines`，空结果也缓存 30 天 |
| `cache_local_lyric_v1_<song.id>` | [LocalLyricsService](../../lib/services/local_lyrics_service.dart) | 本地路径作键后缀，保存 `signature`、`matchedHash`、`empty`、`lines`。歌名、歌手、时长、文件大小及修改时间匹配即可复用非空歌词；无结果时写入受 TTL 限制的负缓存（网络异常/超时不写入） |

`AuthController.playlistDetailCacheKey` 按当前账号生成歌单详情键，完整曲目沿用同一键加 `_full`。没有有效 UID 时，自建、喜欢等账号专属歌单跳过缓存，公开歌单使用 `cache_playlist_<id>`。专辑键不含账号。

退出时 `clearUserCache` 在文件和偏好中按 `cache_user_`、`cache_vip_`、`cache_playlist_`、`cache_album_`、`cache_artist_` 清理。最后一个前缀仅用于清理，当前无歌手缓存写入。首页和歌词保留。

`clearAllCache` 清空 `cache` 命名空间、所有 `cache_` 偏好和旧歌单摘要键。播放缓存音频、历史、统计和队列各有独立入口。

## 本地目录与文件入口总表

`<AppSupport>`、`<AppDocs>`、`<Temp>`、`<Downloads>` 分别对应 `getApplicationSupportDirectory()`、`getApplicationDocumentsDirectory()`、`getTemporaryDirectory()`、`getDownloadsDirectory()`。路径用 `/` 表示平台分隔符。

| 目录或文件 | 入口 | 写入和清理边界 |
| --- | --- | --- |
| `<AppSupport>/kv_cache/cache/`、`<AppSupport>/kv_cache/playback_state/` | [FileCacheStore](../../lib/services/file_cache_store.dart) | 两个独立目录，文件名 `c_<8位十六进制值>_<编码键>.cache`，编码键截至 96 字符。临时后缀 `.<pid>.<微秒时间戳>.<计数>.tmp`。Web 使用偏好回退 |
| 自定义目录、Android `/storage/emulated/0/Download/KA Music`、macOS `<Downloads>/KA Music`、`<AppDocs>/KA Music` | DownloadService 的 `downloadDir`、[目录恢复](../../lib/services/download_recovery.dart) | 写入优先自定义，其次平台目录，最后应用文档目录。扫描所有适用根，macOS 递归。未关联音频合并展示在统一「已下载」列表，托管根目录内支持显式单删与可选勾选清空，不据文件名重建线上归属 |
| `<Temp>/ka_music_play_cache/` | DownloadService 的 `playCacheDir` | 播放缓存音频按索引单删、清空和分池淘汰，避开下载占用。系统可能回收临时文件 |
| 传输目录下的 `<目标名>.part`、`<目标名>.part.etag` | DownloadService 的 `_executeTask`、`_receive` | 下载与后台缓存按任务选目录。强 ETag 断点分三行存资源标识、ETag 和总字节数（未知为 `-1`）。成品按音频头定扩展名，重名另选 |
| `<Temp>/ka_music_play_cache/.stream-<随机串>/audio.part` | [PlaybackCapture](../../lib/services/playback_capture.dart) | 顺播副本收齐并满足起播条件后才发布，废弃时回收 |
| 音频旁的 `<音频名>.tag.tmp`、`<主名>.lrc.tmp`、`<主名>.lrc` | [ID3](../../lib/services/id3_tag_writer.dart)、[FLAC](../../lib/services/flac_tag_writer.dart)、[下载元数据](../../lib/services/download_metadata_writer.dart) | 有歌词且选择另存或标签未写成时尝试写 LRC。删除受管音频时按[归属规则](decisions/0001-download-ownership.md)清理未共用的同名普通歌词，清播放缓存不联删 |
| Android 媒体库、桌面自选目录及默认主目录下的 `Music` | LocalMusicController、LocalLyricsService | 扫描和读取本地音频、同名 `.lrc` 或 `.LRC`、内嵌歌词。移除扫描目录保留原文件 |
| `<Temp>/ka_music_local_covers/cover_<十六进制值>.png` 或同名 `.jpg` | [桌面封面缓存](../../lib/services/desktop_cover_cache_io.dart) | 内嵌封面共用副本，临时后缀 `.tmp.<pid>`。本地扫描清理孤立封面 |
| `<Temp>/ka_music_play_alias/` | [LocalPlaybackPath](../../lib/services/local_playback_path.dart) | Windows 非 ASCII 路径短名不可用时尝试符号链接或副本，[启动时](../../lib/main.dart)清理 |
| `<Temp>/kamusic_widget_cover_<safeKey>.jpg` | [WidgetSyncService](../../lib/services/widget_sync_service.dart) | Android 小部件临时封面，更新时清理自己创建的旧副本 |
| `<AppDocs>/bg_custom_<毫秒时间戳>.<扩展名>` | ThemeController | 从相册复制，扩展名无效时用 `.jpg`。更换或清除时尝试删除原副本 |
| `<AppSupport>/logs/`，获取支持目录失败时改用 `<AppDocs>/logs/` | [LogService](../../lib/services/log_service.dart) | `app_YYYYMMDD.log` 超过 5 MiB 滚动为 `app_YYYYMMDD_<毫秒时间戳>.log`。启动按修改时间清理超过 7 天的文件，日志页可清空 |
| 用户所选路径或日志导出目录 | [日志页](../../lib/ui/pages/log_viewer_page.dart)、LogService | Android 和 macOS 优先弹保存框，取消即结束。文件名前缀为 `ka_music_full_log`、`ka_music_filtered_log` 或 `ka_music_log`，后接 `_YYYYMMDD_HHmmss.txt` |
| 用户所选路径，默认名 `歌单 - <清理后的标题>.txt`，空标题用 `歌单.txt` | [歌单导出](../../lib/services/playlist_export.dart)、[保存对话框](../../lib/services/platform_file_dialog.dart) | UTF-8 制表符分列。导入重新读取目标歌单，无跨进程进度文件 |

日志直接写文件时可指定目录。自动选址依次尝试 Android 的 `/storage/emulated/0/Download/KA Music/logs`（临时写入并删除 `.ka_write_probe_<微秒时间戳>`）、`<Downloads>/KA Music Logs`、`<AppDocs>/KA Music Logs`，最后回退到运行日志目录或 `Directory.systemTemp`。

Android 另有两组原生偏好，由平台通道写入，与上述 Flutter 键分开管理。

| 原生偏好名 | 持有者 | 键名 |
| --- | --- | --- |
| `kamusic_widget_state` | [WidgetStateStore](../../android/app/src/main/kotlin/com/hoilai/mm/music/widget/WidgetStateStore.kt) | `hasSong`、`title`、`artist`、`album`、`playing`、`positionMs`、`durationMs`、`coverPath`、`liked`、`loggedIn` |
| `lyrics_overlay_prefs` | [LyricsOverlayService](../../android/app/src/main/kotlin/com/hoilai/mm/music/LyricsOverlayService.kt) | `pos_x`、`pos_y`、`opacity`、`locked`、`passthrough`、`text_color`、`background_color`、`font_size` |

## 现有迁移逻辑登记表

各模块在读取、保存或启动时独立处理兼容。表中区分实际改写和只在读取时适配的行为。

| 触发入口 | 旧数据如何处理 | 写回、失败或保留规则 |
| --- | --- | --- |
| CacheService 读写 | 先读文件，未读到原文时再读同名偏好并尝试迁入 | 写文件成功后尝试移除同名偏好，失败则保留或回写偏好。[缓存回归](../../test/file_cache_store_test.dart) |
| AuthController 加载歌单 | 主摘要缺失才导入可解析的分账号旧数组，主摘要已存在时沿用主摘要 | 摘要版本仍有效才移除旧键。缺主摘要且旧值解析失败时保留旧键。无有效账号 ID 时暂存内存，补齐后按账号保存。[歌单回归](../../test/playlist_refresh_test.dart) |
| 歌单详情页打开旧快照 | 有有效 UID 时只读当前账号的键，不迁入无账号的旧详情。对应键下的旧列表可先显示，缺 `complete` 的首屏不能证明已读完整 | 仅未过期且完整性、曲目、歌单身份和已知曲数校验通过时跳过全量读取 |
| [Song.fromCache](../../lib/models/music_models.dart) 读取歌曲 | 识别旧音质字段，缺失或不认识的 `source` 默认酷狗，`releaseDate` 不可解析时再尝试原始日期字段 | 读取时适配，后续保存用 `Song.toCache` |
| 恢复与保存队列 | 有效快照缺字段时兼读旧分散字段，损坏快照可回退。无 `navigation` 时按原列表和当前曲恢复 | 成功读取或写入队列文件后清理旧快照、`playback.queue` 和 `playback.current_song`。保护带标识的备用快照，清完才置完成标记，保留 `playback.mode` 与进度 |
| 读取进度 | 旧正整数直接按毫秒使用。新记录有目标歌曲时核对 hash，拒绝非正进度 | 随后单独保存或清除进度，队列清理不代劳。[播放状态回归](../../test/playback_state_test.dart) |
| 快照或进度文件写失败 | 各自写同名偏好并附 `fallbackId`，标识与文件不同时优先用备用记录 | 文件恢复写入时带上同一标识，成功后移除未变的旧偏好。同标识时以文件为准 |
| 下载索引恢复与重扫 | 读取时静默忽略旧版 `playbackStamp`（含三段与两段格式），不再写回；空 hash 线上歌曲按复合键保留而不丢弃。[文件检查](../../lib/services/download_file_verifier.dart)仅校验存在性、非空与音频文件头 | 权限暂失或目录不可见时保留 sidecar 原件而不自动删除，恢复目录后重扫即恢复线上关联；检查超时留待重试；回退旧版后缺少 `playbackStamp` 的记录仍可按首次通过补记正常使用。单删与清空沿用当前下载根目录边界 |
| 播放缓存索引恢复 | 合并主键和 `_v2`，按规范化歌曲 hash 与音质重建键，兼容旧 `pending:`。同键优先较新，排除与下载冲突的路径 | 先写主键，再将存在的兼容键写为 `[]`。旧项直接参与[点播、单删、清空和淘汰](../../test/download_cache_management_test.dart) |
| 播放设置恢复 | 蓝牙限制新键优先。缺新键时，旧自适应关闭或旧允许无损开启均允许无损 | 改设置时写新限制键。旧音量接近零（≤ 0.0001）时基准设为 0.2，未存静音标志则按静音恢复 |
| 切换听歌账号 | 已停用的 `settings.pending_listen_time_ms` 无法确认归属 | 不读、不删、不上报旧全局值，仅按账号续计。[时长回归](../../test/playback_stats_test.dart) |
| 主题与搜索初始化 | 模糊值缺失或无效时随旧视觉特效取 30 或 0，已有有限数值按档归一。热搜固定开启 | 模糊值按需写成 double，失败仍用本次结果。热搜只尝试移除旧键 |
| 桌面音乐目录初始化 | 优先采用已存列表，含显式空列表 | 仅未初始化且无列表时添加存在的默认 `Music` 目录，写入标记和列表 |
| 本地音乐隐藏与恢复 | 缺键默认空集，旧版忽略。重扫和目录失联保留规则 | 写成功再更新列表，失败保留原值。单首恢复移除对应路径，全部恢复写空列表，含当前扫描范围外的规则 |

## 后续 Schema 变更与回滚纪律

1. 改动前用[一页 Spec](../specs/README.md)确定旧样本、读写方、键名和类型、缺省值、清理范围、失败保留值及旧版能否读回。同步维护对应表项。
2. 先兼容旧读，再写新值。确认新值可用后才清旧值。中途退出或写入失败后能重试，重复启动不得复活已删记录或重复记账。
3. 用隔离副本按[同包覆盖与异包找回](../testing/acceptance.md#两条安装路径与数据保护)分别验证。旧受管数据须默认可用、可单删、可一键清空。重启复查索引和磁盘，保留只读发现、无关文件和其他账号数据。
4. 发现丢失、错绑或误删即暂停发布，保留脱敏样本。隔离验证旧版能读再按[发布清单](../release/checklist.md)回退，否则前向修复。不得要求用户卸载、清数据或覆盖个人文件。
