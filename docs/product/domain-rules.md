# 其他业务域交互与规则

本文档补充[播放、下载与本地音乐规则](music-flows.md)之外的全站业务规则，覆盖账号与 VIP、双源搜索与播放降级、发现与内容浏览、跨平台歌单导入导出，以及外设和扩展功能。所有行为均对应当前源码实现；与界面文案或预期存在偏差处会明确标出。

接口路径、重试与解包规则见[接口契约](../api/contracts.md)；本地存储键、清理范围与平台能力差异见[存储与平台矩阵](../architecture/storage-and-platforms.md)。

## 1. 账号、会话与 VIP

核心实现：[AuthController](../../lib/controllers/auth_controller.dart)、[登录页](../../lib/ui/pages/login_page.dart)、[会员中心](../../lib/ui/pages/vip_info_page.dart)、[VIP 自动签到任务](../../lib/services/vip_background_task.dart)。

### 1.1 登录方式与会话恢复

应用仅支持酷狗账号的两种登录方式（不支持密码或手动 Cookie 登录）：

| 登录方式 | 入口与流程 | 关键规则与边界 |
| --- | --- | --- |
| 手机号短信登录 | 输入手机号获取验证码后提交 | 手机号剥离非数字后校验 `^\d{11}$`；发送冷却 60 秒；验证码剥离非数字且上限 8 位。若后端返回多账号绑定，弹出选号面板带上 `userId` 重新提交 |
| 酷狗 App 扫码登录 | 切至扫码页签拉取二维码，每 2 秒轮询一次 | 状态 `0`=过期停止轮询，`1`=待扫，`2`=待确认，`4` 且 `token` 非空=成功。扫码结果不含 `t1`，登录成功后自动调 `/login/token` 补齐 `t1`（失败时保留原 `token` 降级运行） |

- **自定义 API 入口**：登录页右上角可修改默认 API 地址（写入本地偏好，重启后生效）。
- **会话有效性**：本地 `token` 或 `sessionId` 任一非空即视为可恢复会话。
- **启动恢复与防串号**：启动时有明确账号 ID 才提前展示本地资料、VIP、歌单与喜欢状态。歌单写入等待 `/login/token` 核对，返回后只补齐缺失、过期或曲数不符的数据。若刷新返回的 `userId` 与本地持久化的 `userId` 均有效但不一致，立即清空本地会话退出登录以防串号；刷新遇到网络异常则继续沿用本地旧会话。
- **并发与退出隔离**：登录切号与退出登录递增代数锁（`_likeSessionGeneration` / `_likedStateRevision`），阻断在途异步请求回写新会话状态。退出登录无论远端登出请求是否成功，都在 `finally` 中清空本地会话、偏好键与用户缓存。

### 1.2 用户歌单分类、防闪空与收藏同步

- 「同步个人信息」只更新资料。资料和会员展示缓存各保留 24 小时，签到成功会更新会员信息。「我的」下拉刷新歌单和喜欢，启动时可复用 30 分钟内的歌单摘要，旧格式摘要只作展示。导入结束仅清除目标歌单详情缓存并更新歌单摘要。
- 歌单和专辑详情中，完整曲目缓存可复用 24 小时。摘要曲数发生变化、旧缓存没有完整标记、编辑后缓存失效或用户下拉时重新获取。按相同曲数在其他设备换歌可能不会立即反映，下拉即可同步。网络刷新失败保留原列表。

- **全量翻页**：拉取用户歌单每页 100 条，最多翻 10 页，按歌单 ID 去重；遇空页、不足一页或本页无新增项即停止。
- **歌单分组规则**：
  - **我喜欢**：`isDefault == 2` 或标题为 `我喜欢`。
  - **收藏专辑**：非我喜欢，且 `sourceGlobalId` 为空。
  - **自建歌单**：非收藏专辑，优先按 `type == 0`（自建）/ `type == 1`（收藏），其次按 `isDefault == 0 || 1`，最后比对 `creatorUserId == currentUserId`。
  - **收藏歌单**：其余非我喜欢、非收藏专辑、非自建的条目。
