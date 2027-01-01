# 全站接口与外部依赖契约

本文档登记客户端**实际调用**的全部网络接口与外部服务，补充根目录 [api.json](../../api.json)（酷狗后端完整 OpenAPI 导出，共 151 个路径，仅 51 个含响应结构，其中 97 个客户端未使用）缺少的业务映射、重试/缓存策略及多源外部依赖说明。

业务流与页面交互见[播放、下载与本地音乐规则](../product/music-flows.md)和[其他业务域规则](../product/domain-rules.md)；缓存与存储键见[存储与平台矩阵](../architecture/storage-and-platforms.md)。

## 1. 通用网络层约定（`AppConfig` 与 `ApiClient`）

核心文件：[AppConfig](../../lib/config/app_config.dart)、[ApiClient](../../lib/core/api_client.dart)。

### 1.1 服务地址与优先级

| 服务源 | 地址来源 | 是否受自定义 API 影响 | 说明 |
| --- | --- | --- | --- |
| 酷狗主站 API（**KG**） | `settings.custom_api_base_url` > `--dart-define=KA_MUSIC_API_BASE_URL` > `https://music.api.hoilai.cn` | 是（保存后新请求读取新地址，界面提示重启） | 登录、歌单、搜索、推荐、音源、歌词、更新 |
| 网易云代理（**WYY**） | `AppConfig.neteaseApi` 固定指向 `https://wyy.music.api.hoilai.cn`（[MusicApi](../../lib/services/music_api.dart)、[CoverService](../../lib/services/cover_service.dart)） | **否** | 网易云搜歌、详情补封面、取链、歌词 |
| QQ 音乐直连（**QQ**） | `y.qq.com` / `https://u.y.qq.com/cgi-bin/musicu.fcg` | 否 | 公开歌单跨平台导入 |
| 酷狗评论直连 | `http://m.comment.service.kugou.com` / `http://comment.service.kugou.com` | 否 | 歌曲评论与楼层回复（明文 HTTP） |
| 网易云评论与图片 CDN | `https://music.163.com` / `*.music.126.net` | 否 | 网易云评论直连与封面图加载 |

### 1.2 请求头、会话与重试策略

- **站内请求头**（`get`、`getEnvelope`、`post`、`postEnvelope`）：默认带 `Accept: application/json`、`Content-Type: application/json`。有 `token` 时写 `X-Kg-Session-Id: <token>`；有 `t1` 时写 `t1: <t1>`；有 `sessionId` 时写 `X-Kg-Session-Id: <sessionId>`（覆盖 `token`）。响应含 `x-kg-session-id` 头时自动更新内存会话。清除会话后旧请求不能再回写该头或继续重试。
- **站外请求**（`getRaw`、`getRawEnvelope`）：不附带酷狗鉴权头，不更新站内会话。
- **解包约定**：`get` / `post` / `getRaw` 自动解包顶层 `data`（当 `data != null`）；需要外层状态码、错误码或分页总数时使用 `getEnvelope` / `postEnvelope` / `getRawEnvelope`。非 2xx 抛 `ApiException`；空响应返回 `null`；非 JSON 文本原样返回字符串。
- **重试约定**：默认在 HTTP `>= 500` 或 `http.ClientException` 时退避重试 2 次（分别等待 500ms、1000ms，每次另加 0–149ms 随机延迟）；4xx、`FormatException`、`TimeoutException` 不重试。**所有歌单写接口强制 `postEnvelope(retry: false)` 禁用重试**。
- **请求时限**　普通请求每次尝试默认 15 秒，包含读取响应体。到期后主动取消传输，提示超时，不追加重试。外部歌单解析保留 2 分钟时限。非幂等歌单写入保持 `retry: false` 禁用自动重试，并施加 75 秒硬超时上限；超时后主动中止传输并抛出 `PlaylistWriteUnconfirmed`，避免半开连接永久挂起。业务层可另设更短的等待时限。

---

## 2. 酷狗主站已用接口（`MusicApi`）

[MusicApi](../../lib/services/music_api.dart) 实际使用 **65 个**酷狗主站路径（54 GET / 11 POST），全部可与 [api.json](../../api.json) 路径及方法对应。`MusicApi` 本身不直接持有缓存，SWR/TTL 缓存由调用方管理。搜索、发现与详情类接口可能以 HTTP 200 返回失败对象，`MusicApi` 统一核对 `status`/`code`/`error_code` 后抛出 `ApiException`，不把失败当成零结果。

### 2.1 认证、账号与 VIP

