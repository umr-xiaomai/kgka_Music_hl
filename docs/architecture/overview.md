# KA Music 架构与变更边界

修改功能前，从[用户场景](../product/music-flows.md)确定入口，沿下表找到状态的写入点、读取方和失败时需要保留的数据。下文先描述当前实现，最后列出后续改动的建议。

Android 与 macOS 共用播放、队列、下载和账号状态。平台入口及验收边界见 [ADR 0002](decisions/0002-shared-playback.md)。

## 应用如何启动

[main.dart](../../lib/main.dart) 创建 `ApiClient`、`MusicApi`、`MusicAudioHandler` 和主题，加载启动偏好。`_KaMusicAppState.initState` 创建缓存和下载服务及各业务控制器，把下载、本地音乐和数据缓存接入播放器。

- 会话恢复与下载索引恢复各自启动。界面在会话恢复结束且未登录时进入登录页，其余情况显示 [AppShell](../../lib/ui/pages/app_shell.dart)。不能假设首页出现就代表全部数据已就绪。
- 播放恢复先清理 Windows 本地播放别名缓存，再读取队列。若用户已点歌或编辑队列，`restoreQueueState` 检查播放请求和队列编辑记录，拒绝过时结果。启用首页推荐自启时，由首页接手播放。
- 应用返回前台时重新检查音频读取权限，权限变化才触发下载目录重扫。手动授权和主动扫描另有入口。

## 业务状态与调用方

