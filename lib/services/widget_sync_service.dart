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
  bool _forcePendingPush = false;
  bool _started = false;
  bool? _hasWidgets;
  int _presenceRevision = 0;
  String? _lastPushedSignature;
  int? _lastPushedPositionMs;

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
    _hasWidgets = null;
    _channel.setMethodCallHandler(_handleNativeCall);
    player.addListener(_onSourceChanged);
    auth.addListener(_onSourceChanged);
    unawaited(_probeWidgetPresence());
  }

  void dispose() {
    if (!_started) return;
    _started = false;
    _presenceRevision++;
    _hasWidgets = null;
    _channel.setMethodCallHandler(null);
    player.removeListener(_onSourceChanged);
    auth.removeListener(_onSourceChanged);
    _debounce?.cancel();
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  Future<void> _probeWidgetPresence() async {
    final revision = _presenceRevision;
    bool present = true;
    try {
      final result = await _channel.invokeMethod<bool>('hasWidgets');
      present = result ?? true;
    } on MissingPluginException {
      present = true;
    } catch (_) {
      present = true;
    }
    // 若在探测期间已收到原生推送的 onWidgetsChanged，以最新状态为准。
    if (_started && revision == _presenceRevision) {
      _applyWidgetPresence(present);
    }
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (!_started) return;
    if (call.method == 'onWidgetsChanged') {
      final present = call.arguments == true;
      _applyWidgetPresence(present);
    }
  }

  void _applyWidgetPresence(bool present) {
    final previous = _hasWidgets;
    // 快速移除再添加时，原生可能只发来新的 true，旧请求同样失效。
    _presenceRevision++;
    _hasWidgets = present;
    if (!present) {
      _debounce?.cancel();
      _debounce = null;
      _progressTimer?.cancel();
      _progressTimer = null;
      _pushQueued = false;
      _forcePendingPush = false;
      _lastPushedSignature = null;
      _lastPushedPositionMs = null;
      _clearOwnedCover();
      return;
    }
    _progressTimer ??= Timer.periodic(_progressInterval, (_) {
      if (_hasWidgets == true && player.isPlaying) {
        _schedulePush(force: true);
      }
    });
    if (previous != true || _pushing) {
      _schedulePush(force: true);
    }
  }

  void _clearOwnedCover() {
    final old = _coverPath;
    final owned = _ownsCoverFile;
    _coverSongKey = null;
    _coverPath = null;
    _ownsCoverFile = false;
    _resetCoverFailure();
    if (owned && old != null) {
      unawaited(File(old).delete().then<void>((_) {}, onError: (_) {}));
    }
  }

  String _stateSignature(Song? song, int durationMs, bool liked) {
    final key = song == null
        ? ''
        : (song.hash.isNotEmpty ? song.hash : song.id);
    return '${song != null}|$key|${song?.title ?? ''}|${song?.artist ?? ''}|'
        '${song?.albumName ?? ''}|${song?.coverUrl ?? ''}|'
        '${player.isPlaying}|$durationMs|$liked|${auth.isLoggedIn}';
  }

  bool _canRetryMissingCover(Song? song) {
    if (song == null) return false;
    final raw = song.coverUrl?.trim();
    if (raw == null || raw.isEmpty) return false;
    final key = song.hash.isNotEmpty ? song.hash : song.id;
    if (key != _coverSongKey || _coverPath != null) return false;
    if (_coverFailCount >= _maxCoverRetries) return false;
    final retryAfter = _coverRetryAfter;
    return retryAfter == null || !DateTime.now().isBefore(retryAfter);
  }

  void _onSourceChanged() {
    if (_hasWidgets != true) return;
    final song = player.systemMediaSong;
    final durationMs = player.duration.inMilliseconds;
    final liked = song != null && auth.isLiked(song);
    final signature = _stateSignature(song, durationMs, liked);
    final posMs = player.position.inMilliseconds;
    final lastPos = _lastPushedPositionMs;
    final positionThreshold = player.isPlaying ? 3000 : 500;
    final positionJumped =
        lastPos == null || (posMs - lastPos).abs() >= positionThreshold;
    if (!_pushing &&
        !_forcePendingPush &&
        signature == _lastPushedSignature &&
        !positionJumped &&
        !_canRetryMissingCover(song)) {
      return;
    }
    _schedulePush();
  }

  void _schedulePush({bool force = false}) {
    if (_hasWidgets != true) return;
    if (force) _forcePendingPush = true;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 120), _push);
  }

  Future<void> _push() async {
    if (!_started || _hasWidgets != true) return;
    // 切歌瞬间若上一首封面仍在下载，丢弃本次会造成小部件封面/标题停在上一首。
    // 排队标记保证当前完成后立即再推一次。
    if (_pushing) {
      _pushQueued = true;
      return;
    }
    final revision = _presenceRevision;
    final forced = _forcePendingPush;
    _forcePendingPush = false;
    _pushing = true;
    try {
      final song = player.systemMediaSong;
      final durationMs = player.duration.inMilliseconds;
      final liked = song != null && auth.isLiked(song);
      final positionMs = player.position.inMilliseconds;
      final clampedPos = positionMs.clamp(
        0,
        durationMs > 0 ? durationMs : positionMs,
      );
      final signature = _stateSignature(song, durationMs, liked);
      final positionThreshold = player.isPlaying ? 3000 : 500;
      if (!forced &&
          signature == _lastPushedSignature &&
          _lastPushedPositionMs != null &&
          (clampedPos - _lastPushedPositionMs!).abs() < positionThreshold &&
          !_canRetryMissingCover(song)) {
        return;
      }
      final coverPath = song == null ? null : await _ensureCover(song);
      if (!_started) return;
      if (revision != _presenceRevision) {
        if (_hasWidgets == false) _clearOwnedCover();
        return;
      }
      if (!identical(player.systemMediaSong, song)) {
        // 封面准备期间已切歌，放弃推送过期曲目并立即重排最新曲目。
        _pushQueued = true;
        return;
      }
      final finalDurationMs = player.duration.inMilliseconds;
      final finalPositionMs = player.position.inMilliseconds;
      final finalClampedPos = finalPositionMs.clamp(
        0,
        finalDurationMs > 0 ? finalDurationMs : finalPositionMs,
      );
      final finalLiked = song != null && auth.isLiked(song);
      final finalSignature = _stateSignature(song, finalDurationMs, finalLiked);
      final applied = await _channel.invokeMethod<bool>('update', {
        'hasSong': song != null,
        'title': song?.title ?? '',
        'artist': song?.artist ?? '',
        'album': song?.albumName ?? '',
        'playing': player.isPlaying,
        'positionMs': finalClampedPos,
        'durationMs': finalDurationMs,
        'coverPath': coverPath ?? '',
        'liked': finalLiked,
        'loggedIn': auth.isLoggedIn,
      });
      // 移除后重新添加时，旧 update 的结果不能停掉新定时器或覆盖新状态。
      if (!_started || revision != _presenceRevision) return;
      if (applied == false) {
        _applyWidgetPresence(false);
        return;
      }
      _lastPushedSignature = finalSignature;
      _lastPushedPositionMs = finalClampedPos;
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

  static String _stableCoverFileId(String key) {
    var hash = 0x811c9dc5;
    for (final unit in key.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    final safePrefix = key.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final trimmed = safePrefix.length > 24
        ? safePrefix.substring(0, 24)
        : safePrefix;
    final hex = hash.toRadixString(16).padLeft(8, '0');
    return trimmed.isEmpty ? hex : '${trimmed}_$hex';
  }

  Future<String> _writeTempCover(String key, Uint8List bytes) async {
    final dir = await _tempDirProvider();
    // 每首歌一个独立文件名：带 FNV-1a 哈希，避免纯中文路径剔除非 ASCII 后碰撞。
    final safeKey = _stableCoverFileId(key);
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
    unawaited(File(old).delete().then<void>((_) {}, onError: (_) {}));
  }
}
