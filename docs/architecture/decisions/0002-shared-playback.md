# ADR 0002　Android 与 macOS 的播放状态归属

同一首歌可从列表、待播区、键盘或系统媒体中心点播。各入口单独推进队列时，切源失败可能导致界面选中的歌曲、系统显示的歌曲和实际播放历史不一致。

**决定**　两端共用 Dart 播放状态。页面和原生入口提交操作并保留来源，控制器统一判断能否执行。平台负责系统输入、展示、音频焦点和文件访问。

- [PlaybackQueue](../../../lib/core/playback_queue.dart) 管理来源、待播与历史。[PlayerController](../../../lib/controllers/player_controller.dart) 确认起播后才消费待播。预取地址不改变曲序。
- 播放器界面可以先显示目标曲。系统通知和小部件按 [MusicAudioHandler](../../../lib/services/music_audio_handler.dart) 已发布的曲目展示和收藏，切源失败时仍指向原曲。
- 歌单与收藏写入由 `AuthController` 按当前会话执行。播放和下载的音质偏好独立，离线关联与删除权限按[下载文件归属决策](0001-download-ownership.md)分别判定。
- Android 的音频焦点和 macOS 的窗口、快捷键各有独立生命周期。迟到的回调不得覆盖此后的暂停、切歌或退出操作。

新增入口沿用[现有调用路径](../overview.md)。用相同曲序在两端验证点播、回退、前进和重启恢复。涉及窗口、系统媒体控制和出声时，按[验收指南](../../testing/acceptance.md)在目标平台复核。