| 方法 | 请求 | 路径 | 关键参数 | 重试 | 响应判定与调用方缓存 | 主要调用方 |
| --- | --- | --- | --- | --- | --- | --- |
| `sendLoginCode` | POST | `/captcha/sent` | query: `mobile` | 2 | `status == 1` | [AuthController](../../lib/controllers/auth_controller.dart) |
| `loginWithPhone` | POST | `/login/cellphone` | body: `mobile`, `code`, `userId?` | 2 | `error_code == 34175` 或 `requiresUserSelection` 返回多账号选单；否则校验 `status == 1` | [AuthController](../../lib/controllers/auth_controller.dart) |
| `refreshToken` | POST | `/login/token` | query: `token?`, `userid?` | 2 | 要求返回非空 `token`。扫码登录和恢复会话均核对有效账号 ID。若不一致，扫码登录丢弃候选凭据，恢复时清空失效会话 | [AuthController](../../lib/controllers/auth_controller.dart) |
| `logout` | POST | `/login/logout` | — | 2 | 校验 HTTP 2xx；调用方清理用户缓存 | [AuthController](../../lib/controllers/auth_controller.dart) |
| `getQrCode` | GET | `/login/qr/key` | — | 2 | 解析 `QrCodeInfo` | [LoginPage](../../lib/ui/pages/login_page.dart) |
| `checkQrStatus` | GET | `/login/qr/check` | query: `key` | 2 | 解析 `QrCheckResult`（状态 0/1/2/4） | [LoginPage](../../lib/ui/pages/login_page.dart) |
| `registerDevice` / `ensureDeviceRegistered` | GET | `/register/dev` | — | 2 | 按当前会话向服务端初始化酷狗设备标识 `dfid`；同会话进程内注册成功后去重，失败返回 `false` 不阻断登录或签到 | [AuthController](../../lib/controllers/auth_controller.dart)、[VipBackgroundTask](../../lib/services/vip_background_task.dart) |
| `userDetail` | GET | `/user/detail` | — | 2 | 缓存 `cache_user_<uid>`（TTL 24h） | [AuthController](../../lib/controllers/auth_controller.dart) |
| `vipDetail` | GET | `/user/vip/detail` | — | 2 | 缓存 `cache_vip_<uid>`（TTL 24h） | [AuthController](../../lib/controllers/auth_controller.dart)、[VipInfoPage](../../lib/ui/pages/vip_info_page.dart) |
| `vipReceiveHistory` | GET | `/youth/month/vip/record` | — | 2 | 调用方核对 `status == 1`，识别 `error_code == 20028` 安全验证拦截 | [VipBackgroundTask](../../lib/services/vip_background_task.dart)、[VipInfoPage](../../lib/ui/pages/vip_info_page.dart) |
| `dailyVip` | GET | `/youth/day/vip` | — | 2 | 调用方先保底注册设备，核对 `status == 1`；兼容后端以 HTTP 400 或 HTTP 200 返回的 `error_code == 20028` 并切入手动验证回退提示 | [VipBackgroundTask](../../lib/services/vip_background_task.dart) |
| `upgradeVipReward` | GET | `/youth/day/vip/upgrade` | — | 2 | 调用方核对 `status == 1`；首次领取畅听 VIP 后或待升级畅听 VIP 时遇 `20028` 均转入手动验证回退且不写当日完成键（前者仍通知刷新已到账的畅听 VIP 状态） | [VipBackgroundTask](../../lib/services/vip_background_task.dart) |
| `latestListenSongs` | POST | `/lastest/songs/listen` | query: `pagesize` | 2 | 读取 `data` 作为无本地队列时的兜底，退出登录后丢弃在途响应 | [main.dart](../../lib/main.dart) |
| `listeningGradeSeconds` / `reportListeningTime` | POST (Envelope) | `/listen/timeadd` | 查询无参；上报 `d_sec`, `diff_sec` | 0 | 查询和上报各限时 10 秒。只为当前已识别账号上报，查询期间切号则不发出写请求。失败后播放器延后下次同步。拒绝空值、`status == 0` / `>= 400`、`error_code != 0` | [PlayerController](../../lib/controllers/player_controller.dart) |
| `latestAppVersion` | GET | `/mobile/app/versions/latest` | query: `platform`（`android`/`ios`/`hm`） | 2 | 解析 `AppVersionInfo` | [AppUpdateService](../../lib/services/app_update_service.dart) |

### 2.2 发现、推荐、榜单与电台

