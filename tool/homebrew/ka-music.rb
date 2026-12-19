# Homebrew Cask 模板（适用于独立 homebrew-tap 仓库，支持零弹窗安装）
# 发布前必须将下方 `version` 与 `sha256` 更新为对应 Release 的
# `kgmusic_macos_v<version>.dmg.sha256` 真实 64 位摘要，严禁使用 `:no_check`。
# 用法示例：
#   brew tap Misaka066/tap
#   brew install --cask --no-quarantine ka-music

cask "ka-music" do
  version "5.0.0"
  sha256 "REPLACE_WITH_64_HEX_SHA256_FROM_RELEASE_DMG_SHA256"

  url "https://github.com/Misaka066/kgka_Music_hl/releases/download/v#{version}/kgmusic_macos_v#{version}.dmg"
  name "KA Music"
  desc "Cross-platform music player for macOS with menu bar lyrics and offline downloads"
  homepage "https://github.com/Misaka066/kgka_Music_hl"

  depends_on macos: ">= :monterey"

  app "KA Music.app"

  postflight do
    # 清除 Gatekeeper 隔离属性，个人 Ad-hoc 签名包可直接启动
    system_command "/usr/bin/xattr",
                   args: ["-cr", "#{appdir}/KA Music.app"],
                   sudo: false
  end

  zap trash: [
    "~/Library/Application Support/com.hoilai.mm.music",
    "~/Library/Caches/com.hoilai.mm.music",
    "~/Library/Preferences/com.hoilai.mm.music.plist",
    "~/Library/Saved Application State/com.hoilai.mm.music.savedState",
  ]
end
