# 0003 已下载列表简化与目录真源重构

状态 `Implemented` · 关联分支 `stitch/refactor-download-list-simplification-jm0-6f497236-a353-415a-a689-aab3d877bf18` · 演进自 [ADR 0001](../architecture/decisions/0001-download-ownership.md)

## 背景与真实场景

用户在「我的 → 已下载」管理离线歌曲时，原有设计同时维护「已下载」与「目录中的音乐」两个分组、对目录发现文件采取强只读限制、并以 `playbackStamp`（`size:mtime`）在点播和下载前校验文件状态。实际使用中暴露出五类体验与架构问题：

1. **列表分裂与无法管理**：目录中已存在的音频被隔离在底部「目录中的音乐」分组且完全禁止单删，用户无法直接在「已下载」中删除自己下载目录里的旧音频。
2. **`playbackStamp` 误降级**：外部播放器、标签工具或文件系统同步轻触文件 mtime / 大小后，点播路径会把有效记录静默降级为暂不可用，页面弹出令人困惑的「失效记录」横幅；同时权限暂失或目录移开也会触发误报。
3. **误触重下与 `(1)` 孤儿文件**：多个歌单/搜索/榜单/历史/云盘页面的「已下载」菜单直接触发重新下载，既无确认提示，又会在同名碰撞时生成 `(1)` 重复文件，且重下失败/取消可能破坏原可用记录。
4. **空 hash 键冲突**：个别歌曲 `hash` 为空时，`DownloadIndex.keyFor` 返回空字符串，导致不同无 hash 曲目相互覆盖或在恢复时被丢弃。
5. **批量清空缺少可选范围**：默认「清空下载」应安全地只清索引内记录，但用户若确实希望一并清理目录内未关联音频，缺少显式二次确认入口。

期望结果：采用 **Refined Option A（目录作为文件可见性真源 + 轻量 sidecar 元数据）**——统一「已下载」列表、允许托管目录内未关联音频的显式单删与可选批量清空、彻底移除破坏性的 `playbackStamp` 降级与「失效记录」横幅、保留权限暂失时的 sidecar 元数据以便重扫即刻恢复线上身份、修复空 hash 键冲突，并实现 UI 重下确认与原子替换。

## 范围与 Non-Goals

**本次变更：**

- **统一列表与显式单删**：在 `DownloadedSongsPage` 中合并受管下载与目录发现音频到单一「已下载」列表（移除「目录中的音乐」独立分组与跳转横幅），为未关联音频展示轻量的 `本地文件` 标签；允许对托管下载根目录内的直属普通非链接文件执行单删，确认框展示完整路径，未关联文件明确说明不关联下载记录且不联动删除 `.lrc`。
- **安全的「清空下载」**：`clearAllDownloads({bool includeDiscovered = false})` 默认只删除索引内已完成下载与未共用 `.lrc`，保留进行中任务与未关联本地文件；当存在未关联音频时，清空弹窗提供默认未勾选的「同时清空目录中其他音频文件」复选框。
- **移除 `playbackStamp` 降级与失效记录横幅**：`DownloadIndex` 静默忽略旧版 `playbackStamp` 且不再写回；`DownloadFileVerifier` 与 `DownloadController.localPathFor` 仅做非空与音频文件头轻量检查，不在瞬态错误/超时时改写或降级元数据；目录重扫遇到不可见文件时仅从可见列表隐藏（保留 sidecar 记录），权限/目录恢复后重扫立即恢复原线上歌曲身份；移除 `DownloadedSongsPage` 中的「失效记录」横幅。
- **空 hash 复合回退键、UI 重下守卫与原子替换**：`DownloadIndex.keyFor` 在 `hash` 为空时回退到 `source:id:albumId:title:artist` 复合键（非空 `hash` 100% 向后兼容）；7 个歌曲列表页统一接入 `buildSongDownloadAction` 重下确认弹窗；显式 `force: true` 重下先写入暂存文件再原子替换原托管路径（扩展名/音质标签变化则在索引持久化后删除旧托管文件），不产生 `(1)` 孤儿文件，失败或取消自动恢复先前已完成记录。

**Non-Goals：**

- 不改变播放缓存（`ka_music_play_cache_index`）的分池、校验、单删、清空与 LRU 淘汰规则。
- 不改变跨目录文件保护边界：符号链接、子目录、根目录外文件、被其他条目共用的路径仍严格受保护，不会被删除。
- 不改变 `DownloadController.downloadedSongs` / `discoveredSongs` / `downloadEntries` 的数据访问兼容性（如 `LocalMusicController` 合并逻辑）。
- 不引入全文件哈希校验、新存储键或破坏旧索引结构的迁移脚本。

## 升级与存储兼容

对照[存储台账](../architecture/storage-schema.md)：

