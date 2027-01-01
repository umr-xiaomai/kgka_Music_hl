// ignore_for_file: use_null_aware_elements
import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import '../models/music_models.dart';
import 'cover_service.dart';
import 'local_playback_path.dart';
import 'playback_guard.dart';

/// 音源切换超时：底层播放器卡在加载状态，没有在限定时间内返回。
///
/// 这类失败与「没有播放地址」「解码错误」等业务失败不同，它的特征是原生
/// 播放器状态机已经卡死，必须重建播放器才能继续播放。上层据此决定是否
/// 触发 [MusicAudioHandler.resetAudioPlatform]。
class SourceSwapTimeoutException implements Exception {
  const SourceSwapTimeoutException();

  @override
  String toString() => '音源加载超时';
}

/// 音源加载成功时一起读取队列和已就绪的当前句。过期请求返回 null，保留上次发布。
typedef MediaQueueResolver =
    ({List<Song> songs, int index, LyricLine? lyric})? Function();

class MusicAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  MusicAudioHandler({
    AudioPlayer? player,
    this.sourceLoadTimeout = defaultSourceLoadTimeout,
  }) : audioPlayer = player ?? AudioPlayer(handleInterruptions: false) {
    // 注意：不能使用 .map(...).pipe(playbackState)。pipe 内部是常驻
    // addStream，期间任何外部 playbackState.add()（如 refreshMediaControls）
    // 都会抛 "Bad state: You cannot add items while items are being added
    // from addStream"，导致启动阶段白屏。改用 listen + add 的标准写法。
    _playbackEventSub = audioPlayer.playbackEventStream.listen(
      _onPlaybackEvent,
    );
    _attachAndroidMediaSessionGuard();
  }

  static const MethodChannel _androidMediaSessionChannel = MethodChannel(
    'kgka_music_hl/media_session',
  );
  static MusicAudioHandler? _activeAndroidMediaSessionHandler;

  static bool get _isAndroidMediaSessionPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool _checkingAndroidMediaSession = false;

  void _attachAndroidMediaSessionGuard() {
    if (!_isAndroidMediaSessionPlatform) return;
    try {
      _activeAndroidMediaSessionHandler = this;
      _androidMediaSessionChannel.setMethodCallHandler((call) async {
        if (call.method == 'onServiceRecovered') {
          resyncMediaSession();
        }
        return null;
      });
    } catch (_) {
      if (identical(_activeAndroidMediaSessionHandler, this)) {
        _activeAndroidMediaSessionHandler = null;
      }
      // 纯 Dart 单元测试未初始化 ServicesBinding 时静默跳过。
    }
  }

  Future<void> _ensureAndroidMediaSessionBound() async {
    if (!_isAndroidMediaSessionPlatform || _checkingAndroidMediaSession) {
      return;
    }
    _checkingAndroidMediaSession = true;
    try {
      await _androidMediaSessionChannel.invokeMethod<bool>(
        'ensureListenerBound',
      );
    } on MissingPluginException {
      // 测试环境或非原生宿主无该通道时静默忽略。
    } catch (_) {
      // 不因兜底自检影响正常播放状态推送。
    } finally {
      _checkingAndroidMediaSession = false;
    }
  }

  /// Android `AudioService` 销毁并重建后补推当前媒体队列、曲目元数据与播放状态。
  ///
  /// `AudioService.onDestroy()` 会清空其持有的 `mediaMetadata` 与 `queue`，
  /// 当共享 `FlutterEngine` 存活且服务重建后，补推一次当前快照以确保流体云、
  /// 控制中心与锁屏媒体卡片保持完整的封面、曲名与可操作控件。
  void resyncMediaSession() {
    final song = _currentSong;
    final queueSongs = _lastPublishedQueueSongs;
    if (queueSongs != null && queueSongs.isNotEmpty) {
      _publishMediaQueueIfChanged(queueSongs, force: true);
    }
    if (song != null) {
      final previous = mediaItem.value;
      final currentId = song.hash.isEmpty ? song.id : song.hash;
      if (previous != null && previous.id == currentId) {
        mediaItem.add(previous);
      } else {
        mediaItem.add(_mediaItemFor(song));
      }
    }
    if (_hasEmittedPlaybackState || song != null) {
      _emitPlaybackState(audioPlayer.playbackEvent, checkAndroidBinding: false);
    }
  }

  StreamSubscription<PlaybackEvent>? _playbackEventSub;
  bool _hasEmittedPlaybackState = false;
  ProcessingState? _lastEmittedProcessingState;
  bool _lastEmittedPlaying = false;
  Duration _lastEmittedPosition = Duration.zero;
  DateTime _lastEmittedUpdateTime = DateTime.fromMillisecondsSinceEpoch(0);
  Duration _lastEmittedBuffered = Duration.zero;
  double _lastEmittedSpeed = 1.0;
  int _lastEmittedQueueIndex = -1;
  List<Song>? _lastPublishedQueueSongs;
  List<String>? _lastPublishedQueueKeys;

  void _onPlaybackEvent(PlaybackEvent event) {
    final proc = audioPlayer.processingState;
    final playing = audioPlayer.playing;
    final buffered = audioPlayer.bufferedPosition;
    final speed = audioPlayer.speed;
    final total = audioPlayer.duration;
    final bufferReachedEnd =
        total != null &&
        total > Duration.zero &&
        buffered >= total &&
        buffered != _lastEmittedBuffered;
    if (_hasEmittedPlaybackState &&
        proc == _lastEmittedProcessingState &&
        playing == _lastEmittedPlaying &&
        speed == _lastEmittedSpeed &&
        _queueIndex == _lastEmittedQueueIndex &&
        !bufferReachedEnd &&
        (buffered - _lastEmittedBuffered).abs() < const Duration(seconds: 1)) {
      if (!playing) {
        if (event.updatePosition == _lastEmittedPosition) return;
      } else {
        final elapsedMs = event.updateTime
            .difference(_lastEmittedUpdateTime)
            .inMilliseconds
            .clamp(0, 10000);
        final expected =
            _lastEmittedPosition +
            Duration(milliseconds: (elapsedMs * speed).round());
        if ((event.updatePosition - expected).abs() <
            const Duration(milliseconds: 500)) {
          return;
        }
      }
    }
    _emitPlaybackState(event);
  }

  void _emitPlaybackState(
    PlaybackEvent event, {
    bool checkAndroidBinding = true,
  }) {
    final proc = audioPlayer.processingState;
    final playing = audioPlayer.playing;
    final stateChanged =
        !_hasEmittedPlaybackState ||
        proc != _lastEmittedProcessingState ||
        playing != _lastEmittedPlaying;
    _hasEmittedPlaybackState = true;
    _lastEmittedProcessingState = proc;
    _lastEmittedPlaying = playing;
    _lastEmittedPosition = event.updatePosition;
    _lastEmittedUpdateTime = event.updateTime;
    _lastEmittedBuffered = audioPlayer.bufferedPosition;
    _lastEmittedSpeed = audioPlayer.speed;
    _lastEmittedQueueIndex = _queueIndex;
    playbackState.add(_playbackStateForEvent(event));
    if (checkAndroidBinding && stateChanged) {
      unawaited(_ensureAndroidMediaSessionBound());
    }
  }

  static String _queueSongKey(Song song) =>
      '${song.hash.isEmpty ? song.id : song.hash}|${song.title}|${song.artist}|'
      '${song.albumName ?? ''}|${song.coverUrl ?? ''}|${song.duration?.inMilliseconds ?? ''}';

  void _publishMediaQueueIfChanged(
    List<Song> queueSongs, {
    bool force = false,
  }) {
    if (!force && identical(queueSongs, _lastPublishedQueueSongs)) {
      return;
    }
    final prevKeys = _lastPublishedQueueKeys;
    if (!force && prevKeys != null && prevKeys.length == queueSongs.length) {
      var same = true;
      for (var i = 0; i < queueSongs.length; i++) {
        if (prevKeys[i] != _queueSongKey(queueSongs[i])) {
          same = false;
          break;
        }
      }
      if (same) {
        _lastPublishedQueueSongs = queueSongs;
        return;
      }
    }
    _lastPublishedQueueSongs = queueSongs;
    _lastPublishedQueueKeys = queueSongs
        .map(_queueSongKey)
        .toList(growable: false);
    queue.add(queueSongs.map(_mediaItemFor).toList(growable: false));
  }

  // Interruption and disconnect policy belongs to PlayerController. Letting
  // just_audio resume independently can bypass a user pause or disconnect.
  final AudioPlayer audioPlayer;

  Future<void> Function()? _onNext;
  Future<void> Function()? _onPrevious;
  void Function()? _onPause;
  void Function()? _onPlay;
  void Function()? _onSystemPlayStarted;
  Future<void>? Function()? _prepareSystemPlay;
  Future<void>? Function(Duration position)? _onSeek;
  Future<void> Function(int index)? _onSkipToQueueItem;
  int _queueIndex = 0;
  Song? _currentSong;
  Song? get publishedSong => _currentSong;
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
    void Function()? onSystemPlayStarted,
    Future<void>? Function()? prepareSystemPlay,
    Future<void>? Function(Duration position)? onSeek,
    Future<void> Function(int index)? onSkipToQueueItem,
  }) {
    _onNext = onNext;
    _onPrevious = onPrevious;
    _onPause = onPause;
    _onPlay = onPlay;
    _onSystemPlayStarted = onSystemPlayStarted;
    _prepareSystemPlay = prepareSystemPlay;
    _onSeek = onSeek;
    _onSkipToQueueItem = onSkipToQueueItem;
  }

  void detachTransportControls() {
    _onNext = null;
    _onPrevious = null;
    _onPause = null;
    _onPlay = null;
    _onSystemPlayStarted = null;
    _prepareSystemPlay = null;
    _onSeek = null;
    _onSkipToQueueItem = null;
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
  bool Function(Song)? _isFavoriteProvider;

  /// 系统媒体通知收藏按钮被点击时的回调（由应用层注入）。
  Future<void> Function(Song)? _onFavorite;

  /// 自定义动作名：系统媒体通知收藏按钮触发后经插件转发到 [customAction]。
  static const _favoriteActionName = 'toggleFavorite';

  /// 注入收藏能力并立即刷新系统媒体通知。
  void attachFavoriteControl({
    required bool Function(Song) isFavorite,
    required Future<void> Function(Song) onToggle,
  }) {
    _isFavoriteProvider = isFavorite;
    _onFavorite = onToggle;
    refreshMediaControls();
  }

  /// 解除收藏能力接入（应用退出时调用）。
  void detachFavoriteControl() {
    _isFavoriteProvider = null;
    _onFavorite = null;
    _lastFavoriteSignature = null;
    _emitPlaybackState(audioPlayer.playbackEvent);
  }

  /// 上次推送到系统媒体通知的收藏签名（歌曲 hash + 音源 + 是否已收藏）。
  String? _lastFavoriteSignature;

  /// 收藏/登录/切歌等外部状态变化后刷新系统媒体通知上的控件图标。
  ///
  /// 仅当收藏签名（歌曲 + 音源 + 喜欢状态）变化时才推送，避免登录态等高频 notify
  /// 触发无意义的 MediaSession/通知重建。歌曲切换本身由
  /// playbackEventStream 的 listen 自动重建。
  void refreshMediaControls() {
    if (_isFavoriteProvider == null) return;
    final song = _currentSong;
    final canFavorite = song != null && song.source == SongSource.kugou;
    final signature =
        '${song?.hash ?? ''}|${song?.source.name ?? ''}|${canFavorite && _isFavoriteProvider!(song)}';
    if (signature == _lastFavoriteSignature) return;
    _lastFavoriteSignature = signature;
    _emitPlaybackState(audioPlayer.playbackEvent);
  }

  /// 系统媒体通知中的收藏控件：仅酷狗音源注入后可见。
  MediaControl? _buildFavoriteControl() {
    final provider = _isFavoriteProvider;
    if (provider == null) return null;
    final song = _currentSong;
    if (song == null || song.source != SongSource.kugou) return null;
    final liked = provider(song);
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
    final song = _currentSong;
    if (name == _favoriteActionName &&
        song != null &&
        song.source == SongSource.kugou) {
      await _onFavorite?.call(song);
    }
    return null;
  }

  /// 本地音源切换的兜底超时。
  ///
  /// Windows 上 just_audio_windows 把 WinRT `MediaPlayer` 直接暴露成
  /// `setUrl`/`setAudioSource`：原生 `loadSource()` 只是 `items.Clear()` 后
  /// 立刻 `mediaPlayer.Source(...)`，既不先暂停也不等上一音源释放。上一首
  /// 仍在流式解码时快速连点切歌，`MediaPlayer` 可能停在 `Opening` 且再也不
  /// 派发状态变化。此时 just_audio 的 `load()` 会永久阻塞在
  /// `processingStateStream.firstWhere((s) => s != ProcessingState.loading)`。
  ///
  /// 本地文件正常切换的实测耗时是 200ms 量级，10s 已留足余量。
  static const Duration defaultSourceLoadTimeout = Duration(seconds: 10);

  /// 网络音源切换的兜底超时。
  ///
  /// `setUrl` 默认 `preload: true`，需要等播放器进入 ready；慢速网络下首次
  /// 缓冲超过 10s 很常见。卡死只发生在原生加载阶段，不能用本地文件的短超时
  /// 误杀仍在正常缓冲的网络流，因此单独给 30s。
  static const Duration defaultNetworkSourceLoadTimeout = Duration(seconds: 30);

  /// 单次音源切换实际使用的超时，测试可注入更短的值。
  final Duration sourceLoadTimeout;

  /// 按音源类型取本次生效的超时。
  ///
  /// 测试注入的非默认值原样生效（覆盖本地与网络两种路径）；生产环境下网络
  /// 音源用 [defaultNetworkSourceLoadTimeout]，本地音源用 [sourceLoadTimeout]。
  Duration _loadTimeoutFor(String url) {
    if (sourceLoadTimeout != defaultSourceLoadTimeout) return sourceLoadTimeout;
    final isNetwork = url.startsWith('http://') || url.startsWith('https://');
    return isNetwork ? defaultNetworkSourceLoadTimeout : sourceLoadTimeout;
  }

  /// 超时后重建原生播放器自身的兜底超时，避免「恢复动作也卡住」。
  static const Duration _platformResetTimeout = Duration(seconds: 5);

  Future<void> loadSong({
    required Song song,
    required String url,
    List<Song> queueSongs = const [],
    int queueIndex = 0,
    MediaQueueResolver? queueOnLoaded,
  }) async {
    await _swapAudioSource(url);
    // 暂停换档期间可能刚收到播放命令。新音源从装入时重新等待完整窗口，
    // 不借用旧音源的播放时间，也不重复调用引擎 play。
    _restartStabilityWindow();
    // 已完成的原生切换决定进度归属。过期请求即使换源成功，也不能改写系统会话。
    _sourceSong = song;
    final media = queueOnLoaded == null
        ? (songs: queueSongs, index: queueIndex, lyric: null)
        : queueOnLoaded();
    if (media == null) return;

    _currentSong = song;
    _queueIndex = media.index < 0 ? 0 : media.index;
    if (media.songs.isNotEmpty) {
      _publishMediaQueueIfChanged(media.songs);
    }
    final line = media.lyric;
    if (line == null || line.text.isEmpty) {
      mediaItem.add(_mediaItemFor(song));
    } else {
      updateLyricMetadata(
        lyricText: line.text,
        translationText: line.translation,
        romanizationText: line.romanization,
      );
    }
    refreshMediaControls();
    _syncQueueIndex();
  }

  /// 切换音源，并且保证不会无限期挂起。
  ///
  /// 三层保护：
  /// 1. 非 ASCII 本地路径先映射成 ASCII 别名 —— `just_audio_windows` 打不开
  ///    这类路径，见 [LocalPlaybackPath]；
  /// 2. 在 Windows 上先暂停，缩小「播放中替换 MediaPlayer.Source」的竞态窗口；
  /// 3. 整次切换加超时，超时后丢弃卡死的原生播放器，让下一次请求从干净的
  ///    `MediaPlayer` 重建。
  ///
  /// 第 3 点必须存在：上层 `_serializeSourceChange` 是一条串行链，只要有一轮
  /// 音源切换永不返回，之后所有切歌都只会排队，表现为「一直加载、重启才好」。
  Future<void> _swapAudioSource(String url) async {
    await _pauseBeforeSourceSwap();
    final playableUrl = await LocalPlaybackPath.resolve(url);
    if (playableUrl != url) {
      debugPrint(
        '[KA Music][playback] ascii alias for local file: $playableUrl',
      );
    }
    // 本次切换的代数。`Future.timeout` 不会取消底层的 setUrl()：超时后旧
    // load 仍可能继续操作原生 MediaPlayer，与随后的 stop()/retry 交错。
    // 这里给每次切换编号，loadSong 只接受「代数仍最新」的那次结果，
    // 迟到的旧请求即使返回也不再生效。
    final generation = ++_swapGeneration;
    final effectiveTimeout = _loadTimeoutFor(playableUrl);
    try {
      await _setSource(playableUrl).timeout(effectiveTimeout);
    } on TimeoutException {
      debugPrint(
        '[KA Music][playback] source swap timed out after '
        '${effectiveTimeout.inSeconds}s, resetting native player',
      );
      throw SourceSwapTimeoutException();
    }
    if (generation != _swapGeneration) {
      // 期间已有更新的切换开始（或已超时重置）：本次结果作废，不更新
      // 「已加载歌曲」，否则会把旧音源的进度错配到新歌上。
      debugPrint(
        '[KA Music][playback] source swap #$generation superseded by '
        '$_swapGeneration, discarding result',
      );
      throw SourceSwapTimeoutException();
    }
  }

  /// 音源切换代数：每次 [_swapAudioSource] 自增。
  int _swapGeneration = 0;

  /// 标记当前音源切换已作废（超时后调用），让迟到的旧 load 结果失效。
  void _invalidatePendingSwap() {
    _swapGeneration++;
  }

  Future<void> _setSource(String url) {
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        url.startsWith('content://')) {
      return audioPlayer.setAudioSource(AudioSource.uri(Uri.parse(url)));
    }
    final remote = url.startsWith('http://') || url.startsWith('https://');
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
      // AVPlayer 的估算定位可能让 FLAC 跳到错误的音频帧，即使返回的时间正确。
      // 用 just_audio 自身的 URI 分类保留 HLS/DASH，缓存文件和网络流走同一时间轴。
      final source = remote
          ? AudioSource.uri(Uri.parse(url))
          : AudioSource.file(url);
      if (source is ProgressiveAudioSource) {
        return audioPlayer.setAudioSource(
          ProgressiveAudioSource(
            source.uri,
            options: const ProgressiveAudioSourceOptions(
              darwinAssetOptions: DarwinAssetOptions(
                preferPreciseDurationAndTiming: true,
              ),
            ),
          ),
        );
      }
      return audioPlayer.setAudioSource(source);
    }
    if (remote) return audioPlayer.setUrl(url);
    return audioPlayer.setAudioSource(AudioSource.file(url));
  }

  /// 替换音源前先收住上一首的播放。
  ///
  /// 仅 Windows 需要：其它平台的播放器实现自己会处理音源替换，额外暂停反而
  /// 会让移动端出现音频焦点抖动。
  Future<void> _pauseBeforeSourceSwap() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    if (!audioPlayer.playing) return;
    try {
      await audioPlayer.pause().timeout(_platformResetTimeout);
    } catch (error) {
      // 收不住也继续：真正的保障是 [_swapAudioSource] 的超时。
      debugPrint('[KA Music][playback] pre-swap pause failed: $error');
    }
  }

  /// 丢弃卡死的原生播放器。
  ///
  /// `stop()` 会让 just_audio 停用原生平台（释放 `MediaPlayer`），下一次加载
  /// 音源时重新创建，从而跳出 `Opening` 卡死状态。失败时保留
  /// [loadedSong]，不谎报状态。
  ///
  /// 调用前先作废在途的切换：超时后旧 `setUrl()` 仍在跑，它随后完成时
  /// 不应再被当作有效结果。
  ///
  /// [isStale] 由调用方提供：重置动作本身有超时上限，期间若已有新一轮切歌
  /// 开始并成功，本次重置必须**放弃清空 `_sourceSong`** —— 否则会把新一轮
  /// 的成功状态覆盖掉。重置开始前与完成后各判定一次。
  ///
  /// 返回是否成功重置。
  Future<bool> resetAudioPlatform({bool Function()? isStale}) async {
    _invalidatePendingSwap();
    try {
      await audioPlayer.stop().timeout(_platformResetTimeout);
      if (isStale != null && isStale()) {
        debugPrint(
          '[KA Music][playback] reset superseded by a newer request; '
          'keeping loaded song',
        );
        return false;
      }
      _sourceSong = null;
      return true;
    } catch (error) {
      debugPrint('[KA Music][playback] reset native player failed: $error');
      return false;
    }
  }

  @override
  Future<void> updateQueue(List<MediaItem> queue) async {
    _lastPublishedQueueSongs = null;
    _lastPublishedQueueKeys = null;
    this.queue.add(queue);
  }

  // 暂停编辑或同曲换源时，可能没有后续引擎事件或收藏控件刷新。
  void _syncQueueIndex() {
    final state = playbackState.value;
    if (state.queueIndex != _queueIndex) {
      _lastEmittedQueueIndex = _queueIndex;
      playbackState.add(
        state.copyWith(
          queueIndex: _queueIndex,
          updatePosition: audioPlayer.position,
        ),
      );
    }
  }

  Future<void> setSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {
    if (currentSong != null) _currentSong = currentSong;
    _queueIndex = queueIndex < 0 ? 0 : queueIndex;
    _publishMediaQueueIfChanged(queueSongs, force: true);
    _syncQueueIndex();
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
      // 蓝牙标题可被逐行歌词替换。通知中心重新绑定时仍能读到曲名。
      'kaTrackTitle': song.title,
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

    final art = _artFor(song);
    final updated = MediaItem(
      id: song.hash.isEmpty ? song.id : song.hash,
      album: song.albumName,
      title: title,
      artist: song.artist,
      duration: song.duration,
      artUri: art.uri,
      artHeaders: art.headers,
      extras: extras,
    );
    mediaItem.add(updated);
  }

  int _playSessionId = 0;
  Timer? _stabilityTimer;
  Completer<void>? _stabilityWindow;

  void _restartStabilityWindow() {
    if (_stabilityWindow == null) return;
    // iOS 会话激活期间可能短暂回落，其他平台沿用较短的起播检查。
    final delay = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
        ? const Duration(milliseconds: 500)
        : const Duration(milliseconds: 50);
    _stabilityTimer?.cancel();
    _stabilityTimer = Timer(delay, _finishStabilityWindow);
  }

  void _finishStabilityWindow() {
    _stabilityTimer = null;
    _stabilityWindow?.complete();
    _stabilityWindow = null;
  }

  /// 撤销等待闸门、重试或等待稳定的起播，不暂停已经播放的引擎。
  void cancelPendingPlay() {
    _playSessionId++;
    _stabilityTimer?.cancel();
    _finishStabilityWindow();
  }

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
  /// 仅本次请求通过稳定窗口才返回 true。被新请求取代时，引擎可能仍在播放。
  Future<bool> playInternal(PlayOrigin origin) => _play(origin, internal: true);

  Future<bool> _play(PlayOrigin origin, {required bool internal}) async {
    final beforeGate = _playSessionId;
    await _gateReady?.call();
    if (beforeGate != _playSessionId) return false;
    final gate = _gateDecide;
    if (gate != null) {
      final decision = gate(origin);
      if (decision != PlayDecision.allow) {
        debugPrint(
          '[KA Music][gate] handler.play(${origin.name}) -> ${decision.name}',
        );
        return false;
      }
    }
    // 未载入的首曲或失败后重试交给控制器重新取源，不能启动上一首。
    if (!internal && origin == PlayOrigin.systemMedia) {
      final preparation = _prepareSystemPlay?.call();
      if (preparation != null) {
        // 重试由控制器重新加载并单独确认起播。
        await preparation;
        return false;
      }
    }
    if (!internal && origin == PlayOrigin.userTap) _onPlay?.call();
    cancelPendingPlay();
    final sessionId = _playSessionId;
    Object? lastError;

    // audio_session 在 macOS 上无原生 AVAudioSession 实现，仅移动端激活会话。
    final isMobile =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);

    // iOS 首次设置音源后，just_audio 可能短暂发出 playing=true，
    // 随后因音频会话激活还未稳定而回落为 false。只等到第一个 true
    // 会把这种情况误判为自动播放成功，而用户再点一次就能播放。
    // 在这里确认播放状态能短暂保持；若首次回落，重新激活会话并重试。
    for (var attempt = 0; attempt < 3; attempt++) {
      if (sessionId != _playSessionId) return false;
      if (attempt > 0) {
        final retryGate = _gateDecide;
        if (retryGate != null && retryGate(origin) != PlayDecision.allow) {
          debugPrint(
            '[KA Music][gate] handler.play retry(${origin.name}) aborted by gate',
          );
          return false;
        }
      }
      try {
        debugPrint(
          '[KA Music][playback] start-attempt=${attempt + 1} '
          'state=${audioPlayer.processingState.name}',
        );
        if (isMobile) {
          try {
            final session = await AudioSession.instance;
            await session.setActive(true);
          } catch (e) {
            debugPrint(
              '[KA Music][playback] audio session setActive failed: $e',
            );
          }
          if (sessionId != _playSessionId) return false;
          final afterSessionGate = _gateDecide;
          if (afterSessionGate != null &&
              afterSessionGate(origin) != PlayDecision.allow) {
            return false;
          }
        }
        if (sessionId != _playSessionId) return false;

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

        if (sessionId != _playSessionId) return false;

        final window = _stabilityWindow = Completer<void>();
        _restartStabilityWindow();
        await window.future;
        if (sessionId != _playSessionId) return false;

        if (audioPlayer.playing) {
          // 系统请求必须先通过路由和焦点检查。只有本次播放稳定且未被
          // 暂停或新请求取代后，才通知控制器结束上一次的暂停状态。
          if (!internal && origin == PlayOrigin.systemMedia) {
            _onSystemPlayStarted?.call();
          }
          debugPrint(
            '[KA Music][playback] start-attempt=${attempt + 1} stable',
          );
          return true;
        }
        lastError = StateError('播放启动后立即停止');
      } catch (error) {
        if (sessionId != _playSessionId) return false;
        lastError = error;
        debugPrint(
          '[KA Music][playback] start-attempt=${attempt + 1} failed: $error',
        );
      }

      if (sessionId != _playSessionId) return false;
      if (attempt < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }

    if (sessionId != _playSessionId) return false;
    throw StateError('无法自动开始播放：${lastError ?? '未知错误'}');
  }

  @override
  Future<void> pause({bool userInitiated = true}) async {
    if (userInitiated) _onPause?.call();
    cancelPendingPlay();
    await audioPlayer.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    final externalSeek = _onSeek?.call(position);
    if (externalSeek != null) {
      await externalSeek;
      return;
    }
    await audioPlayer.seek(position);
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    await _onSkipToQueueItem?.call(index);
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
    cancelPendingPlay();
    await audioPlayer.stop();
  }

  Future<void> close() async {
    cancelPendingPlay();
    if (identical(_activeAndroidMediaSessionHandler, this)) {
      _activeAndroidMediaSessionHandler = null;
      try {
        _androidMediaSessionChannel.setMethodCallHandler(null);
      } catch (_) {}
    }
    final sub = _playbackEventSub;
    _playbackEventSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    await audioPlayer.dispose();
  }

  ({Uri? uri, Map<String, String>? headers}) _artFor(Song song) {
    final raw = song.coverUrl?.trim();
    if (raw == null || raw.isEmpty) {
      return (uri: null, headers: null);
    }
    if (raw.startsWith('content://') || raw.startsWith('file://')) {
      return (uri: Uri.tryParse(raw), headers: null);
    }
    if (raw.startsWith('/')) {
      return (uri: Uri.file(raw), headers: null);
    }
    if (CoverService.isNeteaseImage(raw)) {
      final https = raw.startsWith('http://')
          ? 'https://${raw.substring(7)}'
          : raw;
      return (uri: Uri.tryParse(https), headers: CoverService.imageHeaders);
    }
    return (uri: Uri.tryParse(raw), headers: null);
  }

  MediaItem _mediaItemFor(Song song) {
    final art = _artFor(song);
    return MediaItem(
      id: song.hash.isEmpty ? song.id : song.hash,
      album: song.albumName,
      title: song.title,
      artist: song.artist,
      duration: song.duration,
      artUri: art.uri,
      artHeaders: art.headers,
      extras: {
        'hash': song.hash,
        'songId': song.id,
        'kaTrackTitle': song.title,
      },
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
