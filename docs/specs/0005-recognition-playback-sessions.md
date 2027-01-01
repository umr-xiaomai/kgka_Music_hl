# 0005 识曲取消与系统播放的会话边界

状态 `Implemented` · [PR #234](https://github.com/umr-xiaomai/kgka_Music_hl/pull/234) · 补充 [0002](0002-song-recognition.md) 和 [0004](0004-pr234-platform-fixes.md)

## 背景与范围

识曲停止后，恢复原曲可能仍在重试。此时重开识曲并退到后台，旧停止任务会挡住新一轮取消。旧页面销毁还可能切断新页面的音频流。另一个入口是仅连接通话蓝牙的冷启动，自动恢复取链期间的系统命令可能误触发外放。

沿用现有权限、音频格式、识曲时限、车机路由分类和用户主动播放规则。只改变内存中的会话归属，无存储迁移。可按提交回退。

## 责任与可观察验收

| 入口与持有方 | 验收 |
| --- | --- |
| 识曲页与 SongRecognitionController | 原曲起播重试时重开，随后隐藏页面、退后台或停止，当前轮立即停采。迟到的帧不能触发匹配，迟到的结果不能改写新一轮 |
| PlatformAudioCaptureSource 与播放器 | 两页交叠时共用原生事件流，按会话分发。旧页销毁后新页仍收到帧、保持临停，最后一轮结束才释放占用 |
| macOS 窗口与 Dart 事件解析 | `type=cancelled` 的 `WINDOW_CLOSED` 回到空闲，真实读取错误仍显示失败 |
| PlayerController 与 MusicAudioHandler | 仅通话蓝牙下，冷启动恢复尚未出声时拒绝系统播放与切歌，保留原曲。已在播时连按方控仍能切歌，暂停或断连撤销资格 |

## 验证

- [识曲页面](../../test/song_recognition_page_test.dart)通过 Flutter 事件通道注入合成帧和窗口事件。退后台后两轮采集均停止，匹配请求为零。新会话仍能接收帧并在取消后恢复原曲。
- [音频中断](../../test/audio_interruption_test.dart)模拟仅通话蓝牙和延迟取链，系统播放、下一曲均未触发底层播放，原曲保留。已在播放时的方控连按用例同时通过。
- 测试使用模拟路由和麦克风，未覆盖车机硬件及厂商录音驱动。[构建记录](https://github.com/umr-xiaomai/kgka_Music_hl/pull/234/checks)
