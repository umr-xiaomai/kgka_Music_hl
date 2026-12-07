import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../controllers/auth_controller.dart';
import '../controllers/player_controller.dart';
import '../models/music_models.dart';
import 'cover_service.dart';

/// 桌面小部件状态同步。
///
/// 监听播放器与登录态变化，把「当前歌曲 / 播放态 / 进度 / 封面 / 收藏」
/// 经 `kamusic/widget` 通道推给原生，由原生写入 SharedPreferences 并刷新
/// 已添加的小部件。
///
/// 刷新节奏：状态变化即时推送（120ms 防抖），播放期间每 15 秒补一次进度，
/// 避免 RemoteViews 高频刷新耗电。
class WidgetSyncService {
  WidgetSyncService({required this.player, required this.auth});

  static const _channel = MethodChannel('kamusic/widget');
  static const _progressInterval = Duration(seconds: 15);

  final PlayerController player;
  final AuthController auth;

  Timer? _debounce;
  Timer? _progressTimer;
  bool _pushing = false;
  bool _started = false;

  String? _coverSongKey;
  String? _coverPath;

  void start() {
    if (_started) return;
    _started = true;
    player.addListener(_schedulePush);
    auth.addListener(_schedulePush);
    _progressTimer = Timer.periodic(_progressInterval, (_) {
      if (player.isPlaying) _schedulePush();
    });
    _schedulePush();
  }

  void dispose() {
    player.removeListener(_schedulePush);
    auth.removeListener(_schedulePush);
    _debounce?.cancel();
    _progressTimer?.cancel();
  }

  void _schedulePush() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 120), _push);
  }

  Future<void> _push() async {
    if (_pushing) return;
    _pushing = true;
    try {
      final song = player.currentSong;
      final coverPath = song == null ? null : await _ensureCover(song);
      final durationMs = player.duration.inMilliseconds;
      final positionMs = player.position.inMilliseconds;
      await _channel.invokeMethod<void>('update', {
        'hasSong': song != null,
        'title': song?.title ?? '',
        'artist': song?.artist ?? '',
        'album': song?.albumName ?? '',
        'playing': player.isPlaying,
        'positionMs': positionMs.clamp(0, durationMs > 0 ? durationMs : positionMs),
        'durationMs': durationMs,
        'coverPath': coverPath ?? '',
        'liked': song != null && auth.isLiked(song),
        'loggedIn': auth.isLoggedIn,
      });
    } catch (_) {
      // 小部件同步失败不影响播放主流程。
    } finally {
      _pushing = false;
    }
  }

  /// 封面下载到缓存（切歌时才重新下载）；失败时清空避免显示上一首封面。
  Future<String?> _ensureCover(Song song) async {
    final url = CoverService.sized(song.coverUrl, 512);
    final key = song.hash.isNotEmpty ? song.hash : song.id;
    if (url == null || url.isEmpty) {
      _coverSongKey = key;
      _coverPath = null;
      return null;
    }
    if (key == _coverSongKey) return _coverPath;

    try {
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/kamusic_widget_cover.jpg');
      final response = await http
          .get(
            Uri.parse(url),
            headers: {'User-Agent': CoverService.imageUserAgent},
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        await file.writeAsBytes(response.bodyBytes, flush: true);
        _coverSongKey = key;
        _coverPath = file.path;
        return _coverPath;
      }
    } catch (_) {
      // 下载失败：本首歌不再重试，避免每次状态变化都发请求。
    }
    _coverSongKey = key;
    _coverPath = null;
    return null;
  }
}
