# 仓库工作约定

- 开始前读 [开发与交付](CONTRIBUTING.md)，查看工作区状态、目标分支和本次涉及的真实入口。保留已有修改。
- 按[工程宪法](docs/CONSTITUTION.md)区分小修与需先写 [Spec](docs/specs/README.md) 的变更。涉及本地存储时，核对并按变更更新 [Schema 与迁移台账](docs/architecture/storage-schema.md)。
- 变更交互、数据或共享接口时，先按[架构总览](docs/architecture/overview.md)找到规则的持有者和读取方，写清可观察的验收结果。只在相关规则改变时更新对应文档。
- 缺陷先用原入口复现。测试文件和账号使用隔离环境，不操作个人歌单或下载目录。
- 在根目录按影响范围运行[验收检查](docs/testing/acceptance.md)。应用改动使用 `bash tool/check.sh`，Android 交付使用 `bash tool/check.sh --apk`。
- 交付时区分实现、验证和发布状态，注明未覆盖条件与影响。构建产物、密钥和个人环境配置不要提交。
