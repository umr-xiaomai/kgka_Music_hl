# KA Music 开发与交付

从目标分支创建短分支。用[缺陷表单](.github/ISSUE_TEMPLATE/bug.yml)记录复现条件，或用[需求表单](.github/ISSUE_TEMPLATE/feature.yml)说明用户操作和预期结果。局部修改可直接写在 [PR](.github/PULL_REQUEST_TEMPLATE.md) 里。

## 找到要改的规则

| 问题 | 入口 |
| --- | --- |
| 用户操作与预期 | [播放、下载与本地音乐](docs/product/music-flows.md) · [账号、搜索、歌单与外设](docs/product/domain-rules.md) |
| 状态归属与兼容 | [架构总览](docs/architecture/overview.md) · [存储与平台](docs/architecture/storage-and-platforms.md) · [下载文件归属](docs/architecture/decisions/0001-download-ownership.md) |
| 网络请求与失败处理 | [接口契约](docs/api/contracts.md) · [酷狗后端 OpenAPI](api.json) |
| 验收与交付 | [测试与验收](docs/testing/acceptance.md) · [待验证风险](docs/roadmap/audit.md) · [发布与回退](docs/release/checklist.md) · [Android 更新记录](update.md) |

缺陷先从原入口复现，修复后用相同条件重跑。重构先记录行为和性能基线。改动共享状态、交互或持久化时，先明确谁写入、谁读取，以及失败、取消和重启后应保留什么。用隔离账号和可丢弃的文件验证。

## 选择检查

在仓库根目录执行。环境版本见 [Android CI](.github/workflows/flutter-ci.yml)。依赖变更需审阅 `pubspec.lock`。

| 目的 | 命令 |
| --- | --- |
| 日常业务回归 | `bash tool/test.sh`，按模块选跑见[验收指南](docs/testing/acceptance.md) |
| 应用交付 | `bash tool/check.sh` 安装锁定依赖、静态分析并运行全部 Flutter 测试 |
| 构建并校验 | 在交付命令上加 `--apk` 或 `--macos`。在 macOS 同时交付两端时运行 `bash tool/check.sh --apk --macos`，公共检查只执行一次 |

文档改动检查事实、链接与渲染。提交前执行 `git diff --check` 并检查暂存内容，排除密钥、用户数据、构建产物和本机配置。

## 提交评审

独立修改分开提交。依赖未合入分支时，在 PR 标明父分支和合入顺序，先对父分支审查，合入前再对最终目标核对完整差异。

PR 写清行为变化、验证结果、未覆盖条件与回退办法。截图、运行日志和本次测量数据附在 PR 或 Issue 中，先去除敏感信息。规则改变时更新对应文档，长期设计取舍写入架构决策。涉及误删、旧数据丢失或核心流程中断时，先停止交付并保留现场。
