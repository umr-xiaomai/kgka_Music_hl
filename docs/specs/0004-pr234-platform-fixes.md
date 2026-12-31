# 0004 Android 签名分流与跨平台修正

状态 `Implemented` · [PR #234 评审](https://github.com/umr-xiaomai/kgka_Music_hl/pull/234#pullrequestreview-6560658033)

## 背景与边界

主仓未配置 Android 签名时，合入后第一次主干构建就会失败。恢复测试包构建，同时隔离正式发布。处理同次评审指出的文件定位和录音资源问题。沿用现有版本、下载归属与存储格式，无迁移。

## 接口与可观察验收

| 规则持有方 | 入口与条件 | 验收 |
| --- | --- | --- |
| Android 工作流与 Gradle | PR、主干、手动、版本标签 | PR 只构建 debug。非 PR 四项 Secret 全空时用缓存 debug 证书构建测试包，部分配置或无效配置失败。仅完整配置强制正式签名，验包通过的版本标签才能发布 `kgmusic_android_v<pubspec 版本>.apk` 及对应 `.sha256`。用隔离配置验证分支和校验文件 |
| FolderRevealService 与 Windows 工作流 | 本地音乐或已下载页定位文件 | 混合分隔符转为反斜杠，空格保留，进程启动异常显示提示。桌面回归测试核对参数和提示，PR 构建 Windows x64 Release |
| KaMusicEnginePlugin 与 SongRecognitionRecorder | 停止采集、读取超时或重启识曲 | 移除无调用方的下载摘要通道。读取线程结束时释放录音器，旧线程不能关闭新会话。构建 APK 并检查慢读时序 |
| MacOSPlatformBridge | 窗口关闭、引擎清理或重新绑定 | 关闭窗口停止采集，清理或重新绑定时注销旧控制和事件处理器。构建 macOS 并核对两端与 Dart 通道契约 |

## 回归证据

- [签名配置测试](../../tool/test_android_signing.sh)在独立目录覆盖四项 Secret 的 16 种组合。用调试签名 APK 复核 [验包脚本](../../tool/verify_apk.sh)，设置 `REQUIRE_RELEASE_SIGNING=true` 时拒绝 Android Debug 证书。
- [文件定位测试](../../test/desktop_local_music_parity_test.dart)覆盖混合路径、中文和空格、进程启动失败提示。合并上游后全量 1,962 项 Flutter 测试通过。
- 在隔离 JVM 中模拟阻塞读超过 500ms，停止后重开识曲，旧读取返回时仅释放旧实例一次。此项未覆盖厂商麦克风驱动。平台构建见 [PR 检查](https://github.com/umr-xiaomai/kgka_Music_hl/pull/234/checks)。