| 方法 | 请求 | 路径 | 关键参数 | 缓存与调用方 |
| --- | --- | --- | --- | --- |
| `dailyRecommend` | GET | `/recommend/songs` | — | [首页](../../lib/ui/pages/home_page.dart)收到后可点播。完整推荐共用 `cache_home`，同账号、本地当天且不足 30 分钟可复用 |
| `recommendedPlaylists` | GET | `/top/playlist` | `category_id`, `page` | 同上（`cache_home`） |
| `topSongs` | GET | `/top/song` | `type`(21608), `page` | 同上（`cache_home`） |
| `topAlbums` | GET | `/top/album` | `page`, `pagesize`（首页取 10） | 首页「新碟上架」，对应 `cache_home` 的 `payload.topAlbums` |
| `recommendedSongCards` | GET × 6 | `/top/card` | `card_id` (`1..6`) | 同上（单卡片失败静默忽略） |
| `albumShop` | GET（保留外层） | `/album/shop` | `page`, `pagesize`（默认 30） | `cache_home` 的 `payload.albums` 提供车机私人 FM 后备封面。[专辑商店页](../../lib/ui/pages/album_shop_page.dart)独立翻页，无缓存 |
| `personalFm` | GET | `/personal/fm` | `mode`, `songPoolId`；FM 推荐曲续杯附 `hash`, `songid`, `playtime`, `action`, `isOverplay`, `remainSongCnt` | 退出登录后丢弃在途响应，无缓存；[PlayerController](../../lib/controllers/player_controller.dart)、[HomePage](../../lib/ui/pages/home_page.dart) |
| `rankBoards` | GET | `/rank/list` | `page: 1` | 无缓存；[RankPage](../../lib/ui/pages/rank_page.dart) |
| `rankSongs` | GET | `/rank/audio` | `rankid`, `page`, `pagesize` | 无缓存；[RankPage](../../lib/ui/pages/rank_page.dart)、[PlayerController](../../lib/controllers/player_controller.dart) |
| `fmRecommendedStations` / `fmClassGroups` | GET | `/fm/recommend`、`/fm/class` | — | 会话级内存缓存；[RadioPage](../../lib/ui/pages/radio_page.dart) |
| `fmSongs` / `fmImages` | GET | `/fm/songs`、`/fm/image` | `fmid`, `type`, `offset`, `size` / `fmid`（逗号拼接） | 无磁盘缓存；[RadioPage](../../lib/ui/pages/radio_page.dart)、[HomePage](../../lib/ui/pages/home_page.dart) |

**专辑商店的空页与失败**　[MusicApi.albumShop](../../lib/services/music_api.dart) 接受直接返回的对象或包在 `data` 里的对象。外层和解包后的对象分别核对状态。字段可缺省，出现时 `status` 须为 1，`code` 为 0 或 200，`error_code`、`errorCode`、`errcode` 均为 0，数值允许整数字符串。`success` 须为布尔值 true。任一字段拒绝或冲突即失败。

`album_list` 必须是对象数组。非空时仅保留 `media_id` 为正整数的行，非对象行或全无有效 ID 会抛出异常。只有明确返回的空数组能清除首页旧专辑。分页失败保留当前页码，下次滚动到加载区重试。成功后追加可用行，少于 30 行即结束分页。

### 2.3 歌手、专辑与歌曲信息

