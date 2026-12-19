#!/usr/bin/env bash
# 将校验通过的 macOS KA Music.app 打包为带 /Applications 软链与免证书指引的 .dmg 镜像。
set -euo pipefail
cd "$(dirname "$0")/.."

app=${1:-build/macos/Build/Products/Release/KA Music.app}
if [[ ! -d "$app" ]]; then
  echo "未找到 $app，请先执行 flutter build macos --release" >&2
  exit 1
fi

bash tool/verify_macos.sh "$app"

ver=$(sed -n 's/^version:[[:space:]]*\([^[:space:]#]*\).*/\1/p' pubspec.yaml | head -n 1)
: "${ver:?pubspec.yaml 缺少版本号}"
out_dmg=${2:-"kgmusic_macos_v${ver}.dmg"}

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT

cp -R "$app" "$staging/KA Music.app"
ln -s /Applications "$staging/Applications"

cat > "$staging/首次打开说明.txt" <<'EOF'
KA Music macOS 版 — 首次打开说明（个人开源免费构建）
==================================================

1. 请先将左侧的「KA Music.app」拖入右侧的「Applications（应用程序）」文件夹。

2. 由于本软件为个人开源项目，未购买 $99/年 Apple 开发者公证证书，
   通过浏览器直接下载后，macOS 可能会提示“已损坏”或“无法验证开发者”。

3. 任选以下任意一种方式即可永久放行（仅首次需要）：

   【方式 A · 终端一行放行（最快，推荐）】
   打开「终端 (Terminal)」，粘贴并回车：
     xattr -cr "/Applications/KA Music.app"

   【方式 B · 系统设置图形界面（macOS 15 Sequoia 及以上）】
   先双击一次「KA Music」，弹出拦截提示后点击「完成」，
   再打开「系统设置 → 隐私与安全性」，拉到底部点击「仍要打开」。

   【方式 C · 下次升级免弹窗安装】
   从官方仓库检出或下载可信脚本后运行（支持 --cn 国内镜像加速下载 DMG，并校验官方 SHA-256）：
     bash tool/install_macos.sh --cn
EOF

rm -f "$out_dmg" "${out_dmg}.sha256"
hdiutil create \
  -volname "KA Music ${ver}" \
  -srcfolder "$staging" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$out_dmg"

sha=$(shasum -a 256 "$out_dmg" | awk '{print $1}')
printf '%s  %s\n' "$sha" "$(basename "$out_dmg")" > "${out_dmg}.sha256"
size=$(du -h "$out_dmg" | cut -f1)
echo "✅ DMG created: $out_dmg ($size)"
echo "   SHA-256:  $sha"
echo "   Checksum: ${out_dmg}.sha256"
