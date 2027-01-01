#!/usr/bin/env bash
# 在仓库外覆盖四项 Secret 的所有有无组合，不使用真实凭据。
set -euo pipefail
configure="$(cd "$(dirname "$0")" && pwd)/configure_android_signing.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir android
export GITHUB_OUTPUT="$work/output"

for mask in {0..15}; do
  export KEYSTORE_B64='' STORE_PASSWORD='' KEY_ALIAS='' KEY_PASSWORD=''
  if (( mask & 1 )); then KEYSTORE_B64='dGVzdA=='; fi
  if (( mask & 2 )); then STORE_PASSWORD='test store'; fi
  if (( mask & 4 )); then KEY_ALIAS='test alias'; fi
  if (( mask & 8 )); then KEY_PASSWORD='test key'; fi
  : > "$GITHUB_OUTPUT"
  if bash "$configure" > log 2>&1; then
    case "$mask" in
      0) grep -qx 'release_signed=false' "$GITHUB_OUTPUT" ;;
      15)
        grep -qx 'release_signed=true' "$GITHUB_OUTPUT"
        grep -qx 'storeFile=release.keystore' android/key.properties
        [[ $(cat android/release.keystore) == test ]]
        ;;
      *) echo "部分签名配置未被拒绝 (mask=$mask)" >&2; exit 1 ;;
    esac
  else
    if (( mask == 0 || mask == 15 )); then cat log >&2; exit 1; fi
    grep -q '缺少 Secret' log
    [[ ! -s "$GITHUB_OUTPUT" ]]
  fi
  if (( mask != 15 )); then
    [[ ! -e android/key.properties && ! -e android/release.keystore ]]
  fi
done