- **防接口闪空保护**：刷新用户歌单若返回空列表，累计空响应计数；连续空次数 `< 2` 且本地有缓存时回退旧缓存，连续 2 次为空才清空缓存。用户主动删除歌单时绕过该保护，直接更新列表与缓存并失效对应歌单详情缓存。
- **喜欢 / 取消喜欢**：仅 `SongSource.kugou` 支持，单曲防重入并先做乐观更新。取消喜欢需传入歌单内 `fileid`（区别于 `mixsongid`），按「调用方传入曲目 → 本地缓存映射 → 拉取我喜欢全量歌单查找」顺序获取。

### 1.3 VIP 判定与每日自动签到

- **状态展示优先级**：豪华 VIP > 概念版 VIP > 畅听 VIP > 暂未开通 VIP。到期时间优先取激活中的 `concept` 业务线到期时间。
- **自动签到与升级**（[VipBackgroundTask](../../lib/services/vip_background_task.dart)）：
  - 默认开启，按 `<userId|sessionId|token>@YYYY-MM-DD` 做单日幂等；会话恢复、登录成功及开启开关时自动调度，会员中心页可点击强制执行（`force: true`）。
  - 执行流先查领取记录：当日无记录时，先领畅听 VIP（`dailyVip`），**等待 1 秒**后再调 `upgradeVipReward` 升级概念版 VIP；当日已领但仍为 `tvip`（或强制执行）时直接调用升级接口；当日已是概念版 VIP 则直接标记完成并刷新 VIP 信息。非强制模式下前置查询失败不写完成键，允许下次重试。

---

## 2. 双源搜索、音源解析与播放控制规则

核心实现：[搜索页](../../lib/ui/pages/search_page.dart)、[PlayerController](../../lib/controllers/player_controller.dart)、[ShuffleCycle](../../lib/core/shuffle_cycle.dart)、[MusicApi](../../lib/services/music_api.dart)。

### 2.1 搜索与双源差异

- **搜索范围**：支持单曲（酷狗 / 网易云双源切换）与专辑（仅酷狗源支持，切至专辑时隐藏源切换条）。已有搜索结果时切换类型或音源自动以当前关键词重搜。
- **联想与竞态**：输入防抖 300ms 请求搜索建议；输入变更后立即退出结果态并回显联想列表。正式搜索使用递增序号，回调同时核对序号、关键词、当前输入框文本、类型与音源，过期结果直接丢弃。清空输入立即作废在途请求。
- **结果与失败**　仅合法空列表或明确的零计数显示歌曲或专辑的无结果提示。连接失败、超时、拒绝请求和服务异常提供重试，保留关键词、类型与音源。编辑后再改回原词也会丢弃此前的响应。记录历史失败不清空有效结果。
- **热搜与历史**：热搜默认强制展示（车机横屏最多 3 列并排，普通布局分页展示）；搜索历史上限 20 条、按时间倒序去重置顶，仅在搜索成功后写入。
- **网易云曲目限制**：搜索结果中网易云歌曲不提供收藏按钮、不支持跳转歌手详情页，播放页不支持高潮片段预览（`/song/climax` 仅对酷狗曲目调用）。

### 2.2 音源解析优先级与音质降级

`PlayerController` 按以下顺序决定实际播放源：