| 方法 | 请求 | 路径 | 关键参数 | 说明与主要调用方 |
| --- | --- | --- | --- | --- |
| `artistDetail` / `artistAudios` | GET | `/artist/detail`、`/artist/audios` | `id`；歌曲另含 `page`, `pagesize`, `sort` | 无缓存；[ArtistDetailPage](../../lib/ui/pages/artist_detail_page.dart) |
| `artistAlbumsPage` | GET (Envelope) | `/artist/albums` | `id`, `page`, `pagesize`, `sort: 'new'` | 保留外层读取 `total` 与 `extra.page_total`；[ArtistDetailPage](../../lib/ui/pages/artist_detail_page.dart)、[ArtistAlbumsPage](../../lib/ui/pages/artist_albums_page.dart) |
| `albumDetail` | GET | `/album/detail` | `id` | [PlaylistDetailPage](../../lib/ui/pages/playlist_detail_page.dart) |
| `albumSongPage` / `albumSongs` | GET | `/album/songs` + `/privilege/lite` | `id`, `page`, `pagesize`（单次上限 50）；补全 `album_audio_id` 每批 50 个 `hash` | 缓存 `cache_album_<id>` / `_full`（TTL 24h）；[PlaylistDetailPage](../../lib/ui/pages/playlist_detail_page.dart)、[PlayerController](../../lib/controllers/player_controller.dart) |
| `songDetail` | GET | `/privilege/lite`（缺字段时补 `/album/detail`） | `hash`, `album_id?` | 跳过非酷狗曲目。歌单缺少高品 Hash 时，下载任务取同曲 `relate_goods` 中 `quality=320` 的 Hash，与标签写入共用本次详情。[SongDetailPage](../../lib/ui/pages/song_detail_page.dart)、[DownloadScheduler](../../lib/services/download_scheduler.dart)（6s 超时） |
| `songClimax` | GET | `/song/climax` | `hash` | 仅酷狗歌曲高潮预览；[PlayerController](../../lib/controllers/player_controller.dart) |
| `singerList` | GET (Envelope) | `/singer/list` | `sextype`、`type`、`hotsize` | 返回约 1000 名歌手的「热门 + A–Z + #」分组与 `enu_list` 筛选项；实测「音乐人」（musician 非 0）筛选不生效，客户端忽略。载荷约 500 KB，[SingerListPage](../../lib/ui/pages/singer_list_page.dart) 按 `(sextype, type)` 在内存中缓存 |
| `songRanking` | GET (Envelope) | `/song/ranking` | `album_audio_id`（数字） | 跨音乐平台成绩单（`info` 列表：平台名/logo/当前排名/上榜次数/最近上榜日期）；无记录返回 null。[SongDetailPage](../../lib/ui/pages/song_detail_page.dart) 静默加载，失败不显示区块 |
| `favoriteCounts` | GET (Envelope) | `/favorite/count` | `mixsongids`（逗号分隔，支持批量） | `data.list` 返回 `mixsongid` 与收藏数；[SongDetailPage](../../lib/ui/pages/song_detail_page.dart) 用于展示收藏数，失败静默 |
| `aiRecommend` | GET (Envelope) | `/ai/recommend` | `album_audio_id`（数字） | `data.song_list` 相似歌曲，用 `Song.fromSearch` 解析（读 `mixsongid`/`hash_320`/`hash_flac`/`trans_param.union_cover`/`time_length`）；[SimilarSongsPage](../../lib/ui/pages/similar_songs_page.dart) 用于相似歌曲列表，按普通临时队列点播 |

### 2.4 歌单读取、导出与写入

[MusicApi](../../lib/services/music_api.dart) 对 `/user/playlist` 和 `/playlist/track/all` 的每次读取使用 `getEnvelope`。按 [OpenAPI](../../api.json) 的 `UserPlaylistResponse` 和 `PlaylistSongResponse` 兼容直接对象及外包一层 `data` 的对象。两层均须通过检查，HTTP 200 本身不能确认业务成功。

- **明确失败**　任一层为 `false`、`status` 非 1、`success` 为 false、`error_code`（含 `errorCode`、`errcode`）非零或 `code` 不是 0 或 200 时，抛出歌单读取失败。内层有数据也不采用。
- **无法确认**　状态字段可缺省或为 null，数值允许整数或整数字符串。非空状态无法解析、`success` 类型错误、缺少 `info`（摘要）或 `songs`（曲目）、列表不是数组、行不是对象、非空摘要没有任何可用 ID，均按数据不完整抛出异常。首页为空时，如提供了非空的 `list_count` 或 `count`，对应总数须能解析为 0。后续空页仍按原分页规则处理。
- **读取成功**　无失败标志且结构有效的空数组可表示空列表，非空数组进入原有解析。曲目全量读取仍按过滤前行数核对总数、偏移和分页完整性。两类异常均为 `ApiException`，不因 HTTP 200 业务异常重发请求。
- **跨页版本**　普通全量与导出逐页比较可解析的 `list_info.list_ver`。沿用整数和整数字符串解析，0 有效。任意两个已知值冲突立即失败。OpenAPI 没有要求此字段，缺省、null 或无法解析不能提供版本依据。首页缺少依据时仅执行原分页检查和已有版本之间的比较，无法凭总数相同排除换歌。
- **末次复查**　首页有可解析版本且普通全量拼接了多页原始行时，在返回完整列表前仅追加一次 `page=1, pagesize=1`。缺总数时，单个数据页之后的探空不算拼接。导出保留原条件，首页有版本且请求过后续页就复查一次。复查内外层状态仍须通过，版本须可解析并与首页一致，非空 `count` 须能解析且等于已读原始行数。可省略 `songs`，若提供仍按首页校验。其他曲目页即使只请求 1 行也须提供列表。切换会话后丢弃未完成的读取，不用新凭据续页。

