#!/usr/bin/env bash
# 使用隔离文件和模拟 Release，运行真实安装脚本，到挂载边界即停止。
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir "$root/apps"
dmg="$root/KA Music.dmg"
printf 'sample' > "$dmg"
hash=$(shasum -a 256 "$dmg" | awk '{print $1}')

check_install() {
  local expected=$1
  shift
  local status=0
  (
    hdiutil() { echo 'MOUNT_BOUNDARY'; exit 88; }
    curl() {
      if [[ "$*" == *api.github.com* ]]; then
        printf '{"assets":[{"name":"app.ipa","digest":"sha256:%064d","browser_download_url":"https://example.test/ios"},{"name":"kgmusic_macos_test.dmg","digest":"sha256:%s","browser_download_url":"https://example.test/mac"}]}' 0 "$hash"
      else
        [[ "$*" == *example.test/mac* ]] || exit 89
        cp "$dmg" "${!#}"
      fi
    }
    source tool/install_macos.sh --dir "$root/apps" "$@"
  ) > "$root/log" 2>&1 || status=$?
  if [[ $expected == pass ]]; then
    [[ $status == 88 ]] && grep -q 'MOUNT_BOUNDARY' "$root/log" &&
      grep -q 'SHA-256 校验通过' "$root/log" && return 0
  else
    [[ $status == 1 ]] && ! grep -q 'MOUNT_BOUNDARY' "$root/log" &&
      grep -q '❌' "$root/log" && return 0
  fi
  cat "$root/log" >&2
  exit 1
}

for line in 'broken' "$hash  other.dmg" "$(printf '%064d' 0)  KA Music.dmg"; do
  printf '%s\n' "$line" > "$dmg.sha256"
  check_install reject --dmg "$dmg"
done
for line in "$hash" "$hash  KA Music.dmg"; do
  printf '%s\n' "$line" > "$dmg.sha256"
  check_install pass --dmg "$dmg"
done
check_install pass --cn
echo 'macOS 安装摘要检查通过'
