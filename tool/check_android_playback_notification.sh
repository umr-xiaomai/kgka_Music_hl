#!/usr/bin/env bash
# 在已连接的测试设备播放时检查系统发布结果，不操作应用、通知或用户设置。
set -euo pipefail
serial=${1:?用法: bash tool/check_android_playback_notification.sh SERIAL PACKAGE dual或standard}
package=${2:?需要指定测试包名}
mode=${3:?需要指定 dual 或 standard}
[[ $mode == dual || $mode == standard ]] || exit 2
adb -s "$serial" shell dumpsys media_session | awk -v pkg="$package" '
  $1 == "package=" pkg { found = 1; next }
  found && /state=PlaybackState/ { playing = /state=PLAYING\(3\)|state=3,/; found = 0 }
  END { if (!playing) {print "请先在目标应用播放测试曲"; exit 1} }
' || exit 1
adb -s "$serial" shell dumpsys notification | awk -v pkg="$package" -v mode="$mode" '
  /NotificationRecord\(/ {
    target = index($0, "pkg=" pkg " ") > 0
    if (!target) next
    if (index($0, "channel=kgka_music_hl.playback ")) media++
    if (index($0, "channel=kgka_music_hl.playback_controls ")) {
      controls++
      if (index($0, "contentView=" pkg "/")) custom++
    }
  }
  END {
    printf "系统媒体通知 %d，通知中心播控 %d\n", media, controls
    if (media != 1 || controls != (mode == "dual" ? 1 : 0) || controls != custom) exit 1
  }
'