| 业务 | 谁管理状态 | 主要调用路径与核对点 |
| --- | --- | --- |
| 登录、资料与收藏 | [AuthController](../../lib/controllers/auth_controller.dart) 管理会话、个人资料、歌单摘要和喜欢列表 | 登录页、歌曲收藏按钮和系统媒体控件共用会话。切换账号时核对旧请求能否回写，见[收藏反馈测试](../../test/favorite_feedback_test.dart) |
| 发现、搜索与云盘 | [首页](../../lib/ui/pages/home_page.dart)、[搜索页](../../lib/ui/pages/search_page.dart)与云盘页分别持有页面结果 | 页面直接请求 [MusicApi](../../lib/services/music_api.dart)。[首页分栏显示和缓存](#首页分栏显示和缓存)，搜索用请求序号、关键词、类型与音源筛选返回结果。评论页另接两个音源的评论服务 |
| 歌单详情与导入 | [歌单页](../../lib/ui/pages/playlist_detail_page.dart)管理曲目、选择和分页，`AuthController` 刷新用户歌单 | [导入面板](../../lib/ui/widgets/import_playlist_sheet.dart)调用 [PlaylistImportService](../../lib/services/playlist_import_service.dart) 匹配和写入。分别核对匹配结果、远端写入和刷新后的列表 |
| 播放、队列与歌词 | [PlayerController](../../lib/controllers/player_controller.dart) 管理当前歌曲、队列、播放意图与歌词。歌词组件保留浏览选句 | [MusicAudioHandler](../../lib/services/music_audio_handler.dart) 连接 `audio_service` 和 `just_audio`。页面和系统控制都能触发播放，焦点、耳机状态和主动暂停共同决定能否恢复出声 |
| 下载与本地音乐 | [DownloadController](../../lib/controllers/download_controller.dart) 管理手动下载、目录发现和播放缓存。[LocalMusicController](../../lib/controllers/local_music_controller.dart) 管理 Android 媒体库和排除目录 | [DownloadService](../../lib/services/download_service.dart) 调度传输与文件读写。下载目录扫描独立于媒体库查询，见[离线文件归属决策](decisions/0001-download-ownership.md) |
| 偏好、历史与统计 | [ThemeController](../../lib/controllers/theme_controller.dart) 管理主题和方向，搜索偏好由 `SearchUiSettings` 管理 | 播放器分别调用 `PlaybackHistoryService`、`PlaybackStatsService` 保存历史与统计。清理数据缓存时需单独核对这些记录 |

## 首页分栏显示和缓存

[AppShell](../../lib/ui/pages/app_shell.dart) 在普通和车机布局复用首页。[HomePage](../../lib/ui/pages/home_page.dart) 每次切号或下拉都创建独立的 `_HomeRequest`。会话还在恢复时，在线推荐等待身份核对。每日推荐、歌单、专辑商店、新歌、新碟和推荐卡并发读取。每栏返回时核对页面仍挂载、轮次和账号仍匹配，再合入当时的最新数据。失败保留本栏旧值，点重试只重取这一栏，进行中按钮禁用。下拉指示器等待整轮及 FM 预览结束。

每日推荐就绪即可点播。收到当轮每日推荐或命中新鲜快照时，首页等待播放器设置恢复，延迟起播前再次核对账号、轮次、开关和播放意图。进程内最多自播一次，沿用播放器的自动播放限制。每日返回空时可预载已恢复的歌曲，等待中或请求抛错不会触发预载。专辑商店只提供车机私人 FM 后备封面，重试不参与起播。

同账号的 `cache_home` 沿用 `savedAt` 和 `payload.userId`。仅本地当天且保存时间距今不足 30 分钟的快照可免请求复用。旧值可先展示，跨账号不展示。六栏全部成功且本轮仍在有效期内才更新内存，单张推荐卡沿用[独立降级](../api/contracts.md#22-发现推荐榜单与电台)。完整快照共用一个磁盘键，按序后台写入。写前核对账号、最新内存快照和时效，同号重建仍能完成已接收的写入。局部失败或悬置不会改写保存时间。

## 下载与播放状态的职责

页面继续使用两个控制器。原导入路径仍导出[下载条目与批次结果](../../lib/models/download_models.dart)和[播放模式、队列来源及进度规则](../../lib/models/playback_state.dart)。

- [DownloadIndex](../../lib/services/download_index.dart) 维护下载 sidecar 元数据（静默忽略旧版 `playbackStamp`，空 hash 使用复合回退键）、暂不可用记录、目录发现和缓存索引。启动恢复和手动下载占用新路径时即按文件名与目录规范化永久撤销冲突缓存记录并持久化（无文件名冲突时不做磁盘解析，不阻塞首播），即使后续下载失败或取消也不会恢复旧缓存删除权。进行中、已完成及暂不可用的下载路径在单删缓存、清空缓存、LRU 清理和迟到缓存释放时均受保护。过期播放缓存任务按落盘路径独立校验，未被新任务、缓存索引或下载占用时及时回收。只有已完成的下载记录及暂不可用的原件写回下载索引（显式重下期间保留先前已完成备份以防并发持久化丢失）。
- [DownloadService](../../lib/services/download_service.dart) 处理后台传输和 [PlaybackCapture](../../lib/services/playback_capture.dart) 收齐的顺播副本。确认音频格式并独占命名后，控制器再核对文件大小、任务序号和下载占用，发布缓存索引。旧缓存[启动时合并](decisions/0001-download-ownership.md#索引与目录恢复)，与新缓存共用点播、单删和清空入口。有损、无损按各自上限和缓存时间淘汰。
- [DownloadFileVerifier](../../lib/services/download_file_verifier.dart) 仅检查非空音频与文件头（不再使用 `playbackStamp` 降级）。播放缓存还须位于缓存根目录、是直属普通文件且长度与记录一致。检查超时或瞬态错误保留记录，不改写元数据。
- [DownloadController](../../lib/controllers/download_controller.dart) 按托管下载根目录边界清理直属普通文件。删除受管下载后，按[同目录同名规则](decisions/0001-download-ownership.md#清理与冲突)清理未共用的普通 `.lrc`，包含用户放入的同名歌词。托管根目录内的未关联音频支持显式单删（不删 `.lrc`）与勾选清空（`includeDiscovered: true`），默认清空保留。音频已缺失时只移除记录。不同名文件、符号链接及其目标保留。清播放缓存不联删歌词。
- [DownloadScheduler](../../lib/services/download_scheduler.dart) 管理手动下载、显式重下（`force: true` 暂存并原子替换旧托管文件，失败或取消恢复原已完成记录）、取消、重试与完成发布。单曲等到传输和标签完成，整批只等到入队。每批最多同时解析四个地址，标签处理最多三路。同一首歌的新任务等待旧任务完成文件清理。实际传输队列由 DownloadService 管理。
- [PlaybackStateStore](../../lib/services/playback_state_store.dart) 读写独立的队列快照与播放进度，兼容旧首选项。快照损坏时回读旧快照和分散字段。写文件失败时，备用记录带有独立的 `fallbackId`。文件重新可用后先读备用记录，直到新文件带上同一标识。即使写文件后清理偏好前退出，也以新文件为准。无标识的旧数据沿用有效文件优先的规则。队列与进度各自清理。PlayerController 读取快照与进度后复核播放请求序号，再更新队列、当前歌曲、模式和进度。

Android 命中下一首预缓冲时，[回环代理](../../lib/services/next_track_prebuffer_io.dart)只为从头到尾的单次播放请求建立[临时副本](../../lib/services/playback_capture.dart)。首段已覆盖整首时无需续传。分段续传须核对强 ETag、区间和总长。首段带有强 ETag 而后段返回不同 ETag 时，中止本次代理响应，避免播放器读到混合版本。传输中写盘积压达到 1 MiB 时最多等待 50 ms，超时就丢弃副本。收齐后由写入任务异步完成末块，播放器无需等待。下载控制器在稳定播放 15 秒且收齐全部字节后，沿用手动下载优先的调度、音频格式校验、独占命名和索引保护。跳播、断流或撤销不会发布残片。直连和不具备复用条件的音源仍沿用原后台下载。

## 播放队列与播放确认

[PlaybackQueue](../../lib/core/playback_queue.dart) 保存来源列表、待播、最近 500 个播放步骤和历史游标。每个步骤记住来源位置，外部临时曲只在作为当前曲时加入展示列表。给系统媒体会话发布队列时再把待播歌曲放到当前项后面。系统选曲使用同一插入规则还原播放步骤。系统通知和小部件按 `MusicAudioHandler.publishedSong` 展示及收藏歌曲，加载中的选曲由播放器界面单独展示。[ShuffleCycle](../../lib/core/shuffle_cycle.dart) 预选下一项，补全只加入新曲目，确认起播后再扣除。

PlayerController 选择目标后先更新界面。引擎成功换源后，[MusicAudioHandler](../../lib/services/music_audio_handler.dart) 记录 `loadedSong`，随即由控制器核对请求序号并从最新队列计算系统列表与索引。已被取代的加载不再发布。单独编辑按已发布的歌曲定位，主动换来源后等待当前请求加载成功，即使两个列表共用同一个歌曲对象。旧曲无法定位时保留原发布。只有来源已就绪、选曲与已加载和已发布歌曲都一致时才能直接续播。

音源、播放请求和意图仍匹配且引擎已起播时才确认步骤。切歌失败保留待播。系统媒体键与外部深链各自保留来源，切歌前和起播前都检查播放限制。进度流不改变队列。来源补全沿用进页请求，退出页面仍然有效，只在点击时的来源列表仍有效时应用。用户单删或清空会取消旧来源的重建，切歌本身不触发整单拉取。

## 系统音频与歌词同步

[PlaybackAudioSession](../../lib/services/playback_audio_session.dart) 管理音频焦点订阅、路由监听、切歌静音和临时降音。两种临时音量共用原音量，静音优先。[AudioRouteMonitor](../../lib/services/audio_route_monitor.dart) 只订阅一次系统断连信号，设备枚举失败时仍能处理该信号；除蓝牙与有线/USB 耳机外，也识别 Android Automotive 车载音频总线（`bus`）与模拟/数字/AUX 线路输出（蓝牙无损封顶仍仅看 A2DP / LE Audio）；Android 遇到 `audio_session` 解码为 `unknown` 的输出设备时，通过 `kgka_music_hl/device` 查询原生 `AudioDeviceInfo.type` 以识别 LE Audio 蓝牙设备。媒体断连使未完成的设备查询失效，连续移除会合并设备标识。通话设备标识与媒体输出标识分开保存。仅 SCO 增删时更新快照，不触发暂停或恢复，也不取消正在进行的媒体断连检查。只有新增的媒体输出经枚举确认才通知重连。PlayerController 结合 [PlaybackGuard](../../lib/services/playback_guard.dart) 判断暂停原因和用户意图，延迟起播前复查对应开关。关闭自动恢复同时撤销被打断的加载请求，后续主动点歌不受影响。永久失焦后手动起播成功才解除自动切歌限制；活跃播放中的曲终顺播（`PlayOrigin.trackTransition`）仍严格拦截断连、用户暂停与强焦点丢失，但不被仅通话蓝牙共存或降音阻断；系统播控操作（`PlayOrigin.systemMedia`，如车机方控/耳机键）在降音期间及活跃播放会话内切歌时同样放行，空闲态收到疑似外放路由的未授权系统起播仍拦截。锁屏和耳机键可直接调用 `MusicAudioHandler.play`，系统来源先通过相同检查，曲终状态下由控制器接管推进下一首或从曲首重播，在引擎稳定播放、请求仍有效时通知控制器结束旧暂停状态并补检期间到达的曲终事件。

[歌词时间定位](../../lib/core/lyric_timeline.dart) 供封面预览与播放器共用。按时间升序寻找不晚于补偿后进度的最后一句，首句前显示首句。播放器用同一进度更新桌面歌词、系统歌词与车载标题。手机与车机点击歌词时由 `PlayerController.lyricSeekTarget` 将歌词时间加上补偿，最早跳到零。逐字行时长优先采用歌词值，缺失时再用下一句起点或曲尾估算。

## 两条跨模块路径

**点歌到出声**　`PlayerController.playSong` 在解析音源时先查询 `DownloadController.localPathFor`。在线歌曲优先使用手动下载，其次检查同曲同音质缓存的路径、大小和格式。没有返回本地路径时再解析网络地址。本地歌曲使用文件路径。切歌期间，旧请求返回时要检查请求序号。音源加载和系统媒体状态由 `MusicAudioHandler` 处理。核对[切歌超时与恢复](../../test/source_change_queue_test.dart)及[音频中断](../../test/audio_interruption_test.dart)。

**音源到歌词**　`PlayerController.loadLyrics` 按歌曲来源选择路径。在线歌曲优先使用有效期 30 天的歌词缓存（含空结果），缺失或过期时请求刷新，下载到本地播放仍保留其线上身份。`SongSource.local` 交给 [LocalLyricsService](../../lib/services/local_lyrics_service.dart) 查找同名 LRC、内嵌歌词及在线匹配。切歌后返回的歌词须与当前歌曲对应。修改定位时同时核对[本地歌词](../../test/local_lyrics_test.dart)及[播放页交互](../../test/player_interaction_test.dart)。

**失败与重载**　选曲决定歌词会话，切音质只替换音源请求。同一步骤尚未装入时可沿用在途请求或暂存结果，首次成功装入前取词已失败且无可用缓存才补取一次。换曲或换来源后，旧会话不能写回。有效加载回调同时读取队列和已就绪的当前句，`MusicAudioHandler` 发布媒体项时保留队列曲名。重载定位完成前，各歌词输出按目标进度计算。[系统歌词](../../lib/services/super_lyric_service.dart)等候注册期间只允许最新有效的输出，暂停、切歌或销毁撤销待发内容。见[恢复回归](../../test/playback_lyrics_recovery_test.dart)。

## 网络与存储边界

全量接口路径、重试与外部服务契约见[接口契约](../api/contracts.md)；全量 `SharedPreferences` 键、文件目录与清理范围见[存储与平台矩阵](storage-and-platforms.md)。

- [ApiClient](../../lib/core/api_client.dart) 的站内请求按登录状态附加会话信息，扫码、手机号登录与凭证刷新的候选请求独立传递并回收候选会话头，确认提交前不改写全局活跃会话；外部 `getRaw` 和 `getRawEnvelope` 不自动附加站内会话，也不更新它。普通请求会提取非空的 `data`，需要外层状态或分页字段时使用保留外层结构的方法。默认请求遇到 5xx 或 `ClientException` 最多重试两次。歌单创建、收藏、删除和增删曲目统一走 `MusicApi._writePlaylist`，通过 `postEnvelope(retry: false)` 保留外层与内层状态，禁止自动重发。确认删除后从当前账号的列表和缓存移除，避免最后一项被空列表保护逻辑恢复。
- [MusicApi](../../lib/services/music_api.dart) 统一校验[用户歌单摘要与曲目响应](../api/contracts.md#24-歌单读取导出与写入)的内外层状态和列表结构。全量读取在发布前核对各页可用版本和必要的首页复查。首批可播放行单独交给详情页，预览不能代替完整结果。`AuthController` 只用有效结果更新空计数、摘要和喜欢，导入面板取得全量曲目后才交给匹配与写入服务。
- [导入面板](../../lib/ui/widgets/import_playlist_sheet.dart)等待会话核对，账号 ID 缺失时先尝试补齐。确认目标后按全局 ID 读取完整曲目，交给[导入服务](../../lib/services/playlist_import_service.dart)匹配。服务按小写 hash 排除目标已有和本批已提交的歌曲，使用账号内 `listId` 逐首添加。
- 等待读取或搜索时可立即停止，已经提交的写入等本首结束后计入本批结果。退出或切号后不再继续提交，旧结果不能更新新账号。重开面板或重启后主动导入会重新读取目标，不保存跨批次回执。见[停止与重开回归](../../test/playlist_import_reopen_test.dart)和[重启验收](../testing/acceptance.md#停止导入后重启)。
- [AuthController](../../lib/controllers/auth_controller.dart) 用账号代数、摘要版本与喜欢状态版本判断请求是否仍有效。主动刷新和导入刷新按次返回 `LibraryRefreshIssue`，创建、收藏与添加入口使用 `PlaylistWriteResult` 分开传递写入错误、创建 ID 和刷新失败。页面只展示本次操作的反馈，后台恢复不弹提示。见[刷新回归](../../test/playlist_refresh_test.dart)。
- `AuthController.deleteOrUncollectPlaylist` 按次返回 `PlaylistRemoval` 和本次错误。[「我的」](../../lib/ui/pages/library_page.dart)按回执逐项计数，[详情页](../../lib/ui/pages/playlist_detail_page.dart)只在发起操作的页面仍处于前台且收到确认时返回。操作序号决定谁能更新全局 `errorMessage`。若刷新已接管结束通知，控制器在确认删除后单独通知列表，即使详情页已关闭也能更新。有有效 UID 时，歌单详情和完整曲目缓存按账号隔离。逐个清理前复核会话代数。见[删除与刷新回归](../../test/playlist_delete_test.dart)。
- [歌单详情页](../../lib/ui/pages/playlist_detail_page.dart)同页复用进行中的曲目读取。不同页面同时刷新同一歌单时，`AuthController` 只允许该 ID 最近发起的在途读取写入详情和完整曲目缓存。较新读取失败、编辑使缓存失效或切号时，旧请求也不能补写。曲目完成后才等待详情落盘，点歌及来源补全无需等待详情。
- [CacheService](../../lib/services/cache_service.dart) 优先使用 [FileCacheStore](../../lib/services/file_cache_store.dart)，兼容旧首选项中的数据。清除用户缓存与清除全部数据缓存范围不同。队列快照和进度单独使用 `playback_state` 命名空间，仍可读取旧首选项。变更持久化格式时检查[历史格式及进度归属](../../test/playback_state_test.dart)。
- [PlaybackStateStore](../../lib/services/playback_state_store.dart) 按调用顺序保存队列。只保留上一次来源列表的浅拷贝和对应 JSON。歌曲对象和顺序不变时，切歌只重新编码当前曲、模式、导航和来源信息，仍写入完整快照。替换歌曲或调整顺序会重新编码。原生端对至少 500 首的来源使用 `compute` 编码，读取长度达到 128 × 1024 个 UTF-16 码元的快照或旧队列时也在后台解析。普通数据缓存采用相同的长度阈值，只把 JSON 解析交给后台，业务回调仍在调用端执行。
- [歌曲模型](../../lib/models/music_models.dart) 同时涉及接口数据、缓存和本地文件。线上音源的歌曲标识、歌单内的曲目标识和本地路径各有用途。修改其中一个字段时，检查导入、队列恢复、移除歌曲和离线查找的读取方。

## 平台接入与依赖例外

仓库按页面、控制器、服务、基础库组织。实际调用还包括以下路径，评估影响时不能只沿目录层次查找。全部 MethodChannel 契约与六平台支持状态见[存储与平台矩阵](storage-and-platforms.md)。

- Android 的 `kgka://` 由 `KaMusicEnginePlugin` 从 Activity 接收，通过 `getInitialLink` 或 `onDeepLink` 交给 [DeepLinkService](../../lib/services/deep_link_service.dart)。[清单](../../android/app/src/main/AndroidManifest.xml)在 Activity 上关闭 Flutter 默认深链导航，避免同一 Intent 再次改变页面栈。打开播放页的请求经 `AppEvents` 交给 `AppShell`，冷启动时可挂起等待消费。[WidgetSyncService](../../lib/services/widget_sync_service.dart) 反向监听播放与会话状态，把快照发给 Android 小部件。
- Android [MainActivity.kt](../../android/app/src/main/kotlin/com/hoilai/mm/music/MainActivity.kt) 向共享引擎注册 [KaMusicEnginePlugin](../../android/app/src/main/kotlin/com/hoilai/mm/music/KaMusicEnginePlugin.kt)。插件随引擎管理通道，Activity 重建时重新绑定窗口、深链和权限监听。媒体库查询由控制器发起，本地封面组件也使用 `local_music` 通道。更改通道名或参数要核对原生接收端和所有 Dart 调用方。[小部件通道测试](../../test/widget_sync_service_test.dart)检查通道名，设备上的实际刷新另需验证。
- Windows [LocalPlaybackPath](../../lib/services/local_playback_path.dart) 为非 ASCII 路径尝试[原生短路径](../../windows/runner/short_path.cpp)和临时别名。Android 的文件权限与 Windows 的路径兼容要分开验收。其他平台的能力以对应实现和运行证据为准。

## 后续改动建议

1. 页面保留短期交互状态。跨页面、设备或重启后仍需一致的规则，优先放到现有状态持有者。新增入口复用相同命令和结果，避免各自判断写入是否成功。
2. 调整异步流程时先说明哪次请求有效、何时取消、过期结果能否写入磁盘，以及用户如何恢复。优先用现有入口编写能观察这些结果的测试。
3. 拆分模块前先固定现有行为，再按可以独立验证的职责迁移。涉及共享标识、接口或存储契约的长期取舍，按[决策记录示例](decisions/0001-download-ownership.md)保留依据、限制和重评条件。
