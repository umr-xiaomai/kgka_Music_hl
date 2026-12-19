#!/usr/bin/env bash
# 供本地与 macOS CI 共用：执行免付费证书 Ad-hoc 深度签名并核对包标识、ATS、URL Scheme 与签名完整性。
set -euo pipefail

if [[ $# -ne 1 || ! -d "$1" ]]; then
  echo 'Usage: bash tool/verify_macos.sh "build/macos/Build/Products/Release/KA Music.app"' >&2
  exit 2
fi

app=$1
plist="$app/Contents/Info.plist"
if [[ ! -f "$plist" ]]; then
  echo "缺少 $plist，产物不是完整的 macOS .app 包" >&2
  exit 1
fi

expected_id=${KA_MACOS_BUNDLE_ID:-com.hoilai.mm.music}
actual_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist")
if [[ "$actual_id" != "$expected_id" ]]; then
  echo "macOS Bundle ID ($actual_id) 与预期 $expected_id 不一致" >&2
  exit 1
fi

ats=$(/usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity:NSAllowsArbitraryLoads" "$plist" 2>/dev/null || echo "")
if [[ "$ats" != "true" ]]; then
  echo "Info.plist 缺少 NSAppTransportSecurity.NSAllowsArbitraryLoads = true（酷狗 HTTP 音频源会被 ATS 拦截）" >&2
  exit 1
fi

scheme=$(/usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes:0:CFBundleURLSchemes:0" "$plist" 2>/dev/null || echo "")
if [[ "$scheme" != "kgka" ]]; then
  echo "Info.plist 缺少 kgka:// URL Scheme 声明（当前：$scheme）" >&2
  exit 1
fi

# 清理构建期扩展属性并执行免费 Ad-hoc 深度签名（满足 Apple Silicon amfid 强制签名要求）
xattr -cr "$app"
sign_identity=${KA_MACOS_CODESIGN_IDENTITY:--}
codesign --force --deep --sign "$sign_identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

exec_name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist")
exec_bin="$app/Contents/MacOS/$exec_name"
if [[ ! -x "$exec_bin" ]]; then
  echo "缺少可执行文件：$exec_bin" >&2
  exit 1
fi

echo "✅ macOS 产物校验通过："
echo "   App:       $app"
echo "   Bundle ID: $actual_id"
echo "   Archs:     $(lipo -archs "$exec_bin" 2>/dev/null || file -b "$exec_bin")"
echo "   Identity:  $sign_identity"