1. **可用本地下载或同音质播放缓存**（见[离线源规则](music-flows.md#local-03-离线源和删除边界)）。
2. **本地歌曲**（`SongSource.local`）：直接使用本地路径/URI。
3. **酷狗云盘歌曲**（`isCloudDrive`）：请求云盘直链，不走音质降级。
4. **网易云歌曲**（`SongSource.netease`）：走独立代理与严格校验（见下）。
5. **酷狗在线曲库**：按当前音质档位（标准 `128K` / 高品 `320K` / 无损 `FLAC`）请求在线地址。

- **酷狗自动音质降级**　播放与恢复预加载从当前档位沿 `lossless → high → standard` 逐级解析。空地址或异常时才尝试下一档，每档最多解析一次。切歌后旧请求不再继续降档。播放缓存按取链成功的档位写入，用户偏好保持不变。手动切换音质重载当前歌曲时不触发降级。
- **网易云音源校验与试听拦截**：
  - 统一请求 `https://wyy.music.api.hoilai.cn/song/url`，核对返回 `id` 与请求一致、URL 属于网易云可信 CDN 域名白名单（`.music.126.net` / `.music.127.net` / `.126.net` / `.127.net`），并将 `http://` 自动升级为 `https://`。
  - 只要 `freeTrialInfo` 中 `fragmentType != 0`、`start > 0` 或 `end > 0`，即判定为 VIP/试听片段并拒绝播放，给出不可播提示。
- **切歌串行与防卡死**：切歌、恢复队列和切换音质通过串行队列排队，单轮总超时 90 秒；底层加载超时时自动重建音频引擎并重试一次。网络播放稳定 15 秒后触发后台播放缓存。

### 2.3 私人 FM、定时、倍速与启动自播

- **私人 FM**：固定红心电台模式，推荐曲取链仅传 hash。临时点播走曲目本身的取链规则。模式切换禁用，与普通队列共用[点播优先级](music-flows.md#queue-01-下一首播放与队列编辑)。到达队尾自动播完或手动下一首时续杯，过滤当前曲后最多追加 5 首；若过滤后为空则无参重试一次。播放其他队列自动退出私人 FM。
- **随机循环**（[ShuffleCycle](../../lib/core/shuffle_cycle.dart)）：抽取轮次与[实际播放历史](../../lib/core/playback_queue.dart)分开，点播和回退不会重洗整轮；一轮播完重新洗牌时，若队首与当前曲相同则自动交换，避免跨轮连播同一首。
- **睡眠定时**：支持「到点立即暂停」与「播完当前曲再暂停」两种模式；到点暂停记录为完成态暂停，不触发来电或路由自动恢复。
- **倍速播放**：范围 `0.5x ~ 3.0x`，默认 `1.0x`。
- **启动自播互斥**：「启动自动播放推荐歌单」与「恢复上次播放列表」严格互斥，开启其一自动关闭另一项。
- **听歌统计与上报**：每 15 秒累计本地听歌时长（满 1 秒即落盘，与登录态无关）；服务端听歌时长同步每满 **5 分钟**上报一次（先拉取服务端当前累计秒数作单调递增基线，再上报增量 300 秒）。设置页与上报逻辑共用 `PlayerController.listenTimeReportInterval`。

---

## 3. 发现、内容浏览与评论

| 页面模块 | 数据加载与分页 | 缓存与失败兜底 |
| --- | --- | --- |
| [首页](../../lib/ui/pages/home_page.dart) | 并发拉取每日推荐、推荐歌单、新碟、热门歌曲/专辑与推荐歌单卡片；另预加载私人 FM 与短视频热门电台（点击播放时强制重拉） | 同一账号在当天 30 分钟内复用内存或磁盘推荐，过期、跨天或下拉时刷新；无缓存显示骨架屏，失败提供重试。进程内仅触发一次推荐自播（Windows 延迟 300ms 避开 WinRT COM 竞态） |
| [排行榜](../../lib/ui/pages/rank_page.dart) | 先拉榜单目录，切换榜单带请求序号防乱序，单次拉取最多 500 首（不分页） | 无磁盘缓存；播放时记录 `QueueOrigin.rank` 供重启重建队列 |
| [电台](../../lib/ui/pages/radio_page.dart) | 并发拉推荐电台与分类电台，批量补齐缺失封面；点击电台加锁串行拉曲 | 进程会话级内存缓存（下拉刷新清空）；曲目为空时回退预览曲目 |
| [云盘](../../lib/ui/pages/cloud_drive_page.dart) | 每页 50 首，距底 `< 520px` 自动翻页；顶部展示已用/总容量 | 无磁盘缓存；支持首屏与底部加载更多独立重试 |
| [新碟上架](../../lib/ui/pages/album_shop_page.dart) | 复用首页首屏数据，从第 2 页起距底 `< 500px` 翻页（每页 30 张） | 普通 2 列，车机横屏自适应 2~5 列；详情复用歌单详情页 |
| [歌手详情](../../lib/ui/pages/artist_detail_page.dart) / [全部专辑](../../lib/ui/pages/artist_albums_page.dart) | 缺歌手 ID 时先用歌手名搜索 10 首歌曲反查 ID；热门歌曲每页 30 首、专辑每页 30 张（按 ID 去重） | 全部专辑带代数锁防刷新竞态，按屏宽响应式 3~7 列 |
| [歌曲详情](../../lib/ui/pages/song_detail_page.dart) | 仅酷狗歌曲且缺专辑名、发行日或时长时补调详情接口并合并字段 | 失败静默保留已有字段；支持一键复制歌曲 ID / Hash / 专辑 ID |
| [评论页](../../lib/ui/pages/comment_page.dart) | 酷狗需 `hash`、网易云需 `albumAudioId ?? id`，本地歌曲不支持。每页 20 条、底部显式翻页，仅构建当前页签 | 单请求超时 12 秒；翻页失败保留旧列表并在底部提示重试。酷狗支持热门/最新及楼层回复无限滚动与最多 6 张配图预览；网易云支持热门（不分页）/全部，受限于 weapi 不拉楼层回复列表，若 `total > 0` 且列表为空按风控报错 |

---

## 4. 跨平台歌单导入、导出与管理

核心实现：[PlaylistImportService](../../lib/services/playlist_import_service.dart)、[QqPlaylistService](../../lib/services/qq_playlist_service.dart)、[LocalSongIdentity](../../lib/services/local_song_matcher.dart)、[playlist_export.dart](../../lib/services/playlist_export.dart)、[导入面板](../../lib/ui/widgets/import_playlist_sheet.dart)。

### 4.1 外部歌单解析与匹配规则

- **来源分流**（总解析超时 2 分钟）：
  - **QQ 音乐链接**：客户端直连，最多跟踪 6 跳 `y.qq.com` 域内重定向提取歌单 ID，再按每页 100 首、上限 100 页（10,000 首）分页读取公开歌单（不附带酷狗会话）。
  - **网易云及其他链接**：提交后端 `/playlist/external/parse` 解析。
  - 若目标歌单为空或私密则报错；若原始总数大于实际可读数，界面提示部分歌曲不可读取。
- **曲库匹配规则**（单曲搜索 20 条，单次超时 20 秒）：
  - 仅匹配 `SongSource.kugou` 且 `hash` 非空的候选。
  - **标题归一化精确相等**（忽略大小写、空白与常见标点，保留 Live/伴奏/Remix 等版本字样）。
  - **歌手包含**：候选曲目歌手集须包含来源曲目全部已知歌手。
  - **时长容差**：已知歌手时 `|Δ| <= 8 秒`；未知歌手时双方均须有时长且 `|Δ| <= 3 秒`。多首符合时按时长差升序取最优。
  - 仅含歌名（无歌手且无时长）的旧网易云条目按歌名小写精确匹配。
- **去重、写入与中断恢复**：
  - 导入前拉取目标自建歌单全量曲目（超时 30 秒），以 `hash.toLowerCase()` 去重；新建歌单后通过刷新前后的 `listId` 差集定位新建歌单。
  - 写歌单接口逐首提交且**不设超时**，避免客户端超时误重试造成重复写入。
  - 导入中锁定弹窗防误关闭；点击「停止导入」在当前单曲完成后终止。完成后分别列出新增、已存在、未匹配、请求失败和写入待确认。结果不明的曲目不计为失败或成功，同批遇到相同 hash 也不再写入。先刷新核对，重新导入时再读取目标歌单去重。

### 4.2 歌单排序、导出与分享

- **排序**：[我的页](../../lib/ui/pages/library_page.dart)支持按默认、名称（[PinyinUtils](../../lib/core/pinyin_utils.dart) 拼音排序）、歌曲数降序排序；[歌单详情页](../../lib/ui/pages/playlist_detail_page.dart)支持页内筛选与按默认/歌名/歌手/专辑排序。
- **导出 TXT**：拉取完整曲目列表后保存 UTF-8 TSV（`\r\n` 换行），表头为 `序号\t歌名\t歌手\t时长`，文件名清洗非法字符并截断至 60 字符（`歌单 - <标题>.txt`）。
- **复制分享**：将标题、副标题、曲数与 `序号. 歌名 - 歌手` 清单复制到剪贴板。

---

## 5. 扩展能力与周边模块

| 模块 | 入口与核心文件 | 关键业务规则与边界 |
| --- | --- | --- |
| Deep Link | [DeepLinkService](../../lib/services/deep_link_service.dart) | 仅响应 `kgka://`：`play`（搜酷狗首曲，经外部链接防外放检查）、`control`（`play`/`pause`/`toggle`/`next`/`prev`）、`player`（拉起播放页）、`favorite`（冷启动最多轮询 5 秒等待队列与登录恢复后切换喜欢）。`kgka://search?keyword=...` 在登录恢复后打开搜索结果，不触发播放。无关键词时打开搜索输入页 |
| 桌面小部件 | [WidgetSyncService](../../lib/services/widget_sync_service.dart) | 监听播放与登录状态，120ms 防抖推送，播放中每 15 秒补推进度；封面按曲目独立临时文件写入并清理旧图，单曲下载失败不再重试 |
| 桌面歌词 | [DesktopLyricsService](../../lib/services/desktop_lyrics_service.dart) / [设置页](../../lib/ui/pages/desktop_lyrics_settings_page.dart) | 仅 Android；开启前校验悬浮窗权限，无权限自动回退并跳转授权。满足「开关开 + (设置预览中 或 有曲且应用在后台且未被本次手动关闭)」时展示；回到前台重置手动关闭标记。开启位置锁定时强制开启触摸穿透 |
| 蓝牙歌词 / SuperLyric | [BluetoothLyricsService](../../lib/services/bluetooth_lyrics_service.dart) / [SuperLyricService](../../lib/services/super_lyric_service.dart) | 仅 Android；蓝牙歌词广播并可选同步至 AVRCP 标题（关闭时发空歌词清残留；回前台 300ms 及路由变化 0/900ms 补发）。SuperLyric 对接 Xposed API，发送逐字绝对时间戳，暂停或无歌词发停止信号 |
| 音效与均衡器 | [AudioEffectsService](../../lib/services/audio_effects_service.dart) | 仅 Android；随 `androidAudioSessionId` 自动绑定。10 段均衡器（`-1200 ~ +1200 mB`）含 7 个预设，手动微调切自定义，硬件频段数不一致时线性重采样；另含低音增强（`0 ~ 1.0`）与音量均衡 |
| 应用内更新 | [AppUpdateService](../../lib/services/app_update_service.dart) / [关于页](../../lib/ui/pages/about_page.dart) | 仅 Android；首页启动自动检查，强制更新弹窗不可关闭，非强制展示可关闭横幅。版本号提取数字与 `AppConfig.appVersionCode` 比较，点击下载拉起外部浏览器，无内置安装器 |
| 历史与统计 | [PlaybackHistoryService](../../lib/services/playback_history_service.dart) / [PlaybackStatsService](../../lib/services/playback_stats_service.dart) | 播放历史按 hash 去重置顶，上限 500 首（默认查前 100 首）；统计串行写盘防并发覆盖，展示累计次数、时长与 Top 10 歌手/歌曲 |
| 主题与车机模式 | [ThemeController](../../lib/controllers/theme_controller.dart) / [外观设置](../../lib/ui/pages/appearance_settings_page.dart) | 跟随系统/浅/深 3 模式 + 8 种子色 + 自定义背景图（复制到应用文档目录防清理，透明度 `0 ~ 0.8`）。全局界面字体内置 HarmonyOS Sans SC（400/500/700/900），在「关于」页标注字体许可；首次安装按设备是否为车机自动设车机模式默认值；仅平板、开启横屏或车机模式解锁横屏，其余锁定竖屏 |
| 节奏音游 | [RhythmGamePage](../../lib/ui/pages/rhythm_game/rhythm_game_page.dart) / [RhythmBeatEngine](../../lib/ui/pages/rhythm_game/rhythm_beat_engine.dart) | 设置页开关默认关闭。按 `hash ^ title` 确定性生成 BPM 120~138 谱面与 24 频段模拟频谱（非真实 FFT），中途进入忽略已过音符。全屏点击按时间窗口判定（≤60ms 完美 / ≤130ms 优秀 / ≤200ms 良好 / >220ms 空点或失误），满能量触发 8 秒 2 倍 Fever，距曲尾 500ms 结算评级 S~D。长键跟踪按下的手指，提前松手或被系统取消记失误，其他手指不能接管。按到尾端才获得完成奖励 |
| 运行日志 | [LogService](../../lib/services/log_service.dart) / [日志页](../../lib/ui/pages/log_viewer_page.dart) | 内存上限 1000 条，磁盘按天 `app_YYYYMMDD.log` 落盘，单文件超 5MB 滚动，启动清理 7 天前文件；支持 5 类筛选、复制（无筛选截断最近 2000 行）与导出 `.txt` |
