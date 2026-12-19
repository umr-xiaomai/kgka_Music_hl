# 工程审计与改进顺序

基线为 `d2779c7`。这次检查覆盖启动、播放与歌词、歌单写入、下载与存储、三条构建流程。结论仅适用于表中列出的路径。稳定的设计理由见[架构总览](../architecture/overview.md)，人工操作见[验收指南](../testing/acceptance.md)。

## 文件保护复核

下表的故障在基线复现。修复后的验收按 [LOCAL-04](../testing/acceptance.md) 执行。自动测试和预置数据的模拟器操作不代替正式包升级。

| 场景 | 证据和影响 | 处理与完成依据 |
| --- | --- | --- |
| LOCAL-04 同路径替换 | 临时目录中恢复旧索引后，将原 MP3 替换成另一首非空音频。重扫后旧曲仍标为已下载，单删会删除替换文件。[下载控制器](../../lib/controllers/download_controller.dart) 只校验路径和长度 | [旧索引测试](../../test/download_recovery_test.dart)覆盖清理后只读恢复。[新下载测试](../../test/download_controller_test.dart)检查同长度替换。[播放入口](../../test/source_change_queue_test.dart)已覆盖换歌后改用网络源。旧索引只能识别首次观察后文件状态发生的变化 |
| LOCAL-04 外部歌词 | 在受管歌曲旁自行加同名 LRC 后删除歌曲，[文件服务](../../lib/services/download_service.dart) 同时移除了这份歌词 | 已分开记录音频与歌词摘要。[歌词写入](../../test/download_metadata_test.dart)及清理测试覆盖写入前已有歌词、用户新增、后来改写和未改动原件 |
| LOCAL-04 目录重叠 | 测试中让播放缓存目录与自定义下载目录指向同一临时目录。空缓存索引下执行清缓存也删除了下载和歌词 | 已限定为缓存索引内的直属文件。[缓存回归](../../test/download_controller_test.dart)覆盖两个索引路径相同及重启。平台路径别名仍需实机核验 |

## 请求与反馈复核

| 场景 | 证据和影响 | 下一步 |
| --- | --- | --- |
| 歌单重复写入 | 本地 HTTP 服务对创建请求连续返回 503，一次创建产生三次 POST。[ApiClient](../../lib/core/api_client.dart) 对写请求也自动重试。尚未确认线上是否幂等 | [隔离接口测试](../../test/playlist_mutation_test.dart)已验证 503 和写入后断开连接都只收到一次 POST。读取仍可重试 |
| 删除反馈 | 本地接口返回 HTTP 200 与 `{"success":false,"error_code":123}`，[MusicApi.deletePlaylist](../../lib/services/music_api.dart) 正常返回。另从[歌单页](../../lib/ui/pages/playlist_detail_page.dart)可见删除操作未检查 `_runMutation` 的布尔结果就退出页面 | 已检查两层状态并覆盖失败留页、重试成功、最后一项不从旧缓存恢复。批量部分成功已有页面测试，仍需用测试账号核对线上响应 |
| DL-01 批量结果 | 已复现两个入口全部失败时显示成功、取消后被计为跳过或漏计 | [回归用例](../../test/playlist_download_lifecycle_test.dart)已覆盖两个页面入口的错误提示和取消后的两种返回。实际账号后台切换另验 |
| 设备验收 | 组件测试覆盖两个下载入口及返回前台。尚缺实际账号与系统后台切换、正式签名覆盖升级、目标手机单手操作和真实音频跳转证据 | 按 PLAY-01、LYRIC-01、LYRIC-02、DL-01、LOCAL-01 分项记录。缺少的结论不外推到其他平台 |

## macOS 集成期间的桌面读屏待验项

以 `cbb73db` 对照 `D/macos-integration` 工作区。以下仅记录，尚未在 Windows、Linux 原生环境确认。

- [桌面播放栏](../../lib/ui/widgets/desktop_player_bar.dart)在 1080×720 下由首页展开播放页。Flutter 平台模拟中，缺少读屏父节点的浮层数量在 Windows 从 1 增至 3，在 Linux 从 1 增至 2。临时副本将滑块浮层与控件一起挂载后均为 0。待用系统读屏复核展开、选句、返回与音量调节。
- [歌单详情](../../lib/ui/pages/playlist_detail_page.dart)在 Windows 排除了整个滚动区的语义。待确认读屏能否定位歌曲、播放及打开更多菜单，同时检查滚动期间系统无障碍树是否报错。

## 工程改进与交付依赖

- [构建流程](../release/checklist.md)的校验重点是让损坏或包名错误的 APK 停止上传，隔离 iOS 工程生成，保留各平台的运行记录。远端运行与正式签名需要各自的证据。
- 基线相对本地 `a4ab76b` 已含播放器系列至 `23b6375` 及后续下载修复。向上游提交时，对照实际目标复核提交范围。独立改动单独审查，依赖的场景与测试按前置变更顺序合入。
- 在 `91be70c` 后已分离[下载索引、文件核验、任务调度与播放状态存储](../architecture/overview.md)。[调度回归](../../test/download_controller_test.dart)覆盖并发上限、取消、同曲重试与清理。[恢复回归](../../test/source_change_queue_test.dart)覆盖主动点歌抢先、快照损坏和队列与进度分开迁移。
- [音频会话](../../lib/services/playback_audio_session.dart)和[歌词时间定位](../../lib/core/lyric_timeline.dart)已分离。[中断测试](../../test/audio_interruption_test.dart)覆盖重复暂停、设备枚举失败与等待期间关闭自动恢复。[暂停调节补偿](../../test/bluetooth_lyrics_test.dart)核对媒体标题和歌词字段。实体耳机、来电与车机接收效果仍需按[设备场景](../testing/acceptance.md)验证。
- 关闭一项时补上复现条件、对应提交或测试、仍需验证的环境。长期约束移入相关设计记录，避免将过期进度当作现行规则。
- 2026-12-19 双端业务与逻辑深度审查的分阶段修复清单与进度见 [macOS 与 Android 缺陷分阶段修复记录](macos-android-defect-remediation.md)。
