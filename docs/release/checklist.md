# 构建、发布与恢复

## 判断产物能否交付

| 入口 | 执行范围 | 可用产物与限制 |
| --- | --- | --- |
| [Android](../../.github/workflows/flutter-ci.yml) | PR、推送到 `master`、`v*` 标签或手动触发。锁定依赖、分析、全量测试和 APK 验证 | PR 只构建 debug APK，不上传 `kgka-music-release-apk`。无签名配置时仅上传调试签名测试包。仅使用完整正式签名配置且验包通过的 `v*` 标签可发布 APK 与 `.sha256` 到 GitHub Release |
| [iOS](../../.github/workflows/ios-build.yml) | 推送到 `master`、`main`、`v*` 标签或手动触发。在临时目录生成 iOS 工程，替换构建副本中的 `ios/`，运行共用检查 | IPA 未签名。仓库中单独改动原生工程不会自动进入这个包，需核对生成后的配置 |
| [Windows](../../.github/workflows/windows-build.yml) | PR、推送到 `master` / `main`、`v*` 标签或手动触发。锁定依赖、分析、播放、下载及文件定位测试、构建 | x64 ZIP，需整包解压验证启动、音频和中文路径。交互测试不覆盖原生播放 |
| [Linux](../../.github/workflows/linux-build.yml) | PR、推送到 `master` / `main`、`v*` 标签或手动触发。安装 `libmpv-dev` 及 Linux 桌面依赖，锁定依赖并构建 | Linux x64 `.tar.gz` 与 `.sha256` 工件（仅 `v*` 标签上传 Release），需在目标发行版验证启动、音频和中文路径 |
| [macOS](../../.github/workflows/macos-build.yml) | PR、功能分支（`D/**`）、`master` / `main`、`v*` 标签或手动触发。锁定依赖、分析、全量测试、构建、Ad-hoc 签名校验与 DMG + `.sha256` 封装（保留运行记录，构建工件保留 30 天） | 非沙盒 Ad-hoc 签名 DMG 与 SHA-256 校验文件（仅 `v*` 标签上传 Release）。配合官方仓库 [install_macos.sh](../../tool/install_macos.sh)（按单个 Release asset 对象结构化匹配 DMG 与官方 SHA-256，支持 `--cn` 镜像下载、暂存区校验与原子回滚升级） |

五个平台的工作流在 `refs/tags/v*` 上分别向 GitHub Release 上传资产，可能只有部分成功。**验证候选版本时先在分支构建，发布条件满足后再打发布标签。** 单个平台的绿色检查不能证明所有资产齐全。其他平台单独说明构建和测试依据。

## 候选版本

1. 确定目标提交、平台、变更清单、上一可用版本和恢复方案。对照目标分支核查依赖。只在实际发布时更新对应版本。[安卓更新日志](../../update.md)由仓库所有者人工维护，记录用户可见的变化、限制与升级说明。版本检查脚本不校验更新日志。
2. 分别核对 [pubspec.yaml](../../pubspec.yaml) 的版本名与构建号、[Android 构建配置](../../android/app/build.gradle.kts)的包名与 `versionCode`、[应用内更新](../../lib/models/app_version.dart)读取的 [AppConfig.appVersionCode](../../lib/config/app_config.dart)。系统覆盖安装和应用内更新比较的是两套值。核对候选包的实际输出，不根据版本名推算。
3. 按[验收指南](../testing/acceptance.md)执行本次受影响场景。涉及存储时，使用可恢复的测试副本，保留同包升级前后、跨包找回、断网首播和清理前后的独立证据。误删、错绑、核心流程不可用或升级兼容性未确认时，停止发布受影响的版本。
4. 在候选记录中保留提交、版本、渠道、产物摘要、签名证书指纹、场景结果、已知限制和恢复版本。复核安装包与通过验收的版本一致。不要记录签名口令、原始账号数据或未脱敏的下载地址。

### 防止误提交签名密钥