| 方法 | 请求 | 路径 | 关键参数 | 重试 | 说明与调用方 |
| --- | --- | --- | --- | --- | --- |
| `userPlaylistsAll` | GET × N | `/user/playlist` | `page`(1..10), `pagesize`(100) | 2 | [AuthController](../../lib/controllers/auth_controller.dart) 仅在读取成功后应用防闪空策略。摘要缓存 `cache_user_playlists_<uid>` 可复用 30 分钟，仅在该账号的新缓存缺失时迁入旧偏好，后续只更新新缓存 |
| `playlistInfo` | GET | `/playlist/detail` | `ids` | 2 | 缓存 `cache_playlist_<id>`（TTL 24h）；[PlaylistDetailPage](../../lib/ui/pages/playlist_detail_page.dart) |
| `playlistSongPage` / `playlistSongs` | GET | `/playlist/track/all` | `id`, `page`, `pagesize`（全量拉取每页 200，最多 100 页，重复页或未完成时抛出异常） | 2 | 缓存 `cache_playlist_<id>` / `_full`（TTL 24h）；歌单页、播放恢复、收藏同步、导入去重（30s 超时） |
| `playlistSongsForExport` | GET × N | `/playlist/track/all` | 每页 200，首页有版本的多页导出末次复查 `page=1, pagesize=1` | 2 | 严格核对 `status`、`error_code`、`count`、`begin_idx` 与 `list_ver`，防止导出中途歌单变更 |
| `similarPlaylists` | GET | `/playlist/similar` | `ids` | 2 | [PlaylistDetailPage](../../lib/ui/pages/playlist_detail_page.dart) |
| `playlistTags` | GET (Envelope) | `/playlist/tags` | — | 2 | 返回数组：场景/主题/语种/风格/心情/年代 6 个大类及子标签（`tag_id`/`tag_name`/`son`）；子标签 id 可直接作为 `recommendedPlaylists(categoryId:)` 的 `category_id`。[PlaylistPlazaPage](../../lib/ui/pages/playlist_plaza_page.dart) 使用，无磁盘缓存 |
| `playlistComments` | GET (Envelope) | `/comment/playlist` | `id`（`global_collection_id`）、`page`、`pagesize` | 2 | 返回结构与歌曲评论 `MusicCommentResponse` 一致，无楼层回复；[BackendCommentService](../../lib/services/backend_comment_service.dart) → [CommentPage](../../lib/ui/pages/comment_page.dart) |
| `albumComments` | GET (Envelope) | `/comment/album` | `id`（专辑 id）、`page`、`pagesize` | 2 | 同上；[BackendCommentService](../../lib/services/backend_comment_service.dart) → [CommentPage](../../lib/ui/pages/comment_page.dart) |
| `parseExternalPlaylist`（非 QQ） | POST | `/playlist/external/parse` | body: `sourceText` | 2 | 网易云及其他链接走服务端解析；[ImportPlaylistSheet](../../lib/ui/widgets/import_playlist_sheet.dart)（总超时 2m） |
| `createPlaylist` | POST (Envelope) | `/playlist/create` | query: `name`, `type`(`1`私密/`0`公开) | **0** | 走 `_writePlaylist` 双层状态核验。若外层或 `data` 含 `listid` / `listId`，由 [AuthController](../../lib/controllers/auth_controller.dart) 返回给导入页。ID 冲突按结果待确认处理 |
| `collectPlaylist` | POST (Envelope) | `/playlist/add` | query: `name`, `list_create_gid` | **0** | 同上 |
| `deletePlaylist` | POST (Envelope) | `/playlist/del` | query: `listid` | **0** | 同上；成功后清理对应歌单缓存 |
| `addSongsToPlaylist` / `addToPlaylist` | POST (Envelope) | `/playlist/tracks/add` | body: `listId`, `songs[{name, hash, albumId, mixSongId}]` | **0** | 同上；[PlaylistImportService](../../lib/services/playlist_import_service.dart)、[AuthController](../../lib/controllers/auth_controller.dart) |
| `removeSongsFromPlaylist` / `removeFromPlaylist` | POST (Envelope) | `/playlist/tracks/del` | query: `listid`, `fileids`（逗号拼接 `song.id`） | **0** | 前置校验 `song.id` 非空，同走 `_writePlaylist` |

> **`_writePlaylist` 双层校验约定**：保持 `retry: false` 与 75 秒硬超时上限；遇到 `ClientException`、请求超时或 HTTP `>= 500` 直接抛出 `PlaylistWriteUnconfirmed` 提示“先刷新核对结果再决定是否重试”；对响应外层与内层 `data` 均检查 `false`、`status != 1`、`success == false`、`error_code != 0`、`code` 非 `0/200`，且必须有显式成功标记才算成功。

**导入去重与重试**　[导入面板](../../lib/ui/widgets/import_playlist_sheet.dart)每次开始都用全局 ID 读取目标的全部曲目。读取被拒、分页冲突或结果不完整时不搜索、不添加。[导入服务](../../lib/services/playlist_import_service.dart)按匹配后的小写 hash 去重，目标已有或本批已提交的歌曲直接跳过。其余歌曲逐首用账号内 `listId` 提交到 `/playlist/tracks/add`，每首只发一次。停止时等已发出的写入结束，不处理下一首。重开或重启后不自动续写。连接中断或上次写入仍未同步时，先刷新目标再重试，避免重复添加。

