import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../controllers/auth_controller.dart';
import '../controllers/player_controller.dart';
import '../models/music_models.dart';
import 'cover_service.dart';

/// Android 桌面小部件状态同步。
///
/// 监听播放器与登录态变化，把「当前歌曲 / 播放态 / 进度 / 封面 / 收藏」
/// 经 `kgka_music_hl/widget` 通道推给原生，由原生写入 SharedPreferences 并刷新
/// 已添加的小部件。
///
/// 刷新节奏：状态变化即时推送（120ms 防抖），播放期间每 15 秒补一次进度，
/// 避免 RemoteViews 高频刷新耗电。
class WidgetSyncService {
  WidgetSyncService({
    required this.player,
    required this.auth,
    Future<Directory> Function()? tempDirProvider,
  }) : _tempDirProvider = tempDirProvider ?? getTemporaryDirectory;

  /// 与原生 MainActivity 注册的通道名必须完全一致，测试会校验两者。
  static const channelName = 'kgka_music_hl/widget';
  static const _channel = MethodChannel(channelName);
  static const _progressInterval = Duration(seconds: 15);

  final PlayerController player;
  final AuthController auth;
  final Future<Directory> Function() _tempDirProvider;

  Timer? _debounce;
  Timer? _progressTimer;
  bool _pushing = false;
  bool _pushQueued = false;
  bool _started = false;

  static const _localMusicChannel = MethodChannel('kgka_music_hl/local_music');
  static const _maxCoverRetries = 3;
  static const _coverRetryCooldown = Duration(seconds: 10);

  String? _coverSongKey;
  String? _coverPath;
  bool _ownsCoverFile = false;
  int _coverFailCount = 0;
  DateTime? _coverRetryAfter;

  void start() {
    // 仅 MainActivity 注册该通道。其他平台不订阅状态，不定时取封面。
    if (_started || kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _started = true;
    player.addListener(_schedulePush);
    auth.addListener(_schedulePush);
    _progressTimer = Timer.periodic(_progressInterval, (_) {
      if (player.isPlaying) _schedulePush();
    });
    _schedulePush();
  }

  void dispose() {
    if (!_started) return;
    _started = false;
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
    // 切歌瞬间若上一首封面仍在下载，丢弃本次会造成小部件封面/标题停在上一首。
    // 排队标记保证当前完成后立即再推一次。
    if (_pushing) {
      _pushQueued = true;
      return;
    }
    _pushing = true;
    try {
      final song = player.systemMediaSong;
      final coverPath = song == null ? null : await _ensureCover(song);
      if (!_started) return;
      if (!identical(player.systemMediaSong, song)) {
        // 封面准备期间已切歌，放弃推送过期曲目并立即重排最新曲目。
        _pushQueued = true;
        return;
      }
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
    } catch (e) {
      debugPrint('[WidgetSync] push failed: $e');
    } finally {
      _pushing = false;
      if (_started && _pushQueued) {
        _pushQueued = false;
        _schedulePush();
      }
    }
  }

  /// 封面准备到本地缓存文件（支持 http(s) / file:// / content://）。
  ///
  /// 短暂失败允许有限次数冷却重试，不永久钉死为无封面。
  Future<String?> _ensureCover(Song song) async {
    final key = song.hash.isNotEmpty ? song.hash : song.id;
    final raw = song.coverUrl?.trim();
    if (raw == null || raw.isEmpty) {
      _resetCoverFailure();
      _coverSongKey = key;
      _coverPath = null;
      _ownsCoverFile = false;
      return null;
    }

    if (key == _coverSongKey) {
      if (_coverPath != null) return _coverPath;
      final retryAfter = _coverRetryAfter;
      if (_coverFailCount >= _maxCoverRetries ||
          (retryAfter != null && DateTime.now().isBefore(retryAfter))) {
        return null;
      }
    } else {
      _resetCoverFailure();
    }

    try {
      if (raw.startsWith('file://')) {
        final localFile = File.fromUri(Uri.parse(raw));
        if (await localFile.exists()) {
          _deleteOldCover(except: localFile.path);
          _coverSongKey = key;
          _coverPath = localFile.path;
          _ownsCoverFile = false;
          _resetCoverFailure();
          return _coverPath;
        }
        _coverSongKey = key;
        _coverPath = null;
        _ownsCoverFile = false;
        return null;
      }

      if (raw.startsWith('content://')) {
        final albumId = int.tryParse(raw.split('/').last);
        if (albumId == null || albumId <= 0) {
          _coverSongKey = key;
          _coverPath = null;
          _ownsCoverFile = false;
          return null;
        }
        final bytes = await _localMusicChannel.invokeMethod<Uint8List>(
          'getAlbumArt',
          {'albumId': albumId, 'sizePx': 256},
        );
        if (bytes != null && bytes.isNotEmpty) {
          return await _writeTempCover(key, bytes);
        }
        _recordCoverFailure(key);
        return null;
      }

      var url = CoverService.sized(raw, 512);
      if (url == null || url.isEmpty) {
        _coverSongKey = key;
        _coverPath = null;
        _ownsCoverFile = false;
        return null;
      }
      if (CoverService.isNeteaseImage(url) && url.startsWith('http://')) {
        url = 'https://${url.substring(7)}';
      }
      final headers = CoverService.isNeteaseImage(url)
          ? CoverService.imageHeaders
          : const {'User-Agent': CoverService.imageUserAgent};
      final response = await http
          .get(Uri.parse(url), headers: headers)
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        return await _writeTempCover(key, response.bodyBytes);
      }
    } catch (_) {
      // 网络波动或原生通道暂不可用时记录冷却重试，不阻断文字/播放态同步。
    }
    _recordCoverFailure(key);
    return null;
  }

  Future<String> _writeTempCover(String key, Uint8List bytes) async {
    final dir = await _tempDirProvider();
    // 每首歌一个独立文件名：原生按「路径+尺寸」缓存 Bitmap，复用同一路径
    // 会让切歌后仍显示上一首封面（4x4 大卡复现过）。
    final safeKey = key.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final file = File('${dir.path}/kamusic_widget_cover_$safeKey.jpg');
    await file.writeAsBytes(bytes, flush: true);
    _deleteOldCover(except: file.path);
    _coverSongKey = key;
    _coverPath = file.path;
    _ownsCoverFile = true;
    _resetCoverFailure();
    return file.path;
  }

  void _recordCoverFailure(String key) {
    _coverSongKey = key;
    _coverPath = null;
    _ownsCoverFile = false;
    _coverFailCount++;
    _coverRetryAfter = DateTime.now().add(_coverRetryCooldown);
  }

  void _resetCoverFailure() {
    _coverFailCount = 0;
    _coverRetryAfter = null;
  }

  /// 清理上一首的封面文件，避免缓存目录无限增长。
  void _deleteOldCover({required String except}) {
    final old = _coverPath;
    if (!_ownsCoverFile || old == null || old == except) return;
    try {
      final file = File(old);
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }
}
