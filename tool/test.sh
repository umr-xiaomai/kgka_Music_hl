#!/usr/bin/env bash
# 日常按场景或业务域选文件；交付时仍由 Flutter 递归发现全部测试。
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
  echo 'Usage: bash tool/test.sh [--list] [scope ...]'
  echo '默认运行 flows。可合并 rules、playback、downloads、library、discovery、platform 和 settings。'
  echo 'all 单独使用，由 Flutter 发现全部测试。--list 无 scope 时列出 all，传入 scope 时只列出对应文件。'
}
list=false
if [[ ${1:-} == --list ]]; then
  list=true
  shift
fi
if [[ $# == 0 ]]; then
  if "$list"; then
    set -- all
  else
    set -- flows
  fi
fi

# 文件可以属于多个业务域。先合并去重，再启动一次 Flutter。
suites=()
for scope in "$@"; do
  case "$scope" in
    flows)
      suites+=(test/flows/*_test.dart test/{favorite_feedback,library_batch_delete}_test.dart) ;;
    rules)
      suites+=(test/{audio_quality,quality_policy,playback_guard,shuffle_cycle,lyric_timeline}_test.dart
               test/{folder_filter,song_models,song_from_search,release_date,version_sync}_test.dart) ;;
    playback)
      suites+=(test/{audio_*,playback_*,player_*,source_*,*lyrics,lyric_timeline}_test.dart
               test/{song_recognition_service,song_recognition_page}_test.dart
               test/{artwork_background_*,cover_*,crossfade_artwork_rotation}_test.dart
               test/{completion_double_switch,deep_link,listen_time_api,mini_player_cover,playlist_playback_order}_test.dart
               test/{quality_policy,shuffle_cycle,song_url,netease_song_url,url_warm_cache,next_track_prebuffer,rhythm_hold,performance_hotpath,blurred_lyric_view}_test.dart
               test/flows/{playback,lyrics,downloads}_test.dart) ;;
    downloads)
      suites+=(test/{download_*,folder_filter,id3_tag_writer,local_*,macos_download_library}_test.dart
               test/{playlist_download_lifecycle,toast_lifecycle,android_platform_fixes}_test.dart
               test/flows/downloads_test.dart) ;;
    library)
      suites+=(test/{account_session,session_cleanup,comment_page_header,favorite_feedback,library_batch_delete,local_songs_page,playlist_*}_test.dart
               test/{user_playlists_paging,browse_refresh,file_cache_store,network_contract,deep_link,widget_sync_service}_test.dart
               test/flows/{import,playback}_test.dart) ;;
    discovery)
      suites+=(test/{artist_*,browse_refresh,home_autoplay,home_partial_failure,rank_page,search_*,song_*,netease_song_url}_test.dart
               test/{pinyin_sort,release_date,network_contract,scroll_to_top_button,api_drift_checker}_test.dart
               test/{discovery_api,home_discovery_entries,playlist_plaza_page,scene_music_page,singer_list_page}_test.dart) ;;
    platform)
      suites+=(test/{android_*,desktop_*,app_events,deep_link,widget_sync_service,bluetooth_lyrics,performance_hotpath}_test.dart
               test/{macos_download_library,local_music_desktop_scan,player_desktop_lyrics}_test.dart
               test/{player_interaction,audio_route_monitor,audio_interruption,app_update_service}_test.dart
               test/flows/{lyrics,playback}_test.dart) ;;
    settings)
      suites+=(test/{settings_ui,settings_slider_tile,font_theme,theme_mode,log_service,network_contract,search_ui_settings,toast_lifecycle,android_player,song_action_sheet}_test.dart) ;;
    all)
      if [[ $# != 1 ]]; then usage >&2; exit 2; fi
      if "$list"; then
        find test -type f -name '*_test.dart' | sort
        exit
      fi
      suites=(test) ;;
    --help|-h) usage; exit ;;
    *) usage >&2; exit 2 ;;
  esac
done

files=()
while IFS= read -r path; do
  if [[ ! -e "$path" ]]; then echo "找不到测试 $path" >&2; exit 1; fi
  files+=("$path")
done < <(printf '%s\n' "${suites[@]}" | sort -u)
if "$list"; then printf '%s\n' "${files[@]}"; exit; fi

if [[ ! -f .dart_tool/package_config.json ]]; then
  flutter --no-version-check pub get --enforce-lockfile
fi
echo "Flutter 测试范围 $*"
log=$(mktemp "${TMPDIR:-/tmp}/ka-tests.XXXXXX")
if flutter --no-version-check test --no-pub -r expanded "${files[@]}" >"$log" 2>&1; then
  tail -n 1 "$log"
  rm "$log"
else
  status=$?
  # Flutter 的失败汇总带测试名；完整日志保留断言、堆栈和异步事件。
  if [[ -n ${CI:-} ]]; then
    cat "$log"
  else
    grep -F ' [E]' "$log" || true
    tail -n 60 "$log"
  fi
  echo "完整日志 $log" >&2
  exit "$status"
fi