| 项目 | 旧格式 / 旧行为 | 新格式 / 新行为 | 读写顺序与失败保留 |
| --- | --- | --- | --- |
| `ka_music_downloads_index` | JSON 数组，条目含 `song`、`quality`、`filePath`、`downloadedAt` 和可选 `playbackStamp` | JSON 数组，条目含 `song`、`quality`、`filePath`、`downloadedAt`；不再写入 `playbackStamp` | 恢复时静默忽略旧 `playbackStamp`（不报错、不拒绝）；旧空 hash 歌曲按复合键保留而不丢弃；写盘失败保留旧内存状态与磁盘文件 |
| 覆盖升级与回滚 | 旧版下载记录可直接恢复 | 同包覆盖升级后默认可用、可单删、可一键清空；无 `playbackStamp` 的新记录回退旧版时，旧版按「缺少状态首次通过即补记」兼容读取 | 零迁移成本，无需重新下载或清应用数据 |

## 接口与文件所有权

| 规则与文件 | 唯一修改方 | 调用方及输入输出 | 失败、取消、重启后的状态 |
| --- | --- | --- | --- |
| Sidecar 索引、复合回退键、重下备份 | `lib/services/download_index.dart` | `DownloadController`、`DownloadScheduler`；`keyFor(song)`、`restore()`、`removeDiscovered()`、`setRedownloadBackup()` | 忽略旧 `playbackStamp`；重下期间并发持久化自动回写旧已完成记录 |
| 轻量音频校验 | `lib/services/download_file_verifier.dart` | `DownloadController.localPathFor`、`DownloadScheduler`；`check(entry, {checkTimeout}) -> Future<bool?>` | 超时或瞬态 IO 错误返回 `null`，不降级索引 |
| 托管路径原子替换与空 hash 命名 | `lib/services/download_service.dart` | `DownloadScheduler`；`replaceManagedDownloadFile(...)`、`fileNameFor`、`cacheKeyFor` | 目标为符号链接/目录/根外/受保护路径时拒绝替换并清理暂存文件 |
| 显式重下、原子替换与失败回滚 | `lib/services/download_scheduler.dart` | `DownloadController.download(..., {bool force = false})` | 失败或取消恢复 `previousCompleted` 并持久化，不遗留 `(1)` 孤儿文件 |
| 统一管理与安全清理边界 | `lib/controllers/download_controller.dart` | `DownloadedSongsPage`、`PlayerController`、`LocalMusicController`；`deleteDownload`、`clearAllDownloads({bool includeDiscovered = false})`、`discoveredSongs` | 未关联单删不删 `.lrc`；默认清空保留未关联音频；权限暂失保留 sidecar 元数据 |
| 统一列表、单删与清空弹窗 | `lib/ui/pages/downloaded_songs_page.dart` | 路由「我的 → 已下载」 | 无「目录中的音乐」分组与「失效记录」横幅；保留 `partialScan` 提示 |
| 重下确认守卫 | `lib/ui/widgets/song_action_sheets.dart` 及 7 个歌曲列表页 | `buildSongDownloadAction` / `handleSongDownloadTap` | 取消不触发下载；确认后调用 `download(song, quality, force: true)` |

## 可观察验收

| 入口与前置数据 | 操作与命中分支 | 可观察副作用及应保留项 | 能抓住回归的测试或实测步骤 |
| --- | --- | --- | --- |
| 统一列表与未关联单删 | 已下载页同时存在受管下载与目录中未关联音频；在菜单触发单删 | 同属单一「已下载」列表，未关联项显示 `本地文件` 徽标；弹窗展示完整路径；确认后仅删托管根目录直属普通音频，不删 `.lrc`，符号链接与根外文件受保护 | `test/download_page_test.dart`、`test/download_controller_test.dart` |
| 安全清空与可选全清 | 分别在默认未勾选和勾选「同时清空目录中其他音频文件」下执行清空 | 默认仅清受管下载与未共用 `.lrc`，保留未关联音频与在途任务；勾选后连同托管根目录内未关联直属音频一并清理，仍跳过 `.lrc`、符号链接和根外文件 | `test/download_page_test.dart`、`test/download_controller_test.dart` |
| 点播稳定性与空 hash 键 | 已有下载音频被修改 mtime/内容后点播；两首空 hash 歌曲先后下载并重启恢复 | 点播仍直接命中本地音频，不触发 `playbackStamp` 降级；两首空 hash 歌曲独立保存与恢复，不互相覆盖 | `test/download_controller_test.dart`、`test/source_change_queue_test.dart` |
| 原子重下与 UI 守卫 | 已下载歌曲点「已下载」菜单，先取消再确认重下；分别验证同扩展名替换、换音质/扩展名替换、失败与取消回滚 | 未确认不触发重下；确认重下原地替换或清理旧文件，不留 `(1)` 孤儿；失败/取消保留原有效记录与文件 | `test/download_controller_test.dart`、`test/download_page_test.dart` |
| 权限暂失与目录恢复 | 将托管下载目录临时移走并重扫，再恢复目录并重扫 | 目录不可见时隐藏条目且无「失效记录」横幅，sidecar 元数据完整保留；目录恢复后重扫立即恢复原线上歌曲身份与离线点播 | `test/download_recovery_test.dart`、`test/download_page_test.dart` |

验证结果：`dart format`、`dart run tool/check_version.dart`、`flutter analyze` 与 `bash tool/test.sh all` 全部通过（macOS/Android 真机权限切换与实际出声仍按[验收指南](../testing/acceptance.md)另行复验）。