- [ ] 提交前和发布候选版时，在仓库根目录运行 `dart run tool/check_version.dart`。[静态检查](../../tool/check_version.dart)按文件名检查 Git 已跟踪及未被忽略的未跟踪文件，拦截 `*.keystore`、`*.jks`、`*.p12`、`*.pfx`、`*.pem` 和 `key.properties`。
- [ ] 用 `git diff --cached --name-status` 复核暂存清单，并核对候选分支相对目标分支的新增及改名文件。发现密钥、签名配置或明文口令立即停止提交和发布，改用受控 Secret。文件名检查无法发现写进普通源码的口令。
- [ ] 仓库根目录既有的 `buildKey.keystore` 暂留待正式证书核验。仅该路径按名称豁免，禁止新增副本、替换原件或用作 CI 回退。由获授权的发行负责人核实用途、授权和保管历史，对照可信发行记录核验正式证书指纹。证书身份未确认时停止发布。

### Android 构建与独立复查

**先核对签名路径。** 推送到 `master`、推送 `v*` 标签或手动触发时，按下表选择签名。四项受控 Secret 配齐后，[签名脚本](../../tool/configure_android_signing.sh)将 `ANDROID_KEYSTORE_BASE64` 解码到 `android/release.keystore`，确认文件存在后用 Java `Properties.store` 写入 `key.properties`。[Gradle](../../android/app/build.gradle.kts#L26) 用 `rootProject.file(...)` 从 `android/` 解析 `storeFile`。

| Secret 状态 | 工作流行为 | `storeFile` |
| --- | --- | --- |
| `ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD` 全部提供 | 解码写入 `android/release.keystore`，检查文件存在后写入 `android/key.properties` | `release.keystore` |
| 四项全空 | 复用缓存的 `~/.android/debug.keystore`，构建 release APK，验包后只上传 `kgka-music-debug-signed-apk` 测试工件，标签也不发布 | 不适用 |
| 只提供部分配置，或别名、任一密码仅含空白 | 输出 `::error::...` 并退出 1，不生成 `key.properties`，不构建或上传正式 APK | 不适用 |

运行 [`bash tool/test_android_signing.sh`](../../tool/test_android_signing.sh) 在临时目录用合成数据验证四项配置的所有有无组合。工作流不回退到仓库内的密钥。存在性检查不能确认注入文件有效或获准用于发行。

**构建后核对实际产物。** PR 的 debug APK 仅用于检查，不上传名为 `kgka-music-release-apk` 的工件。仅 [CI 正式构建](../../.github/workflows/flutter-ci.yml)传入 `-PrequireReleaseSigning=true`。签名配置不完整或密钥文件缺失时，[Gradle](../../android/app/build.gradle.kts#L30-L36) 立即终止构建。正式构建设置 `REQUIRE_RELEASE_SIGNING=true`，验包时拒绝标准 Android Debug 证书。正式资产名取自 `pubspec.yaml` 的版本，生成 `kgmusic_android_v<版本>.apk` 和同名 `.apk.sha256`，校验文件记录重命名后的 APK。本地 `bash tool/check.sh --apk` 在配置不完整时仍可回退到 debug 签名。

```bash
bash tool/check.sh --apk
apk=build/app/outputs/flutter-apk/app-release.apk
bash tool/verify_apk.sh "$apk"
shasum -a 256 "$apk"
```

1. [独立复查脚本](../../tool/verify_apk.sh)校验签名有效性和预期包名，默认 `com.hoilai.mm.music`。自定义包名时沿用构建时的 `ORG_GRADLE_PROJECT_customPackageName`。从输出的 `package` 和 `native-code` 核对版本名、`versionCode` 和 ABI。
2. **调试签名的 release 包仅用于测试。** 正式候选包须由获授权的发行负责人将签名证书 SHA-256 指纹与可信发行记录比对。APK 文件摘要用于确认交付的是同一份产物，不能代替证书指纹。证书身份未确认时停止发布。
3. 在隔离 Android 真机上用与上一正式版同包名、同签名且 `versionCode` 递增的候选包覆盖安装，保留应用数据，按[两条安装路径与数据保护](../testing/acceptance.md#两条安装路径与数据保护)核对下载索引、文件归属和离线首播。异包新装、同包名的调试包或脚本验签通过均不能证明正式版覆盖升级成功。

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
