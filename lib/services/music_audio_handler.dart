// ignore_for_file: use_null_aware_elements
import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../models/music_models.dart';
import 'playback_guard.dart';

class MusicAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  MusicAudioHandler({AudioPlayer? player})
    : audioPlayer = player ?? AudioPlayer(handleInterruptions: false) {
    // 注意：不能使用 .map(...).pipe(playbackState)。pipe 内部是常驻
    // addStream，期间任何外部 playbackState.add()（如 refreshMediaControls）
    // 都会抛 "Bad state: You cannot add items while items are being added
    // from addStream"，导致启动阶段白屏。改用 listen + add 的标准写法。
    audioPlayer.playbackEventStream.listen(
      (event) => playbackState.add(_playbackStateForEvent(event)),
    );
  }

  // Interruption and disconnect policy belongs to PlayerController. Letting
  // just_audio resume independently can bypass a user pause or disconnect.
  final AudioPlayer audioPlayer;

  Future<void> Function()? _onNext;
  Future<void> Function()? _onPrevious;
  void Function()? _onPause;
  void Function()? _onPlay;
  int _queueIndex = 0;
  Song? _currentSong;
  Song? _sourceSong;
  bool _bluetoothLyricsTitleSync = false;

  /// 当前已经加载到音频引擎上的歌曲。
  ///
  /// 与 [PlayerController.currentSong] 不同：切歌时控制器会先更新自身状态，
  /// 网络解析完成后才真正换音源。保存进度时必须用它判断播放器里的位置
  /// 属于哪首歌，否则网络慢时会把上一首的位置写到新歌 hash 上。
  Song? get loadedSong => _sourceSong;

  void setBluetoothLyricsTitleSync(bool enabled) {
    if (_bluetoothLyricsTitleSync == enabled) return;
    _bluetoothLyricsTitleSync = enabled;
    final song = _currentSong;
    final item = mediaItem.value;
    if (song == null || item == null) return;
    final lyric = item.extras?['currentLyric'] as String?;
    mediaItem.add(
      item.copyWith(
        title: enabled && lyric != null && lyric.isNotEmpty
            ? lyric
            : song.title,
      ),
    );
  }

  void attachTransportControls({
    required Future<void> Function() onNext,
    required Future<void> Function() onPrevious,
    void Function()? onPause,
    void Function()? onPlay,
  }) {
    _onNext = onNext;
    _onPrevious = onPrevious;
    _onPause = onPause;
    _onPlay = onPlay;
  }

  void detachTransportControls() {
    _onNext = null;
    _onPrevious = null;
    _onPause = null;
    _onPlay = null;
    _gateDecide = null;
    _gateReady = null;
  }

  /// 播放闸门：返回当前来源是否允许出声（B3 修复）。
  ///
  /// 系统媒体会话（耳机键/车机 AVRCP/锁屏/通知栏）会直接转发到
  /// [play]，不经 PlayerController 的任何校验。注入闸门后，
  /// 与内部调用走同一套决策逻辑。
  PlayDecision Function(PlayOrigin origin)? _gateDecide;

  /// 由 PlayerController 注入播放闸门。
  void attachPlaybackGate(PlayDecision Function(PlayOrigin origin) decide) {
    _gateDecide = decide;
  }

  /// 闸门前置条件：等设置（含跨重启的断连标记）恢复后再做裁决。
  ///
  /// 系统媒体会话可能在冷启动设置尚未读完时到达，若直接裁决会因
  /// 内存闸门为空而放行到扬声器。
  Future<void> Function()? _gateReady;

  void attachGateReady(Future<void> Function() ready) {
    _gateReady = ready;
  }

  /// 当前歌曲是否已收藏（null 表示未接入收藏能力）。
  ///
  /// 由应用层注入，读 [AuthController] 的实时状态；
  /// 系统媒体通知（锁屏/状态栏）中的收藏按钮用它渲染图标。
  bool Function()? _isFavoriteProvider;

  /// 系统媒体通知收藏按钮被点击时的回调（由应用层注入）。
  Future<void> Function()? _onFavorite;

  /// 自定义动作名：系统媒体通知收藏按钮触发后经插件转发到 [customAction]。
  static const _favoriteActionName = 'toggleFavorite';

  /// 注入收藏能力并立即刷新系统媒体通知。
  void attachFavoriteControl({
    required bool Function() isFavorite,
    required Future<void> Function() onToggle,
  }) {
    _isFavoriteProvider = isFavorite;
    _onFavorite = onToggle;
    refreshMediaControls();
  }

  /// 解除收藏能力接入（应用退出时调用）。
  void detachFavoriteControl() {
    _isFavoriteProvider = null;
    _onFavorite = null;
    refreshMediaControls();
  }

  /// 上次推送到系统媒体通知的收藏签名（歌曲 hash + 是否已收藏）。
  String? _lastFavoriteSignature;

  /// 收藏/登录/切歌等外部状态变化后刷新系统媒体通知上的控件图标。
  ///
  /// 仅当收藏签名（歌曲 + 喜欢状态）变化时才推送，避免登录态等高频 notify
  /// 触发无意义的 MediaSession/通知重建。歌曲切换本身由
  /// playbackEventStream 的 listen 自动重建。
  void refreshMediaControls() {
    if (_isFavoriteProvider == null) return;
    final song = _currentSong;
    final signature =
        '${song?.hash ?? ''}|${song != null && _isFavoriteProvider!()}';
    if (signature == _lastFavoriteSignature) return;
    _lastFavoriteSignature = signature;
    playbackState.add(_playbackStateForEvent(audioPlayer.playbackEvent));
  }

  /// 系统媒体通知中的收藏控件：仅酷狗音源注入后可见。
  MediaControl? _buildFavoriteControl() {
    final provider = _isFavoriteProvider;
    if (provider == null) return null;
    final song = _currentSong;
    if (song == null) return null;
    final liked = provider();
    return MediaControl.custom(
      androidIcon: liked
          ? 'drawable/ic_media_favorite_on'
          : 'drawable/ic_media_favorite_off',
      label: liked ? '取消收藏' : '收藏',
      name: _favoriteActionName,
    );
  }

  /// 系统媒体通知自定义动作入口（收藏按钮经由 audio_service 转发到此）。
  @override
  Future<dynamic> customAction(
    String name, [
    Map<String, dynamic>? extras,
  ]) async {
    if (name == _favoriteActionName) {
      await _onFavorite?.call();
    }
    return null;
  }

  Future<void> loadSong({
    required Song song,
    required String url,
    required List<Song> queueSongs,
    required int queueIndex,
  }) async {
    _currentSong = song;
    _queueIndex = queueIndex < 0 ? 0 : queueIndex;
    final currentItem = _mediaItemFor(song);
    final items = queueSongs.map(_mediaItemFor).toList(growable: false);

    if (items.isNotEmpty) {
      queue.add(items);
    }
    mediaItem.add(currentItem);
    if (url.startsWith('http://') || url.startsWith('https://')) {
      await audioPlayer.setUrl(url);
    } else {
      await audioPlayer.setAudioSource(AudioSource.file(url));
    }
    // 音源真正切换成功后才更新「已加载歌曲」：在此之前 audioPlayer.position
    // 仍属于上一首，用它写进度会把旧位置错配到新歌上。
    _sourceSong = song;
  }

  @override
  Future<void> updateQueue(List<MediaItem> queue) async {
    this.queue.add(queue);
  }

  Future<void> setSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {
    if (currentSong != null) _currentSong = currentSong;
    _queueIndex = queueIndex < 0 ? 0 : queueIndex;
    queue.add(queueSongs.map(_mediaItemFor).toList(growable: false));
    if (currentSong != null) {
      final previous = mediaItem.value;
      final sameSong =
          previous?.id ==
          (currentSong.hash.isEmpty ? currentSong.id : currentSong.hash);
      final extras = previous?.extras;
      if (sameSong && extras?.containsKey('currentLyric') == true) {
        updateLyricMetadata(
          lyricText: extras!['currentLyric'] as String?,
          translationText: extras['translationLyric'] as String?,
          romanizationText: extras['romanLyric'] as String?,
          fullLyricLrc: extras['full_lrc'] as String?,
        );
      } else {
        mediaItem.add(_mediaItemFor(currentSong));
      }
    }
  }

  /// 更新当前播放歌曲的 MediaSession Metadata，写入歌词字段。
  ///
  /// 大多数车机系统不会直接读 AVRCP 里的歌词，但通过 media_item extras
  /// 写入 `lyric / currentLyric` 字段后，SuperLyric 模块或第三方车载 App 可从
  /// MediaSession 元数据里取出歌词并展示。
  ///
  /// 当 [lyricText] 为 `null` 时表示清空歌词（暂停/切歌前）。
  void updateLyricMetadata({
    String? lyricText,
    String? translationText,
    String? romanizationText,
    String? fullLyricLrc,
  }) {
    final song = _currentSong;
    if (song == null) return;

    // 适配 LyricInfo 标准（ColorOS/OriginOS 锁屏岛与状态栏歌词）
    String? lyricInfoJson;
    if (lyricText != null && lyricText.isNotEmpty) {
      final lyricMap = <String, dynamic>{
        'songName': song.title,
        'artist': song.artist,
        if (song.albumName != null && song.albumName!.isNotEmpty)
          'album': song.albumName,
        'songId': song.id.isNotEmpty ? song.id : song.hash,
        'lyric': fullLyricLrc?.isNotEmpty == true ? fullLyricLrc : lyricText,
        if (translationText != null && translationText.isNotEmpty)
          'translation': translationText,
        if (romanizationText != null && romanizationText.isNotEmpty)
          'roma': romanizationText,
      };
      lyricInfoJson = jsonEncode(lyricMap);
    }

    final Map<String, dynamic> extras = {
      'hash': song.hash,
      'songId': song.id,
      if (lyricText != null) 'lyric': lyricText,
      if (lyricText != null) 'currentLyric': lyricText,
      if (translationText != null) 'translationLyric': translationText,
      if (romanizationText != null) 'romanLyric': romanizationText,
      if (fullLyricLrc != null) 'full_lrc': fullLyricLrc,
      if (fullLyricLrc != null)
        'org.akanework.lyricinfo.FULL_LYRICS': fullLyricLrc,
      if (lyricText != null) 'org.akanework.lyricinfo.CURRENT_LYRIC': lyricText,
      if (lyricInfoJson != null) 'lyricInfo': lyricInfoJson,
    };

    final title =
        (_bluetoothLyricsTitleSync && lyricText != null && lyricText.isNotEmpty)
        ? lyricText
        : song.title;

    final updated = MediaItem(
      id: song.hash.isEmpty ? song.id : song.hash,
      album: song.albumName,
      title: title,
      artist: song.artist,
      duration: song.duration,
      artUri: song.coverUrl == null ? null : Uri.tryParse(song.coverUrl!),
      extras: extras,
    );
    mediaItem.add(updated);
  }

  int _playSessionId = 0;

  /// 唯一播放入口。
  ///
  /// [origin] 标识播放请求来源：默认为 [PlayOrigin.systemMedia]，
  /// 即未经审查的调用方（系统媒体会话、未来新增入口）一律按系统来源
  /// 过闸门——只在路由安全时才放行，修复系统入口绕过断连/打断保护的
  /// 问题（B3）。外部直通的用户显式播放（[PlayOrigin.userTap]）
  /// 过闸后还会触发 transport 回调同步 controller 的用户意图。
  ///
  /// controller 内部起播统一走 [playInternal]（不重复触发回调）。
  ///
  /// 闸门拒绝时静默返回（defer/deny 均丢掉本次请求，后续路由/焦点
  /// 事件会重新触发）；拒绝原因写入日志供定位。
  @override
  Future<void> play({PlayOrigin origin = PlayOrigin.systemMedia}) async {
    await _play(origin, internal: false);
  }

  /// controller 内部统一起播入口。
  ///
  /// 用户意图（解锁断连挂起等）已在 controller 的公开入口处理，
  /// 这里只过闸门与执行起播。
  Future<void> playInternal(PlayOrigin origin) async {
    await _play(origin, internal: true);
  }

  Future<void> _play(PlayOrigin origin, {required bool internal}) async {
    await _gateReady?.call();
    final gate = _gateDecide;
    if (gate != null) {
      final decision = gate(origin);
      if (decision != PlayDecision.allow) {
        debugPrint(
          '[KA Music][gate] handler.play(${origin.name}) -> ${decision.name}',
        );
        return;
      }
    }
    if (!internal && origin == PlayOrigin.userTap) _onPlay?.call();
    final sessionId = ++_playSessionId;
    Object? lastError;

    final isMobileOrMac =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS);

    // iOS 首次设置音源后，just_audio 可能短暂发出 playing=true，
    // 随后因音频会话激活还未稳定而回落为 false。只等到第一个 true
    // 会把这种情况误判为自动播放成功，而用户再点一次就能播放。
    // 在这里确认播放状态能短暂保持；若首次回落，重新激活会话并重试。
    for (var attempt = 0; attempt < 3; attempt++) {
      if (sessionId != _playSessionId) return;
      try {
        debugPrint(
          '[KA Music][playback] start-attempt=${attempt + 1} '
          'state=${audioPlayer.processingState.name}',
        );
        if (isMobileOrMac) {
          try {
            final session = await AudioSession.instance;
            await session.setActive(true);
          } catch (e) {
            debugPrint(
              '[KA Music][playback] audio session setActive failed: $e',
            );
          }
        }
        if (sessionId != _playSessionId) return;

        final playback = audioPlayer.play();
        await Future.any<void>([
          audioPlayer.playerStateStream
              .firstWhere((state) => state.playing)
              .then<void>((_) {}),
          playback.then<void>((_) {
            if (!audioPlayer.playing && sessionId == _playSessionId) {
              throw StateError('播放器未保持播放状态');
            }
          }),
        ]).timeout(const Duration(seconds: 3));

        if (sessionId != _playSessionId) return;

        // playing 在 play() 后会立即变为 true，稍后再检查一次，
        // 避免把瞬时变化误当成已经真正启播。
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (sessionId != _playSessionId) return;

        if (audioPlayer.playing) {
          debugPrint(
            '[KA Music][playback] start-attempt=${attempt + 1} stable',
          );
          return;
        }
        lastError = StateError('播放启动后立即停止');
      } catch (error) {
        if (sessionId != _playSessionId) return;
        lastError = error;
        debugPrint(
          '[KA Music][playback] start-attempt=${attempt + 1} failed: $error',
        );
      }

      if (sessionId != _playSessionId) return;
      if (attempt < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }

    if (sessionId == _playSessionId) {
      throw StateError('无法自动开始播放：${lastError ?? '未知错误'}');
    }
  }

  @override
  Future<void> pause({bool userInitiated = true}) async {
    if (userInitiated) _onPause?.call();
    _playSessionId++;
    await audioPlayer.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    await audioPlayer.seek(position);
  }

  @override
  Future<void> skipToNext() async {
    await _onNext?.call();
  }

  @override
  Future<void> skipToPrevious() async {
    await _onPrevious?.call();
  }

  @override
  Future<void> stop() async {
    _onPause?.call();
    _playSessionId++;
    await audioPlayer.stop();
  }

  Future<void> close() async {
    await audioPlayer.dispose();
  }

  MediaItem _mediaItemFor(Song song) {
    return MediaItem(
      id: song.hash.isEmpty ? song.id : song.hash,
      album: song.albumName,
      title: song.title,
      artist: song.artist,
      duration: song.duration,
      artUri: song.coverUrl == null ? null : Uri.tryParse(song.coverUrl!),
      extras: {'hash': song.hash, 'songId': song.id},
    );
  }

  PlaybackState _playbackStateForEvent(PlaybackEvent event) {
    // 收藏控件固定追加在末尾：androidCompactActionIndices 指向 0-2 的
    // 标准（上一首/播放/下一首）控件，无论是否插入收藏都不受影响。
    final favoriteControl = _buildFavoriteControl();
    return PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (audioPlayer.playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
        if (favoriteControl != null) favoriteControl,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekBackward,
        MediaAction.seekForward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[audioPlayer.processingState]!,
      playing: audioPlayer.playing,
      updatePosition: audioPlayer.position,
      bufferedPosition: audioPlayer.bufferedPosition,
      speed: audioPlayer.speed,
      queueIndex: _queueIndex,
    );
  }
}
