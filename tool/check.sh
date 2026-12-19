#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --apk && $1 != --macos ) ]]; then
  echo 'Usage: bash tool/check.sh [--apk|--macos]' >&2
  exit 2
fi
flutter --no-version-check pub get --enforce-lockfile
flutter --no-version-check analyze --no-pub --no-fatal-infos
flutter --no-version-check test --no-pub -r expanded
if [[ "$(uname -s)" == Darwin ]]; then
  bash tool/test_install_macos.sh
fi
if [[ ${1:-} == --apk ]]; then
  flutter --no-version-check build apk --release --no-pub
  bash tool/verify_apk.sh build/app/outputs/flutter-apk/app-release.apk
elif [[ ${1:-} == --macos ]]; then
  flutter --no-version-check build macos --release --no-pub
  bash tool/verify_macos.sh "build/macos/Build/Products/Release/KA Music.app"
fi