### 2.5 搜索、音源、云盘与歌词

两种搜索服务都先检查外层及数据层的失败标志，再读数组、分类列表或明确的零计数。网易云搜索命中后还需成功获取歌曲详情。缺少合法列表、服务错误页或补详情失败会进入可重试状态。页面重试时重新提交原搜索条件，底层请求重试规则不变。页面只在本次搜索成功返回后写入搜索历史，失败、详情不匹配和过期响应均不写入。

**酷狗单曲搜索**　[搜索页](../../lib/ui/pages/search_page.dart)调用 [MusicApi.searchSongs](../../lib/services/music_api.dart)，向酷狗主站发出 `GET /search`，参数为 `keywords`、`page=1`、`pagesize=30`、`type=song`。服务明确拒绝时抛出 `ApiException`。状态检查通过后，按原始列表区分三种结果。

- 空列表或没有列表但明确给出零计数时，显示无结果，不提供重试，按成功搜索记录历史。
- 列表非空时，只保留 [Song.fromSearch](../../lib/models/music_models.dart) 能取得非空 hash 的对象行，依次尝试 `FileHash`、`hash`、`hash_320`、`hash_flac`。有效行保持原顺序和重复项。
- 非空列表中一首也无法解析时抛出 `FormatException`。页面显示「搜索服务暂时不可用」，保留原历史。解析失败不会触发传输层重试，点一次「重试」才按原条件再请求一次 `/search`。切词或切源后，迟到的成功和失败均不能改写当前结果和历史。

| 方法 | 请求 | 路径 | 关键参数 | 缓存与调用方 |
| --- | --- | --- | --- | --- |
| `searchHotKeywords` / `searchSuggest` | GET | `/search/hot`、`/search/suggest` | 无 / `keywords` | 无缓存；[SearchPage](../../lib/ui/pages/search_page.dart) |
| `searchSongs` / `searchAlbums` | GET | `/search` | `keywords`, `page`, `pagesize`, `type`（`song`/`album`） | 无缓存；搜索页、歌手反查、歌单导入、本地歌词匹配（10s 超时）、深链 |
| `searchArtists` | GET (Envelope) | `/search/author` | `keywords`, `page` | 返回数组（AuthorId/AuthorName/Avatar/AudioCount/AlbumCount/VideoCount/FansNum）；失败对象由 `_requireList` 抛出，不当作零结果。[SearchPage](../../lib/ui/pages/search_page.dart)「歌手」Tab |
| `searchPlaylists` | GET (Envelope) | `/search/special` | `keywords`, `page` | 返回数组（`gid`/`specialid`/`specialname`/`nickname`/`song_count`/`total_play_count`/`img`），映射为 `PlaylistSummary.fromSearchSpecial`。[SearchPage](../../lib/ui/pages/search_page.dart)「歌单」Tab |
| `songUrl` | GET | `/song/url` | `hash`, `quality`(`128`/`320`/`flac`), `free_part: false`；优先使用对应的 SQ/HQ 或分档 Hash，空地址或音质不符时再用原 Hash 请求同档，20028 停止并提示验证；非 `hashOnly` 时附 `album_id` 及纯数字 `album_audio_id` | 无缓存；[PlayerController](../../lib/controllers/player_controller.dart)、[DownloadScheduler](../../lib/services/download_scheduler.dart) |
| `cloudDrive` / `cloudSongUrl` | GET | `/user/cloud`、`/user/cloud/url` | 分页参数 / `hash`, `album_audio_id`, `audio_id`, `name` | 无缓存；[CloudDrivePage](../../lib/ui/pages/cloud_drive_page.dart)、[PlayerController](../../lib/controllers/player_controller.dart) |
| `lyrics`（酷狗路径） | GET | `/search/lyric` → `/lyric` | 按 `hash` 未找到候选时再用可用关键词搜索。先取 `fmt=krc`，无可用歌词时取 `lrc`，均传 `decode=true` | 播放缓存 `cache_lyric_<hash>`（TTL 30 天，含成功的空结果）。搜索或下载抛错时不写空缓存，过期歌词可继续显示；本地匹配缓存 `cache_local_lyric_v1_<path>`（按文件签名失效）；[PlayerController](../../lib/controllers/player_controller.dart)、[LocalLyricsService](../../lib/services/local_lyrics_service.dart)、[DownloadScheduler](../../lib/services/download_scheduler.dart)（8s 超时） |

