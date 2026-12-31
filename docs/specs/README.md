# 轻量 Spec 索引

按[工程宪法](../CONSTITUTION.md)分流。单模块、≤ 3 个文件且不改数据或接口契约的小修可直改直验。跨模块、改存储格式或核心状态机、多路并行重构等超出小修范围的改动，先写一页 Spec。

## 写法与编号

1. 复制[单页模板](_template.md)，以顺序四位数和小写短横线主题命名，例如 `0001-topic.md`。在下表登记文件链接、状态和关联记录，编号不复用。
2. 从真实入口写到可观察结果。按[架构总览](../architecture/overview.md)划分调用与文件所有权，涉及持久化时对照[存储台账](../architecture/storage-schema.md)写清升级和回滚。
3. 在现有 Issue 或 PR 确认方案，更新正文与索引状态。验证证据放在关联记录中，长期取舍写入架构决策。

## 状态流转

`Draft` → `Approved` → `Implemented` → `Superseded`

| 状态 | 进入条件 |
| --- | --- |
| `Draft` | 已说明场景、边界、验收和待决问题 |
| `Approved` | 已确认影响实现的取舍、文件归属和验收口径，可以动手 |
| `Implemented` | 实现已落地，关联变更、验证结果和未覆盖条件，发布状态另记 |
| `Superseded` | 后续 Spec 已替代本篇，保留旧文并互链 |

## 规范目录

| 编号与主题 | 状态 | 关联变更、验证或替代关系 |
| --- | --- | --- |
| [0001 本地音乐多选与可恢复隐藏](0001-local-songs-selection.md) | `Implemented` | [队列与扫描验收](0001-local-songs-selection.md#可观察验收) |
| [0002 识曲服务与控制器](0002-song-recognition.md) | `Implemented` | Stage 1 Wave 1+2：核心引擎、控制器、识曲页、首页/搜索双入口、结果展示、64ms 帧偏移校准与单测 |
| [0003 已下载列表简化与目录真源重构](0003-download-list-simplification.md) | `Implemented` | 统一已下载列表、托管目录内显式单删与可选批量清空、移除 `playbackStamp` 降级、空 hash 复合键、UI 重下守卫与原子替换 |
| [0004 Android 签名分流与跨平台修正](0004-pr234-platform-fixes.md) | `Implemented` | [PR #234 评审](https://github.com/umr-xiaomai/kgka_Music_hl/pull/234#pullrequestreview-6560658033) |
| [0005 识曲取消与系统播放的会话边界](0005-recognition-playback-sessions.md) | `Implemented` | [PR #234](https://github.com/umr-xiaomai/kgka_Music_hl/pull/234) |
