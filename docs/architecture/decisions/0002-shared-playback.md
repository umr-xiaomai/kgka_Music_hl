# ADR 0002　Android 与 macOS 共享业务和平台交互的边界

**决定**　两端复用同一套 Dart 业务状态。Flutter 页面和系统入口提交意图，控制器决定能否执行、何时改变状态、如何恢复。平台代码负责输入、展示、系统能力和文件访问。以后增加平台时沿用这些边界。

## 为什么这样划分

一首歌可能从列表、待播区、键盘、系统媒体中心或深链开始播放。如果各入口分别维护当前曲、播放历史和下载状态，失败重试、恢复和清空就可能得到不同结果。保留单一写入方，允许平台入口有各自的交互反馈。

| 业务 | 共享规则与状态持有者 | 平台差异 |
| --- | --- | --- |
| 队列、进度与恢复 | [PlaybackQueue](../../../lib/core/playback_queue.dart) 分开保存来源、先进先出的待播和实际历史。[PlayerController](../../../lib/controllers/player_controller.dart) 确认起播才消费待播。[PlaybackStateStore](../../../lib/services/playback_state_store.dart) 保留队列快照和进度兼容读取 | Android 手机、横屏和车机保留原有入口。macOS 的底栏、菜单和快捷键调用同一控制器。外置目录失联时保留原曲及待播 |
| 音源与音质 | 播放偏好和下载音质独立。已验证的手动下载优先，其次按档位查缓存，再按 [decideQuality](../../../lib/services/quality_policy.dart) 和音源能力解析网络地址。地址预取不推进队列 | 桌面底栏区分本地文件、下载档位和在线实际码率。Android 保留音频焦点、蓝牙与断连处理 |
| 下载和本地音乐 | [DownloadController](../../../lib/controllers/download_controller.dart) 管理索引、去重和状态复核。删除权按 [ADR 0001](0001-download-ownership.md) 独立核对。旧文件恢复关联不产生删除权 | Android 使用媒体库和系统权限。macOS 使用自选目录、原生文件面板和访达。移除目录不删文件 |
| 登录、缓存和写入 | [AuthController](../../../lib/controllers/auth_controller.dart) 管理会话和账号隔离。复用有效歌词、首页和完整歌单缓存。写入结果不明时先刷新核对 | Android 小部件保留收藏入口。macOS 外部链接不能直接改收藏 |
| 歌词和窗口 | 控制器统一计算歌词时间与播放意图，页面维护可见性 | Android 使用悬浮歌词和系统媒体通知。macOS 由 [Swift 桥接](../../../macos/Runner/MacOSPlatformBridge.swift) 管理状态栏、窗口、文件面板和休眠断言 |

## 变更与验收

- 修改共享规则时，在两端用相同歌曲顺序验证点播、回退、再前进、暂停清空和重启恢复。恢复检查应读取实际快照，核对当前曲、待播和进度。
- 处理异步结果时，检查当前歌曲、请求序号和暂停意图。旧响应不能在切歌、暂停或退出后抢回播放权。地址预取只读取可确定的下一项，不能消耗待播、改变历史或随机轮次。
- 修改桌面交互时，检查默认窗口、最小窗口、输入框快捷键、二级页、隐藏与恢复。原生文件保存检查实际字节。控制中心、出声和覆盖升级需要真实应用验证。
- 回归入口见[验收指南](../../testing/acceptance.md)和[播放场景](../../product/music-flows.md)。构建、签名和回退按各自平台的[发布清单](../../release/checklist.md)执行。