> **当前源码中无外部调用的残留方法**：`userPlaylists`、`artistAlbums`、`musicComments`（`/comment/music`）、`playlistDetail`、`neteaseSongUrl` 目前在 `lib/` 中没有页面或控制器调用（评论已改走直连服务）。

### 2.6 发现与场景

| 方法 | 请求 | 路径 | 关键参数 | 缓存与调用方 |
| --- | --- | --- | --- | --- |
| `sceneModules` | GET | `/scene/lists` | — | 返回约 11 个场景模块（`label`、`title`、`music_tag.module_id` 与 `module_extra` 子标签）；[HomePage](../../lib/ui/pages/home_page.dart)「场景音乐」海报区与 [SceneMusicPage](../../lib/ui/pages/scene_music_page.dart) 使用，无磁盘缓存 |
| `sceneSongs` | GET | `/scene/audio/list` | `id`、`module_id`（同模块 id）、`tag`（子标签 `tag_id`）、`page`、`pagesize` | 返回歌曲数组，字段用 `Song.fromSearch` 解析（读 `album_audio_id`/`cover`/`timelength` 毫秒）；接口不返回总页数，调用方以「返回条数少于一页」判断末页。[SceneMusicPage](../../lib/ui/pages/scene_music_page.dart) 使用 |
| `recommendedPlaylists`（已有，扩展） | GET (Envelope) | `/top/playlist` | `category_id`（子标签 id，默认 0）、`page` | 统一核对失败标志后读取 `special_list`；返回条数少于请求页大小时视为末页。[HomePage](../../lib/ui/pages/home_page.dart)、[PlaylistPlazaPage](../../lib/ui/pages/playlist_plaza_page.dart) |

---

## 3. 网易云代理与第三方直连接口

### 3.1 网易云代理（`https://wyy.music.api.hoilai.cn`）

全部使用 `getRaw` / `getRawEnvelope`（不带酷狗会话）或独立 `http.Client`，不受自定义 API 地址影响：

**网易云搜歌的身份与顺序**　`SearchPage` 的单曲搜索固定以 `limit=30`、`offset=0`、`type=1` 发起一次 `/search`。搜索数组中只保留正整数 ID，原始顺序和重复项都保留并原样拼成一次 `/song/detail?ids=...` 请求。详情返回按搜索 ID 首次出现顺序重排，每个 ID 只采用第一条匹配详情，忽略无关、非正数和缺失详情。全部详情都不匹配时抛出 `FormatException` 进入页面重试，真实空搜索直接返回空列表且不请求详情。详情成功得到的 `Song` 必须保留网易云 ID、`ne_<id>` hash 和 `SongSource.netease` 身份。

页面重试只重发当前关键词、单曲类型和网易云音源。搜索序号、关键词、类型、音源和输入框内容均匹配时才允许结果回填和写历史，切词、切源、离开页面或迟到的酷狗结果不能覆盖当前状态。ApiClient 的传输层重试仍独立于页面重试，详情请求本身不因身份不匹配而自动改写 ID。

| 功能 | 请求与路径 | 关键参数 | 校验与失败处理 | 调用方 |
| --- | --- | --- | --- | --- |
| 网易云搜歌 | GET `/search` → GET `/song/detail` | `/search`: `keywords`, `limit=30`, `offset=0`, `type=1`；`/song/detail`: `ids` | `/song/detail` 不在 `api.json` 中。搜索正整数 ID 的原始顺序和重复项原样请求，详情按首次搜索顺序取每个 ID 的首条匹配，忽略无关和缺失项。真实空搜索不补详情，完全不匹配或详情空抛 `FormatException`，页面可重试且不写失败历史 | [SearchPage](../../lib/ui/pages/search_page.dart) |
| 网易云取链 | GET `/song/url`（Envelope） | `id`, `br`（`128000`/`320000`/`999000`） | 强校验外层/内层 `code == 200`、返回 `id` 一致、URL 在 `*.music.126.net`/`127.net` 白名单（强制转 HTTPS）、`freeTrialInfo` 命中则判 `vipOrTrial` 拒播 | [PlayerController](../../lib/controllers/player_controller.dart)、[DownloadScheduler](../../lib/services/download_scheduler.dart) |
| 网易云歌词 | GET `/lyric` | `id` | 失败静默降级为酷狗关键词搜词 | [MusicApi.lyrics](../../lib/services/music_api.dart) |
| 补查网易云封面 | GET `/song/detail` | `ids`（单曲） | 单次超时 10 秒。普通列表不主动重试，播放控件遇网络故障按 1、2、4、8 秒退避，每轮最多请求 5 次。限流和业务拒绝停止本轮请求。按 ID 合并并发请求，最多缓存 2,000 条地址或明确无图的结果 | [CoverService](../../lib/services/cover_service.dart) |

