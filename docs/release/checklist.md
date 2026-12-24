# 构建、发布与恢复

## 判断产物能否交付

| 入口 | 执行范围 | 可用产物与限制 |
| --- | --- | --- |
| [Android](../../.github/workflows/flutter-ci.yml) | PR、推送到 `master` 或手动触发。锁定依赖、分析、全量测试、构建、验签和包名检查 | 提供 APK 工件。PR 跳过正式签名配置，缺少配置时 Gradle 会使用调试证书。此工作流不上传 GitHub Release |
| [iOS](../../.github/workflows/ios-build.yml) | 推送到 `master`、`main`、`v*` 标签或手动触发。在临时目录生成 iOS 工程，替换构建副本中的 `ios/`，运行共用检查 | IPA 未签名。仓库中单独改动原生工程不会自动进入这个包，需核对生成后的配置 |
| [Windows](../../.github/workflows/windows-build.yml) | 与 iOS 相同的触发范围。锁定依赖、分析、播放和下载交互测试、构建 | x64 ZIP，需整包解压验证启动、音频和中文路径。交互测试不覆盖原生播放 |
| [macOS](../../.github/workflows/macos-build.yml) | PR、功能分支（`D/**`）、`master` / `main`、`v*` 标签或手动触发。锁定依赖、分析、全量测试、构建、Ad-hoc 签名校验与 DMG + `.sha256` 封装（保留运行记录，构建工件保留 30 天） | 非沙盒 Ad-hoc 签名 DMG 与 SHA-256 校验文件（仅 `v*` 标签上传 Release）。配合官方仓库 [install_macos.sh](../../tool/install_macos.sh)（按单个 Release asset 对象结构化匹配 DMG 与官方 SHA-256，支持 `--cn` 镜像下载、暂存区校验与原子回滚升级） |

iOS、Windows 与 macOS 工作流在 `refs/tags/v*` 上分别向 GitHub Release 上传资产。三者独立执行，可能只有部分成功。**验证候选版本时先在分支构建，发布条件满足后再打发布标签。** 单个平台的绿色检查不能证明所有资产齐全。其他平台单独说明构建和测试依据。

## 候选版本

1. 确定目标提交、平台、变更清单、上一可用版本和恢复方案。对照目标分支核查依赖。只在实际发布时更新对应版本和[安卓更新日志](../../update.md)，保留用户可见的变化、限制与升级说明。
2. 分别核对 [pubspec.yaml](../../pubspec.yaml) 的版本名与构建号、[Android 构建配置](../../android/app/build.gradle.kts)的包名与 `versionCode`、[应用内更新](../../lib/models/app_version.dart)读取的 [AppConfig.appVersionCode](../../lib/config/app_config.dart)。系统覆盖安装和应用内更新比较的是两套值。核对候选包的实际输出，不根据版本名推算。
3. 按[验收指南](../testing/acceptance.md)执行本次受影响场景。涉及存储时，使用可恢复的测试副本，保留同包升级前后、跨包找回、断网首播和清理前后的独立证据。误删、错绑、核心流程不可用或升级兼容性未确认时，停止发布受影响的版本。
4. 在候选记录中保留提交、版本、渠道、产物摘要、签名证书指纹、场景结果、已知限制和恢复版本。复核安装包与通过验收的版本一致。不要记录签名口令、原始账号数据或未脱敏的下载地址。

### Android 构建与独立复查

```bash
bash tool/check.sh --apk
apk=build/app/outputs/flutter-apk/app-release.apk
bash tool/verify_apk.sh "$apk"
shasum -a 256 "$apk"
```

第二条脚本可独立检查已有产物。配置了 `ORG_GRADLE_PROJECT_customPackageName` 时用同一环境值复查，默认核对 `com.hoilai.mm.music`。通过表示签名校验有效且包名吻合。发布前还要将输出的证书 SHA-256 与可信发行记录核对，检查 ABI 和构建号。**调试签名的 release 构建仅用于测试。** 体验包与正式版包名不同时，无法用它证明正式版覆盖升级成功。

### macOS 本地签名与 DMG 封装

使用完整 Xcode 并完成首次启动配置。`xcodebuild -checkFirstLaunchStatus` 应返回 0。Flutter 3.47.2 使用 Swift Package Manager 集成此工程的插件，最低部署版本为 macOS 12.0。检查产物的 `LSMinimumSystemVersion` 与 Homebrew 模板是否一致。首次迁移工程后保留 Xcode 工程和 Scheme 的变更，排除 `Flutter/ephemeral`。

```bash
bash tool/check.sh --macos
bash tool/package_macos_dmg.sh "build/macos/Build/Products/Release/KA Music.app"
```

个人项目无需购买付费 Developer ID 证书：`tool/verify_macos.sh` 自动清理扩展属性并执行免费 Ad-hoc 深度签名（`codesign --force --deep --sign -`）及 Bundle ID / ATS / URL Scheme 校验。用户可通过 `tool/install_macos.sh`（支持 `--cn` 国内镜像加速并按资产对象强制核对官方 SHA-256）自动去除浏览器下载产生的 `com.apple.quarantine` 隔离属性，或拖入 `/Applications` 后执行 `xattr -cr "/Applications/KA Music.app"` 放行。本地 `--dmg` 安装发现同名 `.sha256` 后，文件不可读、格式错误、文件名不符或摘要不符都会中止。可用 `bash tool/test_install_macos.sh` 回归检查，测试在挂载前停止。若启用独立 Homebrew Tap，发布前必须将 [ka-music.rb](../../tool/homebrew/ka-music.rb) 的 `sha256` 固定为对应 Release `.dmg.sha256` 摘要，禁止使用 `:no_check`。

## 上线观察与回退

- 发布后用实际分发产物检查安装、登录、点播、后台恢复与本次改动入口。根据崩溃、重复提交、文件缺失、离线首播失败等反馈，核对受影响的版本、设备和触发条件。没有采集数据的指标标成未知。
- 出现数据损坏、误删或无法启动时，停止继续分发和推送更新。保留故障包、版本、脱敏日志和复现副本。检查各平台已上传资产，避免把部分成功当成全部发布完成。
- 使用隔离副本验证旧版读取能力。兼容时从上一可用提交构建修复版本，保持包名和签名并递增构建号。若数据已迁移且旧版无法读取，优先做前向兼容修复。不要默认降级安装、卸载、清数据或覆盖个人文件。
- 对原失败路径和相邻入口重新验收，再恢复分发。记录影响、原因、漏检环节、修复提交和对应回归用例。尚未解决的风险进入[改进清单](../roadmap/audit.md)。
