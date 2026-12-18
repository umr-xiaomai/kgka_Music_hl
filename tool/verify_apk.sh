#!/usr/bin/env bash
# 供本地与 Android CI 共用。签名有效性与正式证书身份分别核对。
set -euo pipefail

if [[ $# -ne 1 || ! -s "$1" ]]; then
  echo 'Usage: bash tool/verify_apk.sh path/to/app.apk' >&2
  exit 2
fi
apk=$1
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
if [[ -z "$sdk" && -f android/local.properties ]]; then
  sdk=$(sed -n 's/^sdk.dir=//p' android/local.properties)
fi
if [[ -n "$sdk" && -d "$sdk/build-tools" ]]; then
  while IFS= read -r version; do
    dir="$sdk/build-tools/$version"
    if [[ -x "$dir/apksigner" && -x "$dir/aapt" ]]; then
      PATH="$dir:$PATH"
      break
    fi
  done < <(ls -1 "$sdk/build-tools" 2>/dev/null | sort -Vr)
fi
for tool in apksigner aapt; do
  command -v "$tool" >/dev/null || {
    echo "缺少 $tool，请检查 Android SDK Build Tools 和 ANDROID_HOME" >&2
    exit 1
  }
done

apksigner verify --print-certs "$apk"
info=$(aapt dump badging "$apk" | grep -E '^(package:|native-code:)')
printf '%s\n' "$info"
expected=${ORG_GRADLE_PROJECT_customPackageName:-com.hoilai.mm.music}
if [[ "$info" != "package: name='$expected' "* ]]; then
  echo "APK 包名与预期 $expected 不一致" >&2
  exit 1
fi