### 3.2 第三方直连服务与媒体下载

| 模块 | 目标地址与协议 | 请求头 / 签名 / 超时 / 重试 | 响应与风控规则 | 调用方 |
| --- | --- | --- | --- | --- |
| [QqPlaylistService](../../lib/services/qq_playlist_service.dart) | `GET <y.qq.com 分享链>`（手控最多 6 跳重定向）→ `GET https://u.y.qq.com/cgi-bin/musicu.fcg` | `Referer: https://y.qq.com/` + 桌面 UA；15s 超时；不重试 | 限制重定向仅在 `y.qq.com` 域内；每页 100 首上限 100 页；要求 `root/req_0/data.code == 0` | [MusicApi.parseExternalPlaylist](../../lib/services/music_api.dart) |
| [KugouCommentService](../../lib/services/kugou_comment_service.dart) | `GET http://m.comment.service.kugou.com/r/v1/rank/{topliked\|newest}`；楼层回复 `GET http://comment.service.kugou.com/index.php` | 排序参数加盐 MD5 签名；12s 超时；不重试 | HTTP 200 且 `err_code == 0`；**注意为明文 HTTP** | [CommentPage](../../lib/ui/pages/comment_page.dart) |
| [NeteaseCommentService](../../lib/services/netease_comment_service.dart) | `GET https://music.163.com/api/v1/resource/comments/R_SO_4_<songId>` | `Referer: https://music.163.com/` + 桌面 UA；12s 超时；不重试 | HTTP 200 且 `code == 200`；`total > 0` 但 `comments` 为空按风控报错；不支持楼层回复 | [CommentPage](../../lib/ui/pages/comment_page.dart) |
| [NeteaseImageProvider](../../lib/services/netease_image_provider.dart) | `GET https://*.music.126.net/...?param=WxH` | `headers.set` 覆盖单 UA（避开 Dart 双 UA 触发 403）+ `Referer: https://music.163.com/` | 自动将 `http://` 升级为 `https://`；要求 HTTP 200 与非空字节 | 封面组件、[PlayerController](../../lib/controllers/player_controller.dart) |
| [DownloadService](../../lib/services/download_service.dart) | `Dio` `GET <音频直链>`（流式） | `Accept-Encoding: identity`。按[断点规则](../architecture/decisions/0001-download-ownership.md#手动下载的断点与发布)核对资源标识和强 ETag，续传时带 `Range` 与 `If-Range`。连接 15 秒，接收 10 分钟，并发上限 3 | 416 或续传 206 未确认原强 ETag 时，最多从头重请一次。续传响应沿用原强 ETag 时核对已知总长。完整 200 从零写，拒绝带 `Content-Range` 的 200、区间或长度矛盾的 206 及可识别的 HTML、JSON 错误页。成品须通过音频头检查 | [DownloadScheduler](../../lib/services/download_scheduler.dart)、[PlayerController](../../lib/controllers/player_controller.dart) |
| 封面辅助抓取 | [DownloadMetadataWriter](../../lib/services/download_metadata_writer.dart)（4s）、[WidgetSyncService](../../lib/services/widget_sync_service.dart)（8s） | `WidgetSyncService` 带移动 Chrome UA。下载标签与 [Id3TagWriter](../../lib/services/id3_tag_writer.dart) 复用 `CoverService.downloadCover`，仅对网易云图片域名升级 HTTPS 并覆盖 UA 和 Referer | 校验 PNG/JPEG 魔数，失败静默忽略 | 下载标签写入、Android 小部件 |

---

## 4. 接口边界与验收

- 酷狗自定义地址只替换主站路由。网易云的取链、歌词、搜索及补封面协议不同，使用独立代理，不转发酷狗凭据。封面补查合并同一 ID 的并发请求，成功和无结果均应完成并缓存。
- 酷狗评论的两个原域名直接使用 HTTPS 时，证书名称校验未通过。保留 HTTP 兼容路径，不关闭证书验证。明文评论可能被篡改，HTTPS 网页也可能拦截混合内容。迁移需先验证有有效证书的替代入口能读取热门、最新和楼层回复。
- Web 跨域需要目标服务允许页面来源、请求方法及自定义请求头，并暴露 `X-Kg-Session-Id` 响应头。部署可将主站配置为同源反向代理。网易云、第三方评论和媒体 CDN 仍受各自的浏览器跨域策略限制。
- [网络回归](../../test/network_contract_test.dart)用本地服务停在响应体中途，验证超时后连接关闭并且没有重试。另测歌单写入等待确认、网易云请求头隔离和缺失封面的并发补查。[写入回归](../../test/playlist_mutation_test.dart)核对断连与 5xx 后只提交一次。
