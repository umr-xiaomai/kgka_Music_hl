#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
apk=false
macos=false
for target in "$@"; do
  case "$target" in
    --apk) apk=true ;;
    --macos) macos=true ;;
    *) echo 'Usage: bash tool/check.sh [--apk] [--macos]' >&2; exit 2 ;;
  esac
done
flutter --no-version-check pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed lib test tool
dart run tool/check_version.dart
flutter --no-version-check analyze --no-pub --no-fatal-infos
bash tool/test.sh all
if [[ "$(uname -s)" == Darwin ]]; then
  bash tool/test_install_macos.sh
fi
if "$apk"; then
  flutter --no-version-check build apk --release --no-pub
  bash tool/verify_apk.sh build/app/outputs/flutter-apk/app-release.apk
fi
if "$macos"; then
  flutter --no-version-check build macos --release --no-pub
  bash tool/verify_macos.sh "build/macos/Build/Products/Release/KA Music.app"
fi
