import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_session/audio_session.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/lyric_timeline.dart';
import '../core/playback_queue.dart';
import '../models/music_models.dart';
import '../models/playback_state.dart';
import '../services/audio_effects_service.dart';
import '../services/cache_service.dart';
import '../services/cover_service.dart';
import '../services/desktop_lyrics_service.dart';
import '../services/playback_state_store.dart';
import '../services/playback_capture.dart';
import '../services/kugou_quality.dart';
import '../services/music_api.dart';
import '../services/macos_system_service.dart';
import '../services/network_probe.dart';
import '../services/next_track_prebuffer.dart';
import '../services/local_lyrics_service.dart';
import '../services/quality_policy.dart';
import '../services/url_warm_cache.dart';
import '../services/music_audio_handler.dart';
import '../services/audio_route_monitor.dart';
import '../services/playback_guard.dart';
import '../services/playback_audio_session.dart';
import '../services/bluetooth_lyrics_service.dart';
import '../services/playback_history_service.dart';
import '../services/playback_stats_service.dart';
import '../services/super_lyric_service.dart';
import '../services/song_recognition_service.dart';
import '../ui/widgets/artwork.dart';
import 'download_controller.dart';
import 'local_music_controller.dart';
import 'theme_controller.dart';

export '../models/playback_state.dart';

typedef PlaybackTrackState = ({String? key, bool isPlaying});

class AudioEffectPreset {
  const AudioEffectPreset({required this.name, required this.levels});

  final String name;
  final List<int> levels;
}

enum _FileCheck { available, skipHistory, cancelled }

enum _PersonalFmMode { off, awaitingAccount, active }

/// 一份待上报时长只属于一个明确的酷狗账号。迟到的回执也只更新原账号。
class _ListeningAccount {
  _ListeningAccount(this.key, this.pending);

  final String key;
  Duration pending;
  int gradeSeconds = 0;
  int failures = 0;
  DateTime? retryAfter;
  bool reporting = false;
}

class PlayerController extends ChangeNotifier
    implements SongRecognitionPlayback {
  static const _listenTimeSettingKey = 'settings.add_listening_time_enabled';
  static const _audioQualitySettingKey = 'settings.audio_quality';
  static const _equalizerEnabledSettingKey = 'settings.equalizer_enabled';
  static const _equalizerLevelsSettingKey = 'settings.equalizer_levels';
  static const _equalizerPresetSettingKey = 'settings.equalizer_preset';
  static const _bassBoostEnabledSettingKey = 'settings.bass_boost_enabled';
  static const _bassBoostStrengthSettingKey = 'settings.bass_boost_strength';
  static const _audioInterruptionEnabledSettingKey =
      'settings.audio_interruption_enabled';
  static const _autoResumeAfterInterruptionSettingKey =
      'settings.auto_resume_after_interruption';
  static const _playbackSpeedSettingKey = 'settings.playback_speed';
  static const _playerVolumeSettingKey = 'settings.player_volume';
  static const _playerMutedSettingKey = 'settings.player_muted';
  static const _desktopLyricsEnabledSettingKey =
      'settings.desktop_lyrics_enabled';
  static const _desktopLyricsSettingsKey = 'settings.desktop_lyrics_settings';
  static const _smartQualitySettingKey = 'settings.smart_quality_enabled';
  static const _adaptiveQualitySettingKey = 'settings.adaptive_quality_enabled';
  static const _bluetoothLimitKey = 'settings.limit_bluetooth_quality';
  static const _allowLosslessOnBluetoothSettingKey =
      'settings.allow_lossless_on_bluetooth';
  static const _autoPlayOnStartupSettingKey = 'settings.auto_play_on_startup';
  static const _resumeLastPlaylistOnStartupSettingKey =
      'settings.resume_last_playlist_on_startup';
  static const _autoPlayOnDeviceConnectedSettingKey =
      'settings.auto_play_on_device_connected';
  static const _autoPauseOnDeviceDisconnectSettingKey =
      'settings.auto_pause_on_device_disconnect';
  static const _volumeNormalizationEnabledSettingKey =
      'settings.volume_normalization_enabled';
  static const _bluetoothLyricsEnabledSettingKey =
      'settings.bluetooth_lyrics_enabled';
  static const _keepScreenOnSettingKey = 'settings.keep_screen_on';
  static const _lyricBlurSettingKey = 'settings.lyric_blur_enabled';
  static const _playerGameEnabledSettingKey = 'settings.player_game_enabled';
  static const _lyricOffsetSettingKey = 'settings.lyric_offset_ms';
  static const _miniPlayerFavoriteSettingKey =
      'settings.mini_player_favorite_enabled';

  /// 断连暂停持久化（B6）：进程被杀/重启后自启动流程读到它
  /// 就不自动播放，保证「拔耳机→暂停」的保护跨重启仍然 fail-closed。
  static const _disconnectPauseKey = 'playback.paused_by_disconnect';
  static const _queueSaveDebounceMs = 500;
  static const _positionSaveInterval = Duration(seconds: 5);
  static const listenTimeReportInterval = Duration(minutes: 5);
  static const _listenTimeCheckInterval = Duration(seconds: 15);
  static const _pendingListenTimeKey = 'settings.pending_listen_time_ms';
  static const _bluetoothLyricsTitleSyncSettingKey =
      'settings.bluetooth_lyrics_title_sync_enabled';
  static const _defaultEqualizerLevels = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
  static const equalizerPresets = [
    AudioEffectPreset(name: '平直', levels: _defaultEqualizerLevels),
    AudioEffectPreset(
      name: '流行',
      levels: [0, 250, 450, 350, 100, -100, 50, 300, 450, 500],
    ),
    AudioEffectPreset(
      name: '摇滚',
      levels: [500, 350, 150, -100, -250, -150, 150, 350, 550, 650],
    ),
    AudioEffectPreset(
      name: '人声',
      levels: [-250, -150, 0, 250, 500, 550, 350, 100, -100, -200],
    ),
    AudioEffectPreset(
      name: '低音',
      levels: [750, 650, 500, 250, 0, -100, -150, -200, -250, -300],
    ),
    AudioEffectPreset(
      name: '古典',
      levels: [350, 250, 100, 0, 150, 250, 300, 350, 250, 100],
    ),
    AudioEffectPreset(
      name: '电子',
      levels: [650, 450, 120, -120, -180, 100, 350, 550, 650, 700],
    ),
  ];

  /// 下载控制器（由 main.dart 在创建后注入，供 UI 访问下载功能）。
  DownloadController? downloadController;

  /// 缓存服务（由 main.dart 在创建后注入，用于歌词等缓存）。
  CacheService? cacheService;

  /// 本地音乐控制器（由 main.dart 在创建后注入，用于读取内嵌歌词等）。
  LocalMusicController? localMusic;

  /// 覆盖音源切换上限，仅供测试注入短超时；生产环境保持 null。
  final Duration? sourceChangeCeilingOverride;

  PlayerController(
    this._api,
    this._audioHandler, {
    Future<AudioSession> Function()? audioSessionProvider,
    this.sourceChangeCeilingOverride,
    NextTrackPrebuffer? nextTrackPrebuffer,
    NetworkProbe? networkProbe,
  }) : _session = PlaybackAudioSession(
         _audioHandler.audioPlayer,
         audioSessionProvider ?? (() => AudioSession.instance),
       ),
       _networkProbe = networkProbe ?? NetworkProbe(),
       _prebuffer = nextTrackPrebuffer ?? NextTrackPrebuffer() {
    // 设置恢复完成（含跨重启断连标记）前，闸门不做任何裁决：
    // 系统媒体入口可能在冷启动时抢先到达。
    unawaited(() async {
      try {
        await _restoreSettings();
      } finally {
        if (!_settingsRestored.isCompleted) _settingsRestored.complete();
      }
    }());
    _api.userId.addListener(_onFmAccountChanged);
    unawaited(_superLyric.registerPublisher());
    _audioHandler.attachTransportControls(
      onNext: () => _navigate(PlayOrigin.systemMedia),
      onPrevious: () => _navigate(PlayOrigin.systemMedia, back: true),
      onPause: _handleExternalPause,
      onPlay: _handleManualPlay,
      prepareSystemPlay: _prepareSystemPlay,
      onSystemPlayStarted: () => _confirmPlaybackStarted(systemMedia: true),
      onSeek: (position) => _dispatchingEngineSeek ? null : seek(position),
      onSkipToQueueItem: _playMediaQueueAt,
    );
    // 系统媒体会话（耳机键/车机/锁屏）直达 play()，必须过同一套闸门。
    _audioHandler.attachPlaybackGate((origin) {
      if (isRecognitionActive) {
        return PlayDecision.deny;
      }
      // 系统直接续播、会话激活和引擎重试也要核对当前选曲。
      if (!_selectionValid() ||
          (currentSong == null && _audioHandler.loadedSong != null)) {
        return PlayDecision.deny;
      }
      return _guard.decide(
        origin,
        _currentRouteSnapshot(),
        activeSession: _isSystemMediaSessionActive(origin),
      );
    });
    _audioHandler.attachGateReady(() => _settingsRestored.future);
    _desktopLyrics.setVisibilityChangedHandler(_handleDesktopLyricsVisibility);
    _desktopLyrics.setLockChangedHandler(_handleDesktopLyricsLockChanged);
    _positionSub = audioPlayer.positionStream.listen((value) {
      if (!_isSeeking) {
        _setPositionBase(value, playing: isPlaying);
      }
      _maybeCompleteFromPosition(value);
      _maybeStopClimaxPreview(value);
      _maybeTriggerDeferredPrefetch(value);
      _maybeTriggerNextPrebuffer(value);
      _syncLyricsFromPosition();
      // position 高频变化仅推送到 positionNotifier，避免全量广播触发整页 rebuild
    });
    _durationSub = audioPlayer.durationStream.listen((value) {
      duration = value ?? Duration.zero;
      notifyListeners();
    });
    _stateSub = audioPlayer.playerStateStream.listen((value) {
      final wasPlaying = isPlaying;
      isPlaying = value.playing;
      isBuffering =
          value.processingState == ProcessingState.loading ||
          value.processingState == ProcessingState.buffering;
      if (isBuffering && _prebuffer.isPreparing) {
        // 当前歌曲发生加载/卡顿时立即停掉下一首预缓冲，避免与主播放争抢带宽。
        _cancelNextPrebuffer();
      }
      if (!_isSeeking) {
        _setPositionBase(audioPlayer.position, playing: isPlaying);
      }
      // 引擎在无本应用暂停请求的情况下停止：极可能是系统因路由变化
      // （拔耳机/蓝牙断开）直接停掉 AudioTrack（MIUI 等不发 becomingNoisy
      // 且设备事件可能缺席）。真机实测发现这条被动路径会让断连完全
      // 无归因，媒体键 PLAY 被放行到扬声器外放——必须在此完成归因。
      if (!value.playing && wasPlaying) {
        if (value.processingState == ProcessingState.completed) {
          // 自然播完：先以 completion 归因，再跳过断连探测。若在扬声器/
          // 路由为空的快照上把「播完停住」误记成 disconnect，会持久化
          // playback.paused_by_disconnect 并阻断自动下一首与重启恢复。
          _guard.recordPause(PauseCause.completion, _currentRouteSnapshot());
        } else {
          _cancelNextPrebuffer();
          unawaited(_detectUnexpectedEnginePause());
        }
      }
      _syncListeningTimeTracker();
      if (isPlaying != wasPlaying) {
        _syncDesktopPlayState();
        if (!isPlaying) {
          _saveCurrentPosition();
        }
        if (!_isScrubbing) {
          _syncDesktopKaraokeProgress(force: true);
        }
      }
      _syncPositionSaving();
      _syncSuperLyricFromPosition(activeLyricIndex);
      _syncBluetoothLyricsFromPosition();
      notifyListeners();
    });
    _processingStateSub = audioPlayer.processingStateStream.distinct().listen((
      state,
    ) {
      if (state == ProcessingState.completed) {
        _maybeHandleNativeCompletion();
      } else {
        // 状态离开 completed：下一次播完应当能再次触发切歌。
        _completionConsumed = false;
      }
    });
    _androidAudioSessionSub = audioPlayer.androidAudioSessionIdStream.listen((
      sessionId,
    ) {
      _androidAudioSessionId = sessionId;
      unawaited(_refreshEqualizerConfig());
      unawaited(_applyEqualizer());
      unawaited(_applyBassBoost());
      unawaited(_applyVolumeNormalization());
    });
    // 先恢复用户的打断设置，再配置 AudioSession，避免首次播放与
    // 异步会话配置竞态，导致点歌后停在暂停状态。
    _audioSessionReady = _settingsRestored.future.then(
      (_) => _session.start(
        interruptionsEnabled: audioInterruptionEnabled,
        onInterruption: _handleInterruption,
        onRouteChange: _handleRouteChange,
      ),
    );
    unawaited(_audioSessionReady);
  }

  bool _disposed = false;
  final MusicApi _api;
  final MusicAudioHandler _audioHandler;
  final PlaybackAudioSession _session;
  late final Future<void> _audioSessionReady;

  /// 持久化设置恢复完成信号。
  ///
  /// 用于“开机自启播放”等依赖持久化开关值的流程等待设置加载完成，
  /// 避免在 [_restoreSettings] 完成前把开关误读为默认值。
  final Completer<void> _settingsRestored = Completer<void>();

  /// 设置（含开机自启开关）从本地恢复完成的 Future。
  Future<void> get settingsRestored => _settingsRestored.future;
  final AudioEffectsService _audioEffects = AudioEffectsService();
  final DesktopLyricsService _desktopLyrics = DesktopLyricsService();
  final PlaybackHistoryService _historyService = PlaybackHistoryService();
  final PlaybackStatsService _statsService = PlaybackStatsService();
  final SuperLyricService _superLyric = SuperLyricService();
  final BluetoothLyricsService _bluetoothLyrics = BluetoothLyricsService();

  AudioPlayer get audioPlayer => _audioHandler.audioPlayer;

  MusicApi get api => _api;

  late final StreamSubscription<Duration> _positionSub;
  late final StreamSubscription<Duration?> _durationSub;
  late final StreamSubscription<PlayerState> _stateSub;
  late final StreamSubscription<ProcessingState> _processingStateSub;
  late final StreamSubscription<int?> _androidAudioSessionSub;
  final Stopwatch _positionClock = Stopwatch();
  // 平滑位置的上一次取值：用于过滤位置流的小幅倒退（音频缓冲/时钟抖动），
  // 避免歌词高亮和卡拉OK进度出现回跳。seek/换歌的大跨度回退会重建基线。
  Duration _lastSmoothPosition = Duration.zero;
  final _order = PlaybackQueue();
  // 重选当前项或沿历史切歌也算新一次播放。续播、重试和音质重载沿用本次。
  bool _playRecorded = false;
  // 切音质取链期间原源仍能稳定起播。新选曲立即撤销，换档成功时再交接。
  int? _loadedRequestSerial;

  /// 高潮试听结束时间（播放到该时间自动暂停）。
  Duration? _climaxEndTime;

  /// 当前歌曲的高潮片段时间（用于进度条标记），可能为 null。
  SongClimax? climax;
  Timer? _completionFallbackTimer;
  Timer? _listenTimeTimer;
  Timer? _queueSaveTimer;
  Timer? _positionSaveTimer;
  Timer? _playCacheTimer;
  Timer? _bluetoothAnnounceTimer;
  @visibleForTesting
  DateTime Function() listeningTimeNow = DateTime.now;
  DateTime? _listenTimeStartedAt;
  // 结算一次播放时段，分别交给本地统计和服务端。两边独立确认、重试。
  Duration _pendingLocalListenTime = Duration.zero;
  Future<void>? _clearingPlaybackStats;
  late final SharedPreferences _listenPrefs;
  final _listeningAccounts = <String, _ListeningAccount>{};
  _ListeningAccount? _listeningAccount;
  int _listeningRevision = 0;
  static const List<Duration> _listenReportBackoffDelays = [
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 3),
    Duration(minutes: 10),
    Duration(minutes: 30),
  ];
  int _seekSerial = 0;
  // 仅在换源定位完成前有效。用户在取链或加载期间的定位优先于保存位置。
  Duration? _pendingLoadPosition;
  bool _isSeeking = false;
  bool _isScrubbing = false;
  int? _handlingCompletionRequest;
  int _playRequestSerial = 0;
  int _playAttemptSerial = 0;
  // 选曲先于取歌和本地预检。切音质也会换源，但不改变用户选中的目标。
  int _explicitSelectionSerial = 0;

  /// 页面等待点播结束时，仅为本次请求显示错误。重复点击同一首也算新请求。
  int get playRequestSerial => _playRequestSerial;

  /// 每次点播/切歌尝试的序号（包含本地文件预检阶段，避免预检失败不递增或通过后序号错位）。
  int get playAttemptSerial => _playAttemptSerial;

  /// 队列重建代次。
  ///
  /// 队列重建是「后台补全」，与播放请求（[prepareRestoredSong]、用户点歌）
  /// 是两条独立的链路，不能共用 [_playRequestSerial]：恢复预加载会自增
  /// 播放序号，若共用同一个序号，网络稍慢的重建就会被误判为过期而直接
  /// 放弃，导致 `QueueOrigin` 补全永远不生效。这里单独计数，只用于让
  /// 新的重建/用户换队列使旧重建失效。
  int _queueRebuildSerial = 0;
  // 主动换来源后，即使新列表也有旧曲，加载成功前仍保留原系统队列。
  bool _awaitingSourceLoad = false;
  Future<void> _sourceChangeTail = Future<void>.value();
  _PersonalFmMode _personalFmMode = _PersonalFmMode.off;
  bool get _isPersonalFmActive => _personalFmMode != _PersonalFmMode.off;
  bool _isLoadingPersonalFm = false;
  int _personalFmRequestSerial = 0;
  String? _fmAccountId;
  bool get _fmAccountValid =>
      _personalFmMode != _PersonalFmMode.awaitingAccount &&
      (_fmAccountId == null || _fmAccountId == _api.userId.value);
  // 首曲装入前的校验和回滚属于选曲。换档只接替音源请求，沿用同一校验。
  bool Function()? _pendingSelectionValid;
  int? _completedPlayRequest;

  /// 当前这一轮 `completed` 是否已经触发过「播完切歌」。
  ///
  /// just_audio 的 `completed` 是状态而非事件：切歌收尾时引擎可能还没把它
  /// 翻成 `ready`（WinRT MediaPlayer 的 setUrl 是异步翻状态的），此时
  /// [_finishSourceChange] 与 [_handleCompleted] 的 finally 都会轮询到这里，
  /// 把「新歌刚起播」误判成「又播完了」，于是多切一首。
  ///
  /// 这个标记保证一次播完只切一首；引擎状态离开 completed 时复位。
  bool _completionConsumed = false;
  bool _dispatchingEngineSeek = false;

  Future<void> _engineSeek(Duration position) {
    _dispatchingEngineSeek = true;
    try {
      return _audioHandler.seek(position);
    } finally {
      _dispatchingEngineSeek = false;
    }
  }

  bool _isAppForeground = true;
  bool _desktopLyricsPreviewVisible = false;

  /// 用户是否在本次后台运行中主动点击悬浮窗“关闭”按钮临时关闭了桌面歌词。
  /// 当用户再次“点开软件”（应用回到前台）时，会自动重置为 false，
  /// 使得桌面歌词重新“自启动”，而不会因为临时关闭悬浮窗而永久关闭设置开关。
  bool _desktopLyricsUserDismissed = false;

  Song? currentSong;
  List<Song> get queue => _order.visible;
  set queue(List<Song> songs) {
    _queueStateVersion++;
    _order.reset(songs);
    _cancelNextPrebuffer();
  }

  List<Song> get pendingSongs => _order.pending;
  bool isQueuedNext(Song song) => pendingSongs.any(song.matchesPlaybackTrack);
  bool get _shuffle =>
      !_isPersonalFmActive && playbackMode == PlaybackMode.shuffle;
  bool get canStartAutomatically =>
      _explicitSelectionSerial == 0 &&
      _playAttemptSerial == 0 &&
      _playRequestSerial == 0 &&
      _playbackIntentSerial == 0 &&
      _queueEditSerial == 0;
  int _queueEditSerial = 0;

  /// 当前队列来自哪个歌单/专辑（用于重启后重建完整队列）。
  QueueOrigin? _queueOrigin;

  QueueOrigin? get queueOrigin => _queueOrigin;

  /// 从磁盘恢复出来、尚未在音频引擎上生效的播放进度。
  ///
  /// 恢复队列时音频源还没加载，此时 seek 无效；由 [prepareRestoredSong]
  /// 在音源加载完成后取走并真正跳转，跳完即置空。
  Duration? _resumePosition;

  /// 是否还有待应用的恢复进度（UI 可据此显示「已恢复」提示）。
  bool get hasPendingResumePosition => _resumePosition != null;

  List<LyricLine> lyrics = const [];
  PlaybackMode _playbackMode = PlaybackMode.playlistLoop;
  PlaybackMode get playbackMode => _playbackMode;
  set playbackMode(PlaybackMode mode) {
    if (_playbackMode == mode || _isPersonalFmActive) return;
    _queueStateVersion++;
    _playbackMode = mode;
    _order.resetShuffle(_shuffle);
    if (mode != PlaybackMode.playlistLoop) {
      _cancelNextPrebuffer();
    }
  }

  Duration position = Duration.zero;

  /// 播放进度的高频通道。position 每 ~200ms 随音频 tick 变化，
  /// 若走 notifyListeners 会让所有订阅者全量 rebuild；改为独立
  /// ValueNotifier 后，只有进度条/时间等真正需要 position 的 UI 订阅它。
  final ValueNotifier<Duration> positionNotifier = ValueNotifier(Duration.zero);

  /// 仅反映「当前歌曲身份 + 播放状态」的细粒度通道，供歌曲列表行监听，
  /// 避免音量、均衡器、歌词、高潮、定时等变化触发整页列表重建。
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );

  /// 定时播放倒计时的细粒度通道（每秒跳动时不触发整应用 notifyListeners）。
  final ValueNotifier<Duration?> sleepTimerRemainingNotifier = ValueNotifier(
    null,
  );

  /// 生效音量的细粒度通道（拖动音量条 persist: false 时仅刷新音量控件）。
  final ValueNotifier<double> volumeNotifier = ValueNotifier(1.0);

  /// 均衡器与低音增强滑块拖动时的细粒度刷新版本号。
  final ValueNotifier<int> audioEffectsRevisionNotifier = ValueNotifier(0);

  void _syncPlaybackTrackNotifier() {
    if (_disposed) return;
    final song = currentSong;
    final next = (
      key: song == null ? null : trackKey(song),
      isPlaying: isPlaying,
    );
    if (playbackTrackNotifier.value != next) {
      playbackTrackNotifier.value = next;
    }
  }

  @override
  void notifyListeners() {
    _syncPlaybackTrackNotifier();
    super.notifyListeners();
  }

  Duration duration = Duration.zero;
  bool isPlaying = false;
  bool isBuffering = false;
  bool isPreparing = false;
  bool _isChangingSource = false;
  bool addListeningTimeEnabled = true;
  bool keepScreenOnEnabled = false;
  bool lyricBlurEnabled = true;
  bool playerGameEnabled = false;

  /// 歌词延迟补偿（毫秒）：正值表示歌词延后显示，负值表示提前显示。
  ///
  /// 蓝牙/车机等链路存在固定延迟时，用户可手动补偿（issue #205）。
  int lyricOffsetMs = 0;

  /// 歌词延迟补偿的最大绝对值。
  static const int maxLyricOffsetMs = 3000;

  /// 底部悬浮播放器是否显示收藏角标（issue #206：误触率高，可关闭）。
  bool showMiniPlayerFavorite = true;

  /// 仅未保存偏好时使用默认档位。
  AudioQuality audioQuality = AudioQuality.lossless;

  /// 下载音质：独立于播放音质（P0 策略）。
  /// 下载是持久性动作，应尽可能取最高可用；
  /// 播放音质关注的是即时流畅度，两者语义不同，不应耦合。
  /// 默认无损；下载控制器内部有降级链，实际码率不足无损时自动回退。
  /// 后续可扩展为独立设置项（setter 已预留）。
  // ignore: prefer_final_fields
  AudioQuality _downloadQuality = AudioQuality.lossless;
  AudioQuality get downloadQuality => _downloadQuality;

  /// 当前歌曲服务端实际返回的码率（null = 接口未提供）。
  int? _currentActualBr;
  int? get currentActualBr => _currentActualBr;

  /// 当前歌曲服务端实际返回的格式（"mp3"/"flac"，null = 未知）。
  String? _currentActualFormat;
  String? get currentActualFormat => _currentActualFormat;

  /// 当前歌曲实际音质标签：与当前已加载档位不一致时显示（如「实际 320K」）。
  String get currentActualQualityLabel => PlayUrl.qualityLabelFor(
    br: _currentActualBr,
    format: _currentActualFormat,
    requested: _activePlaybackQuality ?? audioQuality,
  );

  AudioQuality? _activePlaybackQuality;
  String? _activeDownloadPath;

  // 本地文件、手动下载和在线缓存分别处理。缓存仍按请求音质匹配。
  bool get isLocalPlaybackFile => currentSong?.source == SongSource.local;

  bool get isPlayingDownload => _activeDownloadPath != null;

  DownloadEntry? _matchingDownload(Song song, String? path) {
    if (path == null || song.source == SongSource.local) return null;
    final entry = downloadController?.entryFor(song);
    return entry?.status == DownloadStatus.downloaded && entry?.filePath == path
        ? entry
        : null;
  }

  // 仅在引擎接受音源且请求仍有效时发布，失败的换档不能污染原音源。
  void _recordLoadedQuality(
    AudioQuality? quality,
    DownloadEntry? download,
    PlayUrl? resolved,
  ) {
    _activeDownloadPath = download?.filePath;
    _activePlaybackQuality = download?.quality ?? quality;
    _currentActualBr = resolved?.actualBr;
    _currentActualFormat =
        resolved?.actualFormat ??
        (download == null
            ? null
            : PlayUrl.formatFromUrl(download.filePath ?? ''));
  }

  /// 队列和系统切歌没有页面等待结果，由应用层负责显示失败原因。
  ValueChanged<String>? onUnavailableQueueFile;

  /// 当前已成功加载到音频引擎的实际音质；未加载或本地文件为 null。
  AudioQuality? get activeAudioQuality => _activePlaybackQuality;

  /// 播放界面徽标/选择器展示的音质：当前曲目已有实际播放音质时展示实际音质，
  /// 避免目标音质切换失败后界面误显示目标徽标；否则回退到偏好音质。
  AudioQuality get displayAudioQuality => currentSong == null
      ? audioQuality
      : _activePlaybackQuality ?? audioQuality;

  bool get isPersonalFmActive => _isPersonalFmActive;

  bool get isLoadingPersonalFm => _isLoadingPersonalFm;

  /// 是否开启音质智能切换（播放失败时自动降级重试）。
  /// P0 策略：默认开启，让首次失败的降级自动生效。
  /// 已设置过的用户从持久化读取，不受此默认值影响。
  bool smartQualityEnabled = true;

  /// 沿用旧自适应设置键管理移动网络。蓝牙限制独立保存。
  bool adaptiveQualityEnabled = false;

  bool allowLosslessOnBluetooth = true;
  bool get _hasQualityLimit =>
      adaptiveQualityEnabled || !allowLosslessOnBluetooth;

  /// 网络类型探测（短 TTL 缓存，避免连续切歌重复查询）。
  final NetworkProbe _networkProbe;

  /// 下一首播放地址预热（P2）：切歌时直接命中，省一次解析往返。
  final UrlWarmCache _warmCache = UrlWarmCache();

  /// 下一首音频首段预缓冲 + 本地回环代理：在尾声提前建立连接并缓冲 3~5 秒，
  /// 正式切歌时零重复下载地无缝复用。
  final NextTrackPrebuffer _prebuffer;

  /// 只读预缓冲统计，供测试与诊断核对命中、字节复用与连接清理情况。
  NextTrackPrebufferStats get nextTrackPrebufferStats => _prebuffer.stats;

  /// 正在预取的歌曲 hash，避免同一首重复发起。
  final Set<String> _prefetching = <String>{};
  AudioQuality? _deferredPrefetchQuality;
  String? _deferredPrefetchForKey;
  static const Duration _immediatePrefetchDurationLimit = Duration(minutes: 4);
  static const Duration _deferredPrefetchLeadTime = Duration(seconds: 60);
  static const Duration _prebufferTriggerLeadTime = Duration(seconds: 14);
  static const Duration _prebufferCancelThreshold = Duration(seconds: 25);
  static const Duration _minCurrentBufferAhead = Duration(seconds: 6);
  int _prebufferPlanSerial = 0;
  String? _prebufferPreparingKey;
  String? _prebufferAttemptedKey;
  bool _isCurrentTrackNetworkStream = false;
  bool autoPlayOnStartupEnabled = false;
  bool resumeLastPlaylistOnStartupEnabled = false;
  double playbackSpeed = 1.0;
  bool equalizerEnabled = false;
  List<int> equalizerLevels = List<int>.of(_defaultEqualizerLevels);
  String equalizerPresetName = '平直';
  EqualizerConfig equalizerConfig = EqualizerConfig.fallback(
    _defaultEqualizerLevels,
  );
  bool bassBoostEnabled = false;
  double bassBoostStrength = 0.45;
  bool audioInterruptionEnabled = true;
  bool autoResumeAfterInterruption = true;
  bool autoPlayOnDeviceConnected = false;

  /// 蓝牙/耳机断开（becomingNoisy）时是否立即停止播放，防止误外放。
  ///
  /// 默认 true（断开即停止，不再自动恢复）。关闭后回到旧行为：
  /// 断开时依据 [autoResumeAfterInterruption] 决定是否恢复。
  bool autoPauseOnDeviceDisconnect = true;
  bool volumeNormalizationEnabled = false;
  bool bluetoothLyricsEnabled = false;
  // 普通蓝牙车机只读取 AVRCP 标题，不会读取手机上的歌词广播或 extras。
  bool bluetoothLyricsTitleSyncEnabled = true;
  bool desktopLyricsEnabled = false;
  DesktopLyricsSettings desktopLyricsSettings = const DesktopLyricsSettings();
  Timer? _autoResumeTimer;

  /// 播放安全闸门：焦点阶段/暂停原因/路由快照的唯一载体（I5）。
  ///
  /// 替代原先散落的四个布尔（_wasPlayingAtInterruption/_isAudioInterrupted/
  /// _interruptionRequiresPause/_resumeBlockedByDisconnect），
  /// 「能不能出声」只经 [_guard.decide] 判断。
  final PlaybackGuard _guard = PlaybackGuard();

  @visibleForTesting
  PlaybackGuard get debugPlaybackGuard => _guard;

  int _autoResumeSerial = 0;
  int _playbackIntentSerial = 0;
  String? _recognitionSessionId;
  Future<bool>? _recognitionPause;
  Song? _recognitionSuspendedSong;
  int? _recognitionSuspendedIntent;

  /// 识曲采集期间占用音频播放出口。它与是否需要恢复原曲分开维护。
  bool get isRecognitionActive => _recognitionSessionId != null;
  // 私人 FM 取歌时尚未换源，不能把它的播放意图交给正在装入的旧曲。
  ({int serial, PlayOrigin origin})? _pendingSourcePlay;

  PlayOrigin? get _pendingPlayOrigin {
    final play = _pendingSourcePlay;
    if (play != null && play.serial == _playbackIntentSerial) {
      return play.origin;
    }
    return null;
  }

  int? _activeSystemMediaIntent;
  int? _interruptedIntent;

  // 只有实际播放过的会话才能在换源间隙延续系统播控资格。
  // 冷启动的自动取链也有待播意图，此时仍须拦截仅通话蓝牙上的系统起播。
  bool get _isPlaybackSessionActive =>
      audioPlayer.playing || _activeSystemMediaIntent == _playbackIntentSerial;

  bool _isSystemMediaSessionActive(PlayOrigin origin) =>
      origin == PlayOrigin.systemMedia && _isPlaybackSessionActive;

  Duration? get sleepTimerRemaining => sleepTimerRemainingNotifier.value;
  set sleepTimerRemaining(Duration? value) {
    if (sleepTimerRemainingNotifier.value != value) {
      sleepTimerRemainingNotifier.value = value;
    }
  }

  Timer? _sleepTimer;
  DateTime? _sleepTimerEnd;
  bool _sleepFinishCurrentSong = false;
  bool _sleepFinishCurrentSongOption = false;
  String? errorMessage;
  int seekRevision = 0;
  int? _androidAudioSessionId;
  bool get isScrubbing => _isScrubbing;
  bool get isAudioEffectsSupported => _audioEffects.isAudioEffectsSupported;
  bool get isBassBoostSupported => _audioEffects.isBassBoostSupported;
  bool get isAudioSessionControlsSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);
  bool get isKeepScreenOnSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.macOS);
  double _volume = 1.0;
  bool _isMuted = false;
  bool _volumeDragDirty = false;
  ({Song song, int? lyricSession, List<LyricLine> lines})? _pendingLyrics;
  int _lyricSessionSerial = 0;
  int? _loadedLyricSessionSerial;
  bool _lyricRequestFailed = false;

  /// 当前生效播放音量（0.0~1.0，静音时返回 0.0）。
  double get volume => _isMuted ? 0.0 : _volume;

  /// 用户设定的非静音基准音量（即使处于静音状态也保留原值，取消静音时精确恢复）。
  double get unmutedVolume => _volume;

  bool get isMuted => _isMuted || _volume <= 0.0001;
  String get audioEffectsLabel {
    if (!isAudioEffectsSupported) {
      return '当前平台暂不支持';
    }
    if (equalizerEnabled) {
      return '均衡器：$equalizerPresetName';
    }
    if (bassBoostEnabled) {
      return 'Bass ${(bassBoostStrength * 100).round()}%';
    }
    return '关闭';
  }

  String get playbackSpeedLabel {
    if (playbackSpeed == playbackSpeed.roundToDouble()) {
      return '${playbackSpeed.round()}x';
    }
    return '${playbackSpeed}x';
  }

  Duration get smoothPosition {
    final raw = _isScrubbing
        ? position
        : (!isPlaying
              ? position
              : position +
                    Duration(
                      microseconds:
                          (_positionClock.elapsedMicroseconds * playbackSpeed)
                              .round(),
                    ));
    var value = raw;
    if (value < Duration.zero) {
      value = Duration.zero;
    } else if (duration > Duration.zero && value > duration) {
      value = duration;
    }
    if (_isScrubbing) {
      // 拖动进度条时位置必须严格跟随手指。
      _lastSmoothPosition = value;
      return value;
    }
    if (value < _lastSmoothPosition) {
      if (_lastSmoothPosition - value > const Duration(milliseconds: 250)) {
        // 明显回退：视为 seek 或切歌，直接重建基线。
        _lastSmoothPosition = value;
      }
    } else {
      _lastSmoothPosition = value;
    }
    return _lastSmoothPosition;
  }

  int get currentIndex {
    final song = currentSong;
    if (song == null) {
      return -1;
    }
    return _order.visibleIndexOf(song);
  }

  int get activeLyricIndex =>
      lyrics.isEmpty ? -1 : lyricIndexAt(lyrics, lyricPosition);

  /// 应用歌词延迟补偿后的播放位置，供歌词高亮/滚动/逐字进度统一使用。
  Duration get lyricPosition {
    // just_audio 已按实际倍速和缓冲状态计算当前位置。macOS 逐帧读取，
    // 不再从最后一次 positionStream 回调按固定 1x 计时。
    final Duration time;
    final pending = _pendingLoadPosition;
    if (pending != null && !_isScrubbing) {
      // 引擎换源时会短暂归零。页面和各输出应沿用即将定位的那一句。
      time = _clampPosition(pending);
    } else if (MacosSystemService.isMacOS &&
        (_isScrubbing || _isSeeking || !isPlaying)) {
      // 显式定位或暂停必须保留精确位置，不能被平滑进度的 250 ms 防抖吞掉。
      time = position;
    } else if (MacosSystemService.isMacOS &&
        currentSong != null &&
        identical(_audioHandler.loadedSong, currentSong)) {
      time = _clampPosition(audioPlayer.position);
    } else {
      time = smoothPosition;
    }
    return time - Duration(milliseconds: lyricOffsetMs);
  }

  /// 从歌词时间反推音频位置，手机和车机共用同一补偿方向。
  Duration lyricSeekTarget(Duration time) {
    final target = time + Duration(milliseconds: lyricOffsetMs);
    return target.isNegative ? Duration.zero : target;
  }

  /// 设置歌词延迟补偿（毫秒，范围 ±[maxLyricOffsetMs]）。
  Future<void> setLyricOffsetMs(int offsetMs) async {
    final clamped = offsetMs.clamp(-maxLyricOffsetMs, maxLyricOffsetMs);
    if (lyricOffsetMs == clamped) return;
    lyricOffsetMs = clamped;
    _syncLyricsFromPosition(forceKaraoke: true);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_lyricOffsetSettingKey, clamped);
    notifyListeners();
  }

  /// 设置底部悬浮播放器是否显示收藏角标。
  Future<void> setShowMiniPlayerFavorite(bool enabled) async {
    if (showMiniPlayerFavorite == enabled) return;
    showMiniPlayerFavorite = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_miniPlayerFavoriteSettingKey, enabled);
    notifyListeners();
  }

  String get playbackModeLabel {
    if (_isPersonalFmActive) return '私人 FM';
    return switch (playbackMode) {
      PlaybackMode.playlistLoop => '歌单循环',
      PlaybackMode.shuffle => '随机播放',
      PlaybackMode.singleLoop => '单曲循环',
    };
  }

  PlaybackMode cyclePlaybackMode() {
    if (_isPersonalFmActive) return playbackMode;
    playbackMode = switch (playbackMode) {
      PlaybackMode.playlistLoop => PlaybackMode.shuffle,
      PlaybackMode.shuffle => PlaybackMode.singleLoop,
      PlaybackMode.singleLoop => PlaybackMode.playlistLoop,
    };
    _saveQueueState();
    notifyListeners();
    return playbackMode;
  }

  Future<void> setAddListeningTimeEnabled(bool enabled) async {
    if (addListeningTimeEnabled == enabled) {
      return;
    }
    addListeningTimeEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_listenTimeSettingKey, enabled);
    if (!enabled) {
      _resetListeningTimeTracker();
    } else {
      _syncListeningTimeTracker();
    }
    notifyListeners();
  }

  Future<void> setKeepScreenOnEnabled(bool enabled) async {
    if (keepScreenOnEnabled == enabled) {
      return;
    }
    keepScreenOnEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keepScreenOnSettingKey, enabled);
    notifyListeners();
  }

  Future<void> setLyricBlurEnabled(bool enabled) async {
    if (lyricBlurEnabled == enabled) {
      return;
    }
    lyricBlurEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_lyricBlurSettingKey, enabled);
    notifyListeners();
  }

  Future<void> setPlayerGameEnabled(bool enabled) async {
    if (playerGameEnabled == enabled) {
      return;
    }
    playerGameEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_playerGameEnabledSettingKey, enabled);
    notifyListeners();
  }

  static bool _requiresLocalFilePreflight(Song song) =>
      !kIsWeb &&
      song.source == SongSource.local &&
      !song.id.startsWith('content://');

  /// 检查完成前不切歌、不替换队列。期间发生暂停、点歌或编辑时丢弃旧结果。
  Future<_FileCheck> _checkLocalFile(
    Song song, {
    PlayOrigin? queueOrigin,
    QueueStep? step,
  }) async {
    final selection = _explicitSelectionSerial;
    final attempt = _playAttemptSerial;
    final intent = _playbackIntentSerial;
    final edit = _queueEditSerial;
    final source = _order.source;
    final exists = song.id.isNotEmpty && await File(song.id).exists();
    if (selection != _explicitSelectionSerial ||
        attempt != _playAttemptSerial ||
        intent != _playbackIntentSerial ||
        edit != _queueEditSerial ||
        !identical(source, _order.source)) {
      return _FileCheck.cancelled;
    }
    if (exists) return _FileCheck.available;
    if (step != null && _order.discardMissingForward(step)) {
      _saveQueueState();
      onUnavailableQueueFile?.call('已跳过历史中失联的本地歌曲');
      return _FileCheck.skipHistory;
    }
    const message = '本地音频文件不存在或已移动';
    errorMessage = FileSystemException(message, song.id).toString();
    if (queueOrigin == PlayOrigin.automatic ||
        queueOrigin == PlayOrigin.trackTransition) {
      // 自然播完后停止，避免引擎继续报告播放中。保留待播项供重试。
      unawaited(_enginePause(userInitiated: false));
    }
    if (queueOrigin != null) onUnavailableQueueFile?.call(message);
    notifyListeners();
    return _FileCheck.cancelled;
  }

  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
    bool Function()? isStillValid,
  }) async {
    final previousSource = _order.source;
    final previousSong = currentSong;
    final previousQueueState = isStillValid == null ? null : _order.snapshot();
    final previousOrigin = _queueOrigin;
    final effectiveOrigin =
        playOrigin ??
        (userInitiated ? PlayOrigin.userTap : PlayOrigin.automatic);
    if (isRecognitionActive) return;
    if (userInitiated) _explicitSelectionSerial++;
    final selection = _explicitSelectionSerial;
    var invalidated = false;
    void restoreIfInvalid() {
      if (_disposed || invalidated || selection != _explicitSelectionSerial) {
        return;
      }
      invalidated = true;
      _cancelFmPlayback();
      if (previousSong != null && previousQueueState != null) {
        _order.restore(
          previousSource,
          previousSong,
          previousQueueState,
          shuffle: _shuffle,
        );
        currentSong = previousSong;
      } else {
        _order.reset(const []);
        currentSong = null;
      }
      _queueOrigin = previousOrigin;
      _saveQueueState();
      notifyListeners();
    }

    bool valid() {
      if (isStillValid?.call() ?? true) return true;
      restoreIfInvalid();
      return false;
    }

    if (!valid()) return;
    if (effectiveOrigin == PlayOrigin.externalLink &&
        !await _allowExternal(effectiveOrigin)) {
      return;
    }
    if (!valid()) return;

    _playAttemptSerial++;
    if (_requiresLocalFilePreflight(song) &&
        await _checkLocalFile(song) != _FileCheck.available) {
      return;
    }

    if (userInitiated && effectiveOrigin == PlayOrigin.userTap) {
      _handleManualPlay();
    }

    // 页面点播建立来源。队列内切歌直接选择步骤，不把展示列表反写成来源。
    final supplied = queue != null && queue.isNotEmpty;
    final songs = supplied ? queue : _order.source;
    final within = trackIndex(songs, song) >= 0;
    final keep =
        within &&
        identical(songs, _order.source) &&
        (!_isPersonalFmActive || preservePersonalFmSession);
    if (!preservePersonalFmSession) _leaveFm();
    // 私人 FM 和首页短视频 FM 都有发起账号。加载结束后不再持有页面回调。
    if (isStillValid != null) _fmAccountId = _api.userId.value;
    if (!keep) {
      _replaceSource(within ? songs : [song], origin);
      _awaitingSourceLoad = true;
    } else if (origin != null) {
      _queueOrigin = origin;
    }
    await _playStep(
      _order.normal(song),
      effectiveOrigin,
      incrementAttempt: false,
      isStillValid: isStillValid == null ? null : valid,
    );
  }

  bool _selectionValid() =>
      (_pendingSelectionValid?.call() ?? true) && _fmAccountValid;

  bool _currentSourceRequest(int serial) =>
      serial == _playRequestSerial && _selectionValid();

  void _onFmAccountChanged() {
    // 首曲未完成时先回滚普通队列。已接管的 FM 不能留给新账号续播。
    _pendingSelectionValid?.call();
    if (_isPersonalFmActive || _fmAccountId != null) {
      if (_personalFmMode == _PersonalFmMode.awaitingAccount) {
        _leaveFm();
      } else {
        _cancelFmPlayback();
      }
      _replaceSource(const [], null);
      currentSong = null;
      _saveQueueState();
    } else if (_isLoadingPersonalFm) {
      // 只在取推荐，尚未接管原来的普通歌曲。
      _leaveFm();
    } else {
      return;
    }
    notifyListeners();
  }

  void _cancelFmPlayback() {
    _pendingSelectionValid = null;
    _leaveFm();
    _cancelAutomaticResume();
    _pendingSourcePlay = null;
    _pendingLoadPosition = null;
    _loadedRequestSerial = null;
    _playRequestSerial++;
    _playAttemptSerial++;
    _isChangingSource = false;
    isPreparing = false;
    _awaitingSourceLoad = false;
    unawaited(_enginePause(userInitiated: false));
    unawaited(_session.setSwitchMuted(false));
  }

  void _leaveFm() {
    _cancelNextPrebuffer();
    if (_isPersonalFmActive) _queueStateVersion++;
    _personalFmMode = _PersonalFmMode.off;
    _isLoadingPersonalFm = false;
    _fmAccountId = null;
    _personalFmRequestSerial++;
  }

  void _replaceSource(List<Song> songs, QueueOrigin? origin) {
    _queueStateVersion++;
    _queueRebuildSerial++;
    _queueOrigin = origin;
    _order.reset(songs);
    _order.resetShuffle(_shuffle);
    _cancelNextPrebuffer();
  }

  Future<void> _playStep(
    QueueStep step,
    PlayOrigin effectiveOrigin, {
    bool incrementAttempt = true,
    bool retrySelection = false,
    bool Function()? isStillValid,
  }) async {
    if (!_fmAccountValid || isStillValid?.call() == false) return;
    if (incrementAttempt) {
      _playAttemptSerial++;
      while (_requiresLocalFilePreflight(step.song)) {
        final check = await _checkLocalFile(
          step.song,
          queueOrigin: effectiveOrigin,
          step: step,
        );
        if (isStillValid?.call() == false) return;
        if (check == _FileCheck.available) break;
        if (check == _FileCheck.cancelled) return;
        final next = _order.next(shuffle: _shuffle, fm: _isPersonalFmActive);
        if (next == null) {
          if (_isPersonalFmActive) {
            await _loadNextPersonalFmBatch(effectiveOrigin);
          }
          return;
        }
        step = next;
      }
    }
    final song = step.song;
    _pendingSelectionValid = isStillValid;
    final requestSerial = _beginSourceChange(
      playOrigin: effectiveOrigin,
      incrementAttempt: false,
    );
    bool currentRequest() => _currentSourceRequest(requestSerial);
    if (!currentRequest()) return;
    // 原选曲尚未装入时，重复点选或按播放重试仍可用这次取词。
    // 换来源会重置 selected，B → C → B 也必须开启新会话。
    final selected = _order.selected;
    final reuseLyrics =
        selected != null &&
        identical(selected.song, song) &&
        selected.anchor == step.anchor &&
        selected.temporary == step.temporary &&
        _lyricSessionSerial != 0 &&
        _loadedLyricSessionSerial != _lyricSessionSerial &&
        !_lyricRequestFailed;
    _audioHandler.cancelPendingPlay();
    _loadedRequestSerial = null;
    if (!retrySelection) _playRecorded = false;
    _order.select(step);
    _isScrubbing = false;
    _isSeeking = false;
    _seekSerial++;
    _climaxEndTime = null;
    climax = null;
    _deferredPrefetchQuality = null;
    _deferredPrefetchForKey = null;
    _invalidatePrebufferPlan();
    final incomingSongKey = song.hash.isNotEmpty ? song.hash : song.id;
    if (!_prebuffer.matchesPreparedTrack(incomingSongKey)) {
      _prebuffer.cancelPrepared();
    }
    _playCacheTimer?.cancel();
    unawaited(downloadController?.cancelActivePlayCache());
    errorMessage = null;
    final previousSong = currentSong;
    if (previousSong != song) {
      _currentActualBr = null;
      _currentActualFormat = null;
      _activePlaybackQuality = null;
      _activeDownloadPath = null;
    }
    if (previousSong != null &&
        previousSong != song &&
        audioPlayer.playing &&
        audioPlayer.processingState != ProcessingState.completed &&
        _handlingCompletionRequest == null) {
      // 切歌时暂时静音，保留后台播放的音频焦点和 WakeLock。
      unawaited(_session.setSwitchMuted(true));
    }
    currentSong = song;
    // 重试预载失败的原选曲仍从保存位置开始。主动重新点歌从头播放。
    if (!retrySelection || !identical(previousSong, song)) {
      _resumePosition = null;
    }
    lyrics = const [];
    _lastDesktopLyricIndex = -1;
    _lastKaraokeIndex = -1;
    _lastKaraokeAnchorAt = null;
    _lastKaraokeAnchorPos = null;
    _lastKaraokePlaying = null;
    _lastSuperLyricIndex = -1;
    if (_lastSuperLyricPlaying) {
      _lastSuperLyricPlaying = false;
      unawaited(_superLyric.sendStop());
    }
    _lastBluetoothLyricIndex = -1;
    // 新歌曲尚未起播，首个位置 tick 应能重新发布真实播放状态。
    _lastBluetoothPlaying = false;
    // 起播确认后再保存，避免每次切歌在加载前后各序列化一次完整队列。
    _queueStateVersion++;
    _queueSaveTimer?.cancel();
    _syncPositionSaving();
    notifyListeners();
    // 预缓存封面图，避免打开播放页时出现纯色背景闪烁
    _precacheCover(song);
    unawaited(_syncDesktopLyricsVisibility());
    unawaited(_loadClimax(song));
    final lyricSession = reuseLyrics
        ? _lyricSessionSerial
        : _startLyricSession(song);

    NextTrackPrebufferClaim? claimedPrebuffer;
    try {
      String url;
      String? networkUrl;
      final requestedQuality = audioQuality;
      var plannedQuality = requestedQuality;
      AudioQuality? loadedQuality;
      PlayUrl? resolved;
      debugPrint(
        '[KA Music][playback] request=$requestSerial local-lookup begin',
      );
      var local = await downloadController?.localPathFor(
        song,
        requestedQuality,
      );
      if (!currentRequest()) return;
      if (local == null && song.source != SongSource.local) {
        plannedQuality = (await _decideQuality(requestedQuality)).effective;
        if (!currentRequest()) return;
        if (plannedQuality != requestedQuality) {
          local = await downloadController?.localPathFor(song, plannedQuality);
          if (!currentRequest()) return;
        }
      }
      PlaybackCapture? capture;
      var networkQuality = plannedQuality;
      final download = _matchingDownload(song, local);
      debugPrint(
        '[KA Music][playback] request=$requestSerial local-lookup complete '
        'found=${local != null}',
      );
      if (local != null) {
        _prebuffer.cancelPrepared();
        url = local;
        loadedQuality = song.source == SongSource.local ? null : plannedQuality;
      } else if (song.source == SongSource.local) {
        _prebuffer.cancelPrepared();
        if (_requiresLocalFilePreflight(song) &&
            !await File(song.id).exists()) {
          throw FileSystemException('本地音频文件不存在或已移动', song.id);
        }
        url = song.id;
        loadedQuality = null;
      } else {
        if (!song.isCloudDrive && _prebuffer.isSupported) {
          final songKey = song.hash.isNotEmpty ? song.hash : song.id;
          claimedPrebuffer = await _prebuffer.claim(
            trackKey: songKey,
            requestedQuality: requestedQuality,
            plannedQuality: plannedQuality,
            effectiveQuality: plannedQuality,
            smartQualityEnabled: smartQualityEnabled,
          );
          if (requestSerial != _playRequestSerial) {
            if (claimedPrebuffer != null) {
              _prebuffer.releaseActive(
                onlySessionId: claimedPrebuffer.sessionId,
              );
            }
            return;
          }
          if (claimedPrebuffer != null) {
            // 同步消费预热地址，保持 prefetchHits 统计语义与原链路完全一致。
            final consumedWarm = _warmCache.take(songKey, plannedQuality);
            if (consumedWarm != null) {
              unawaited(
                _statsService
                    .recordQualityOutcome(prefetchHits: 1)
                    .catchError((_) {}),
              );
            }
            url = claimedPrebuffer.proxyUrl;
            networkUrl = claimedPrebuffer.playUrl.url;
            resolved = claimedPrebuffer.playUrl;
            networkQuality = claimedPrebuffer.quality;
            loadedQuality = claimedPrebuffer.quality;
            final downloads = downloadController;
            if (downloads != null &&
                resolved.labelFor(networkQuality).isEmpty) {
              capture = _prebuffer.capturePlayback(
                claimedPrebuffer.sessionId,
                (length) => downloads.beginPlaybackCapture(
                  song,
                  networkQuality,
                  length,
                ),
              );
            }
            debugPrint(
              '[KA Music][playback] request=$requestSerial prebuffer-hit '
              'bytes=${claimedPrebuffer.prebufferedBytes} '
              'inFlight=${claimedPrebuffer.wasInFlight}',
            );
          } else {
            debugPrint(
              '[KA Music][playback] request=$requestSerial url-resolve begin',
            );
            final (playUrl, quality) = await _resolvePlayUrl(
              song,
              requestSerial,
              plannedQuality: plannedQuality,
            );
            networkQuality = quality;
            loadedQuality = quality;
            if (!currentRequest()) return;
            debugPrint(
              '[KA Music][playback] request=$requestSerial url-resolve complete '
              'empty=${playUrl.url.isEmpty}',
            );
            if (playUrl.url.isEmpty) {
              throw Exception(
                song.source == SongSource.netease
                    ? '网易云歌曲暂时没有可播放地址'
                    : '这首歌暂时没有可播放地址',
              );
            }
            url = playUrl.url;
            networkUrl = playUrl.url;
            resolved = playUrl;
          }
        } else {
          _prebuffer.cancelPrepared();
          debugPrint(
            '[KA Music][playback] request=$requestSerial url-resolve begin',
          );
          final (playUrl, quality) = await _resolvePlayUrl(
            song,
            requestSerial,
            plannedQuality: plannedQuality,
          );
          networkQuality = quality;
          loadedQuality = quality;
          if (!currentRequest()) return;
          debugPrint(
            '[KA Music][playback] request=$requestSerial url-resolve complete '
            'empty=${playUrl.url.isEmpty}',
          );
          if (playUrl.url.isEmpty) {
            throw Exception(
              song.isCloudDrive
                  ? '云盘歌曲暂时没有可播放地址'
                  : song.source == SongSource.netease
                  ? '网易云歌曲暂时没有可播放地址'
                  : '这首歌暂时没有可播放地址',
            );
          }
          url = playUrl.url;
          networkUrl = playUrl.url;
          resolved = playUrl;
        }
      }
      if (!currentRequest()) {
        if (claimedPrebuffer != null) {
          _prebuffer.releaseActive(onlySessionId: claimedPrebuffer.sessionId);
        }
        return;
      }

      // setUrl/setAudioSource 不能并发执行。快速点击“下一曲”时，让已经开始的
      // 音源切换先安全结束，再由最后一次请求接管，避免旧请求反向覆盖新歌曲。
      debugPrint(
        '[KA Music][playback] request=$requestSerial source-queue enter',
      );
      await _serializeSourceChange(() async {
        if (!currentRequest()) {
          final staleClaim = claimedPrebuffer;
          if (staleClaim != null) {
            _prebuffer.releaseActive(onlySessionId: staleClaim.sessionId);
          }
          return;
        }
        if (claimedPrebuffer == null) {
          _prebuffer.releaseActive();
        }
        debugPrint(
          '[KA Music][playback] request=$requestSerial source-load begin',
        );
        try {
          await _loadSongIntoHandler(
            song: song,
            url: url,
            requestSerial: requestSerial,
          );
        } catch (proxyError) {
          final activeClaim = claimedPrebuffer;
          if (activeClaim == null || networkUrl == null || !currentRequest()) {
            rethrow;
          }
          debugPrint(
            '[KA Music][prebuffer] proxy load failed, fallback to direct url: '
            '$proxyError',
          );
          _prebuffer.releaseActive(onlySessionId: activeClaim.sessionId);
          claimedPrebuffer = null;
          capture = null;
          await _loadSongIntoHandler(
            song: song,
            url: networkUrl,
            requestSerial: requestSerial,
          );
        }
        if (!currentRequest()) {
          final staleClaim = claimedPrebuffer;
          if (staleClaim != null) {
            _prebuffer.releaseActive(onlySessionId: staleClaim.sessionId);
          }
          return;
        }
        _isCurrentTrackNetworkStream = networkUrl != null;
        _loadedLyricSessionSerial = lyricSession;
        _recordLoadedQuality(loadedQuality, download, resolved);
        debugPrint(
          '[KA Music][playback] request=$requestSerial source-loaded '
          'local=${networkUrl == null}',
        );

        void releaseStaleClaim() {
          final staleClaim = claimedPrebuffer;
          if (staleClaim != null) {
            _prebuffer.releaseActive(onlySessionId: staleClaim.sessionId);
            claimedPrebuffer = null;
          }
        }

        if (_resumePosition != null || _pendingLoadPosition != null) {
          await _applyLoadedPosition(requestSerial);
          if (!currentRequest()) {
            releaseStaleClaim();
            return;
          }
        }
        // 由当前请求解除静音，包括接管旧切歌请求时留下的静音。
        await _session.setSwitchMuted(false);
        if (!currentRequest()) {
          releaseStaleClaim();
          return;
        }
        isPreparing = false;
        _commitPendingLyrics(song, lyricSession);
        notifyListeners();
        _syncLoadedLyricsOutputs(song, expectedLyricSession: lyricSession);
        await _startPendingPlayback(requestSerial);
        if (!currentRequest()) {
          releaseStaleClaim();
          return;
        }
        unawaited(_applyVolumeNormalization());
        unawaited(_applyEqualizer());
        unawaited(_applyBassBoost());
        debugPrint(
          '[KA Music][playback] request=$requestSerial started '
          'playing=${audioPlayer.playing} '
          'state=${audioPlayer.processingState.name}',
        );

        if (!audioPlayer.playing ||
            _pendingSourcePlay?.serial != _playbackIntentSerial) {
          unawaited(capture?.discard());
          return;
        }
        // 起播确认后再安排预取下一首：长曲推迟至尾声前 60s 再预热，避免签名过期。
        _armNextPrefetch(song, plannedQuality);
        // 稳定播放 15 秒后再后台缓存（避免快速切歌重复消耗大量流量）
        if (networkUrl != null) {
          _schedulePlayCache(
            song,
            networkQuality,
            networkUrl,
            capture: capture,
          );
        }
      });
    } catch (error) {
      if (claimedPrebuffer != null) {
        _prebuffer.releaseActive(onlySessionId: claimedPrebuffer!.sessionId);
      }
      if (!currentRequest()) return;
      debugPrint('[KA Music][playback] request=$requestSerial failed: $error');
      errorMessage = error.toString();
      unawaited(_enginePause(userInitiated: false));
      notifyListeners();
    } finally {
      if (requestSerial == _playRequestSerial) _saveQueueState();
      _finishSourceChange(requestSerial);
    }
  }

  int _beginSourceChange({
    required PlayOrigin? playOrigin,
    bool incrementAttempt = true,
  }) {
    if (incrementAttempt) {
      _playAttemptSerial++;
    }
    if (audioPlayer.playing && playOrigin != null) {
      _activeSystemMediaIntent = _playbackIntentSerial;
    }
    _pendingLoadPosition = null;
    _pendingSourcePlay = playOrigin == null
        ? null
        : (serial: _playbackIntentSerial, origin: playOrigin);
    _completionFallbackTimer?.cancel();
    isPreparing = true;
    _isChangingSource = true;
    return ++_playRequestSerial;
  }

  void _finishSourceChange(int requestSerial) {
    if (requestSerial != _playRequestSerial) return;
    _pendingSelectionValid = null;
    _pendingSourcePlay = null;
    _activeSystemMediaIntent = null;
    _isChangingSource = false;
    _pendingLoadPosition = null;
    // 换源失败只结束音源请求。仍选中这首歌时，音质重载可以提交暂存歌词。
    unawaited(_session.setSwitchMuted(false));
    if (isPreparing) {
      isPreparing = false;
      notifyListeners();
    }
    _maybeHandleNativeCompletion();
  }

  /// 单轮音源切换的硬上限。
  ///
  /// [MusicAudioHandler.loadSong] 自己已有超时（网络音源 30s、本地 10s，
  /// 超时后重置并重试一次），这里是第二道闸：串行链上还有暂停/静音/起播
  /// 确认等其它 await，任何一处意外挂起都会让整条链停摆。上限必须明显大于
  /// 「加载超时 + 重置 + 重试」的最坏耗时，否则会抢在下层超时之前误判。
  /// 这个 bug 的表现就是「一直加载、重启才好」，因此不能只靠下层自律。
  static const Duration defaultSourceChangeCeiling = Duration(seconds: 90);

  /// 实际生效的上限，测试可注入更短的值。
  late final Duration _sourceChangeCeiling =
      sourceChangeCeilingOverride ?? defaultSourceChangeCeiling;

  Future<void> _serializeSourceChange(Future<void> Function() operation) async {
    final previous = _sourceChangeTail;
    final turnCompleted = Completer<void>();
    _sourceChangeTail = turnCompleted.future;
    // 本轮开始执行时的代数：重置完成后若代数已变，说明已有新一轮切歌开始，
    // 不得再动播放器状态（否则会把新一轮的成功状态清掉）。
    //
    // 必须在 await previous **之后**自增：排在后面的轮次已经创建了 future，
    // 但还没拿到执行权。若在进入时就自增，排队中的下一轮会让本轮的重置
    // 永远判定为过期，重置就彻底不会发生了。
    int? generationAtStart;
    try {
      await previous;
      generationAtStart = ++_sourceChangeGeneration;
      await operation().timeout(_sourceChangeCeiling);
    } on TimeoutException catch (_) {
      // 链条必须放行：否则后续每一次切歌都只会排在这一轮后面，永远轮不到。
      debugPrint(
        '[KA Music][playback] source change exceeded '
        '${_sourceChangeCeiling.inSeconds}s ceiling, releasing queue',
      );
      // 必须等重置完成再放行队列：unawaited 的话下一轮切歌会与这里的重置
      // 交错，旧重置随后完成时还会把 _sourceSong 清空，覆盖新一轮的成功状态。
      await _resetWedgedAudioPlatform(expectedGeneration: generationAtStart);
      rethrow;
    } finally {
      turnCompleted.complete();
    }
  }

  /// 音源切换的代数：每进入一轮串行操作自增。
  ///
  /// 用于判断「超时后的重置」是否还应该生效 —— 如果期间已经开始了新一轮
  /// 切歌，旧重置必须放弃，否则会覆盖新请求的状态。
  int _sourceChangeGeneration = 0;

  bool _isResettingPlatform = false;

  /// 重建卡死的原生播放器。
  ///
  /// 只在音源切换超时后调用：此时原生播放器多半停在 WinRT 的 `Opening` 状态，
  /// 不重建的话后续请求会继续卡在同一个死状态上。
  ///
  /// [expectedGeneration] 是发起重置时的代数。恢复动作本身有超时上限，
  /// 期间若新一轮切歌已经开始（代数已变），本次重置直接放弃，不触碰播放器。
  Future<void> _resetWedgedAudioPlatform({int? expectedGeneration}) async {
    if (_isResettingPlatform) return;
    _isResettingPlatform = true;
    try {
      // 判定「本次重置是否已过期」：代数变了说明期间已开启新一轮切歌。
      bool isStale() =>
          expectedGeneration != null &&
          _sourceChangeGeneration != expectedGeneration;

      if (isStale()) {
        debugPrint(
          '[KA Music][playback] skip stale reset '
          '(generation $expectedGeneration -> $_sourceChangeGeneration)',
        );
        return;
      }
      // handler 侧在 stop() 完成后还会再判一次：重置期间新一轮可能已经
      // 加载成功，此时不得清空 _sourceSong。
      final reset = await _audioHandler.resetAudioPlatform(isStale: isStale);
      debugPrint('[KA Music][playback] native player reset ok=$reset');
    } finally {
      _isResettingPlatform = false;
    }
  }

  // 换来源可能复用同一首歌，过期加载也可能实际换过音源。只有当前来源
  // 已成功发布且引擎仍加载这一项时，才可跳过重试直接播放。
  // 同一对象重新点播也可能加载失败。这里核对音源接受的会话，
  // 不依赖歌词请求是否完成，空歌词和离线失败均不阻止播放。
  bool _selectionLoaded(QueueStep step) =>
      !_awaitingSourceLoad &&
      (_lyricSessionSerial == 0 ||
          _loadedLyricSessionSerial == _lyricSessionSerial) &&
      identical(step.song, _audioHandler.loadedSong) &&
      identical(step.song, systemMediaSong);

  /// 加载音源；遇到原生播放器卡死时重建播放器并重试一次。
  ///
  /// 用户看到的应当是「重新加载了一下就好了」，而不是「必须重启软件」。
  Future<void> _loadSongIntoHandler({
    required Song song,
    required String url,
    required int requestSerial,
    Duration? targetPosition,
  }) async {
    final saved = targetPosition ?? _resumePosition;
    if (saved != null && saved > Duration.zero) {
      _pendingLoadPosition ??= saved;
    }
    Future<void> load() => _audioHandler.loadSong(
      song: song,
      url: url,
      queueOnLoaded: () {
        // 在引擎返回后、系统发布前读取。加载期间的编辑和来源补全均已生效。
        if (!_currentSourceRequest(requestSerial)) return null;
        final media = _order.mediaQueue(_order.selected);
        _awaitingSourceLoad = false;
        _loadedRequestSerial = requestSerial;
        // Android 可以乱序处理接连两份媒体项。已备好的当前句随首份发布，
        // 队列仍只用歌名。定位期间用户的最新选择优先于保存位置。
        LyricLine? lyric;
        if (bluetoothLyricsEnabled) {
          final lines = _stagedLyricsFor(song, _lyricSessionSerial) ?? lyrics;
          if (lines.isNotEmpty) {
            final at = _clampPosition(_pendingLoadPosition ?? Duration.zero);
            final time = at - Duration(milliseconds: lyricOffsetMs);
            lyric = lines[lyricIndexAt(lines, time)];
          }
        }
        return (songs: media.songs, index: media.index, lyric: lyric);
      },
    );

    try {
      await load();
    } on SourceSwapTimeoutException {
      debugPrint(
        '[KA Music][playback] source swap timed out for ${song.hash.isEmpty ? song.id : song.hash}, '
        'rebuilding native player and retrying',
      );
      // 即使已有更新请求排队，也必须先重置卡死的原生播放器再让出串行链，
      // 避免后续切歌继承卡死状态再白等一整个超时周期；重置完成后再跳过旧曲重试。
      if (!await _audioHandler.resetAudioPlatform()) rethrow;
      if (requestSerial != _playRequestSerial) return;
      await load();
    }
  }

  Future<void>? _prepareSelectedPlay(PlayOrigin origin) {
    if (isRecognitionActive) return Future<void>.value();
    final step = _order.selected;
    if (step == null || _selectionLoaded(step)) return null;
    if (!_isChangingSource) {
      return _playStep(step, origin, retrySelection: true);
    }
    // 复用当前取链。保留最新命令的来源，装入时仍按该来源检查焦点和路由。
    _pendingSourcePlay = (serial: _playbackIntentSerial, origin: origin);
    return Future<void>.value();
  }

  Future<void> _startPendingPlayback(int requestSerial) async {
    final play = _pendingSourcePlay;
    if (play == null) return;
    await _startPlayback(
      expectedIntent: play.serial,
      expectedRequest: requestSerial,
      origin: play.origin,
    );
  }

  Future<void> _startPlayback({
    required int expectedIntent,
    int? expectedRequest,
    PlayOrigin origin = PlayOrigin.automatic,
  }) async {
    await _audioSessionReady;
    // A disconnect may arrive while a song URL or source is still loading.
    // Only a later explicit play request may release this block.
    if ((expectedRequest != null && expectedRequest != _playRequestSerial) ||
        !_selectionValid() ||
        expectedIntent != _playbackIntentSerial) {
      return;
    }
    if (isRecognitionActive) return;
    // 唯一播放闸门（I5）：三路状态（焦点/暂停原因/路由）在这里汇成
    // 一次决策。defer 时静默等待路由/焦点事件再次触发；deny 时丢弃
    // 并写日志供定位（不再出现「点了没反应」的无声卡死——B1）。
    final selected = _order.selected;
    if (selected != null && !_selectionLoaded(selected)) return;
    final decision = _guard.decide(
      origin,
      _currentRouteSnapshot(),
      activeSession: _isSystemMediaSessionActive(origin),
    );
    if (decision != PlayDecision.allow) {
      debugPrint(
        '[KA Music][gate] ${origin.name} -> ${decision.name} '
        'route=${_currentRouteSnapshot().short} guard=$_guard',
      );
      return;
    }
    // 不再播放器自己起播：统一走 handler 的闸门出口（内部路径，
    // 用户意图已在公开入口处理，不重复触发 transport 回调）。
    final recoveringFocus =
        origin == PlayOrigin.userTap &&
        _guard.focus == InterruptionPhase.permanent;
    final resumeSerial = _autoResumeSerial;
    final started = await _audioHandler.playInternal(origin);
    if ((expectedRequest != null &&
            expectedRequest != _playRequestSerial &&
            expectedRequest != _loadedRequestSerial) ||
        !_selectionValid() ||
        expectedIntent != _playbackIntentSerial) {
      return;
    }
    // 真正起播成功 ⇒ 闸门已确认安全上下文（路由/焦点）：断连归因随之
    // 解除，持久化标记一并清除。此前 automatic 恢复成功后仍保留标记，
    // 导致下次重启继续被判为「断连暂停」而禁止自动播放。
    if (started && audioPlayer.playing) {
      // 起播确认：自然播完/打断这两类「上一次为何停下」的归因到此过期。
      // 保留它们会让被动暂停兜底与打断恢复资格在会话内永久失效。
      // 永久失焦后平台可能不回调 gain。只在本次手动播放成功、
      // 且等待期间没有新的中断时解除对自动切歌的限制。
      if (recoveringFocus &&
          resumeSerial == _autoResumeSerial &&
          _guard.focus == InterruptionPhase.permanent) {
        _guard.clearFocus();
      }
      _confirmPlaybackStarted(
        systemMedia:
            origin == PlayOrigin.systemMedia ||
            origin == PlayOrigin.externalLink,
      );
    }
    // 每次（重新）起播都刷新一次当前歌词元数据。车机重新连接、
    // 应用重启恢复播放时，旧的 MediaSession/广播状态可能已失效。
    _announceBluetoothLyrics();
  }

  void _confirmPlaybackStarted({bool systemMedia = false}) {
    // 锁屏或耳机键通过系统会话直接起播，不会经过应用内的手动点歌入口。
    // 起播已确认，旧的用户暂停不能继续阻止下次来电恢复和自然切歌。
    if (systemMedia && _guard.lastPause == PauseCause.user) {
      _guard.recordUserPlay();
    }
    final pending = pendingSongs;
    final loaded = _audioHandler.loadedSong;
    final selected = _order.selected;
    if (loaded != null && identical(loaded, currentSong)) {
      // 恢复时导航游标可能已经指向当前步骤，记账与游标是否移动无关。
      if (!_playRecorded && selected != null && _selectionLoaded(selected)) {
        _playRecorded = true;
        unawaited(_historyService.record(loaded).catchError((_) {}));
        unawaited(_statsService.recordPlay(loaded).catchError((_) {}));
      }
      if (_order.confirm(loaded)) {
        _saveQueueState();
        if (!identical(pending, pendingSongs)) notifyListeners();
      }
    }
    _interruptedIntent = null;
    _guard.markPlaybackStarted();
    if (_guard.lastPause == PauseCause.disconnect) {
      _guard.resolveDisconnectHold();
    }
    _persistDisconnectPause(false);
    // 系统媒体键稳定确认窗口（50ms / iOS 500ms）内曲目可能已到达 completed：
    // 彼时旧的用户暂停尚未解除导致完结事件被闸门跳过。暂停状态清除后在此
    // 补检一次；已消费或陈旧的 completed 会被 _completionConsumed 拦截。
    if (audioPlayer.playing &&
        audioPlayer.processingState == ProcessingState.completed) {
      _maybeHandleNativeCompletion();
    }
  }

  /// 系统媒体会话（锁屏/通知栏/耳机键）触发 play 时的前置接管。
  ///
  /// 返回 null 表示当前已加载好可继续播放的音源，由 [MusicAudioHandler]
  /// 直接恢复引擎播放；返回 Future 表示由控制器接管（重取源、推进未消费的
  /// 曲终状态或从曲首重新起播），避免在 `ProcessingState.completed` 下
  /// 裸调 `audioPlayer.play()` 导致无声卡在曲尾。
  Future<void>? _prepareSystemPlay() {
    final preparation = _prepareSelectedPlay(PlayOrigin.systemMedia);
    if (preparation != null) return preparation;
    if (audioPlayer.processingState == ProcessingState.completed) {
      if (_isChangingSource) return Future<void>.value();
      return _resumeCompletedFromSystemMedia();
    }
    return null;
  }

  Future<void> _resumeCompletedFromSystemMedia() async {
    if (!await _allowExternal(PlayOrigin.systemMedia)) return;
    if (_isChangingSource ||
        audioPlayer.processingState != ProcessingState.completed) {
      return;
    }

    final requestSerial = _playRequestSerial;
    final hasUnconsumedCompletion =
        !_completionConsumed &&
        _handlingCompletionRequest != requestSerial &&
        _completedPlayRequest != requestSerial &&
        currentSong != null &&
        identical(_audioHandler.loadedSong, currentSong);
    final singleLoop =
        !_order.hasPriority &&
        !_isPersonalFmActive &&
        playbackMode == PlaybackMode.singleLoop;
    if (hasUnconsumedCompletion && !singleLoop) {
      final nextStep = _order.next(shuffle: _shuffle, fm: _isPersonalFmActive);
      if (nextStep != null) {
        _completionConsumed = true;
        _completedPlayRequest = requestSerial;
        await _playStep(nextStep, PlayOrigin.systemMedia);
        if (_playRequestSerial == requestSerial &&
            audioPlayer.processingState == ProcessingState.completed) {
          _completionConsumed = false;
          _completedPlayRequest = null;
        }
        return;
      }
      if (_isPersonalFmActive) {
        _completionConsumed = true;
        _completedPlayRequest = requestSerial;
        await _loadNextPersonalFmBatch(PlayOrigin.systemMedia);
        if (_playRequestSerial == requestSerial &&
            audioPlayer.processingState == ProcessingState.completed) {
          _completionConsumed = false;
          _completedPlayRequest = null;
        }
        return;
      }
    }

    // 已消费完结（例如睡眠定时播完当曲停止）、单曲循环或无下一首可切：
    // 与 App 内 togglePlay 一致，先回到曲首并复位完结状态，再按 systemMedia 起播。
    final intentSerial = _playbackIntentSerial;
    _completionConsumed = true;
    await _engineSeek(Duration.zero);
    if (requestSerial != _playRequestSerial ||
        intentSerial != _playbackIntentSerial) {
      return;
    }
    _completedPlayRequest = null;
    await _startPlayback(
      expectedIntent: intentSerial,
      expectedRequest: requestSerial,
      origin: PlayOrigin.systemMedia,
    );
    if (requestSerial == _playRequestSerial &&
        audioPlayer.processingState != ProcessingState.completed) {
      _completionConsumed = false;
    }
  }

  /// 点击只撤销旧选曲和预检。拿到可播曲目后才由 playSong 接管当前播放。
  /// 取消时返回 null。电台页只等取歌，车机首页还要等起播流程结束。
  Future<({List<Song> songs, Future<void> playback})?> playFmStation(
    FmStation station, {
    required bool Function() isMounted,
    bool Function()? isStillValid,
  }) async {
    final selection = ++_explicitSelectionSerial;
    final intentSerial = _playbackIntentSerial;
    final accountId = _api.userId.value;
    bool accountValid() =>
        isStillValid == null ||
        (accountId == _api.userId.value && isStillValid());
    bool valid() =>
        isMounted() &&
        accountValid() &&
        selection == _explicitSelectionSerial &&
        intentSerial == _playbackIntentSerial;
    final List<Song> songs;
    try {
      songs = await _api.fmSongs(station);
    } catch (_) {
      if (!valid()) return null;
      rethrow;
    }
    if (!valid()) return null;

    final queue = songs.isEmpty ? station.previewSongs : songs;
    if (queue.isEmpty) return (songs: queue, playback: Future<void>.value());
    // 取歌时已经登记选曲。现在接管播放，后续取链仍须核对首页账号。
    _handleManualPlay();
    final playback = playSong(
      queue.first,
      queue: queue,
      userInitiated: false,
      playOrigin: PlayOrigin.userTap,
      isStillValid: isStillValid == null ? null : accountValid,
    );
    return (songs: queue, playback: playback);
  }

  /// 启动固定为“红心 Radio + 根据口味”的私人 FM 会话。
  Future<bool> startPersonalFm({
    List<Song>? initialSongs,
    void Function(String)? onError,
  }) async {
    if (_isLoadingPersonalFm) {
      return false;
    }
    final selection = ++_explicitSelectionSerial;
    _handleManualPlay();
    _cancelNextPrebuffer();
    final intentSerial = _playbackIntentSerial;

    _isLoadingPersonalFm = true;
    final requestSerial = ++_personalFmRequestSerial;
    final accountId = _api.userId.value;
    bool valid() =>
        selection == _explicitSelectionSerial &&
        intentSerial == _playbackIntentSerial &&
        requestSerial == _personalFmRequestSerial &&
        _api.userId.value == accountId;
    errorMessage = null;
    notifyListeners();
    try {
      final songs = initialSongs?.isNotEmpty == true
          ? List<Song>.of(initialSongs!)
          : await _api.personalFm();
      if (!valid()) {
        return false;
      }
      if (songs.isEmpty) {
        errorMessage = '暂时没有新的私人 FM 推荐';
        return false;
      }

      _personalFmMode = _PersonalFmMode.active;
      await playSong(
        songs.first,
        queue: songs,
        preservePersonalFmSession: true,
        userInitiated: false,
        playOrigin: PlayOrigin.userTap,
        isStillValid: valid,
      );
      return valid() && errorMessage == null;
    } catch (error) {
      if (valid()) errorMessage = error.toString();
      return false;
    } finally {
      final message = errorMessage;
      if (valid() && message != null) onError?.call(message);
      if (requestSerial == _personalFmRequestSerial) {
        _isLoadingPersonalFm = false;
        notifyListeners();
      }
    }
  }

  /// 保留原始地址，让 [Artwork.provider] 按播放页的解码尺寸生成缓存键。
  void _precacheCover(Song song) {
    final coverUrl = song.coverUrl;
    if (coverUrl != null && coverUrl.isNotEmpty) {
      _resolveCoverProvider(coverUrl);
      return;
    }
    unawaited(CoverService.instance.resolve(song).then(_resolveCoverProvider));
  }

  void _resolveCoverProvider(String? url) {
    if (url == null || url.isEmpty || url.startsWith('content://')) return;
    Artwork.provider(url, 1024, 1024).resolve(ImageConfiguration.empty);
    if (!CoverService.isNeteaseImage(url)) return;

    // 与播放页 _coverPreviewPixels 一致，预览和背景共用一张原图。
    final blur =
        ThemeController.maybeInstance?.playerBackgroundBlur ??
        ThemeController.defaultPlayerBackgroundBlur;
    final pixels = blur > 0 ? 360 : 720;
    Artwork.provider(url, pixels, pixels).resolve(ImageConfiguration.empty);
  }

  /// 结合当前网络与输出路由，算出本次实际请求的档位。
  ///
  /// 自适应降档关闭、或用户本来就没选无损时直接返回原档位，
  /// 不查网络也不看路由，避免无谓的系统调用。
  Future<QualityDecision> _decideQuality(AudioQuality requested) async {
    if (!isAudioSessionControlsSupported ||
        !_hasQualityLimit ||
        requested != AudioQuality.lossless) {
      return QualityDecision(requested: requested, effective: requested);
    }
    final network = adaptiveQualityEnabled
        ? await _networkProbe.current()
        : QualityNetworkKind.unknown;
    final decision = decideQuality(
      requested: requested,
      network: network,
      bluetoothOutput: _session.currentRoute.hasBluetoothOutput,
      adaptiveEnabled: _hasQualityLimit,
      allowLosslessOnBluetooth: allowLosslessOnBluetooth,
    );
    if (decision.downgraded) {
      // 本地埋点：只累加计数，不上传。
      unawaited(
        _statsService
            .recordQualityOutcome(adaptiveDowngrades: 1)
            .catchError((_) {}),
      );
    }
    return decision;
  }

  /// 预取下一首的播放地址（P2）。
  ///
  /// 只做地址解析，不下载音频、不改任何播放状态：解析结果放进
  /// [UrlWarmCache]，下一次切到该曲时直接命中，省一次网络往返。
  /// 失败静默忽略——预取永远不能影响主播放流程。
  void _scheduleNextPrefetch(AudioQuality quality) {
    final next = _nextSongForPrefetch();
    if (next == null) return;
    final key = next.hash.isNotEmpty ? next.hash : next.id;
    if (key.isEmpty || !_prefetching.add(key)) return;
    unawaited(
      _statsService
          .recordQualityOutcome(prefetchAttempts: 1)
          .catchError((_) {}),
    );
    unawaited(() async {
      try {
        // 下一首本地已有下载/缓存时不需要预热地址。
        final local = await downloadController?.localPathFor(next, quality);
        if (local != null ||
            _disposed ||
            _nextSongForPrefetch()?.matchesPlaybackTrack(next) != true) {
          return;
        }
        final PlayUrl url;
        if (next.source == SongSource.netease) {
          url = await _resolveNeteasePlayUrl(next, quality);
        } else if (next.source == SongSource.kugou && !next.isCloudDrive) {
          url = await _api.songUrl(next, quality: quality);
        } else {
          return;
        }
        if (url.url.isEmpty ||
            (quality == AudioQuality.lossless && url.isLosslessSubstitute)) {
          return;
        }
        _warmCache.store(key, quality, url);
        debugPrint(
          '[KA Music][prefetch] warm ${next.title} (${quality.badge})',
        );
      } catch (error) {
        debugPrint('[KA Music][prefetch] skip ${next.title}: $error');
      } finally {
        _prefetching.remove(key);
        if (!_disposed && isPlaying) {
          _maybeTriggerNextPrebuffer(position);
        }
      }
    }());
  }

  /// 仅在列表循环预取。复用切歌的预选步骤，历史前进、待播和来源顺序一致。
  /// 这里不调用 select / confirm，不改变当前曲或消费待播。
  Song? _nextSongForPrefetch() {
    if (playbackMode != PlaybackMode.playlistLoop ||
        _isPersonalFmActive ||
        _sleepFinishCurrentSong) {
      return null;
    }
    final next = _order.next(shuffle: false, fm: false)?.song;
    if (next == null ||
        next.source == SongSource.local ||
        next.isCloudDrive ||
        currentSong?.matchesPlaybackTrack(next) == true) {
      return null;
    }
    return next;
  }

  void _armNextPrefetch(Song song, AudioQuality quality) {
    final total = _effectiveTrackDuration(song);
    if (total <= _immediatePrefetchDurationLimit) {
      _deferredPrefetchQuality = null;
      _deferredPrefetchForKey = null;
      _scheduleNextPrefetch(quality);
      return;
    }
    _deferredPrefetchQuality = quality;
    _deferredPrefetchForKey = trackKey(song);
  }

  void _maybeTriggerDeferredPrefetch(Duration currentPos) {
    final quality = _deferredPrefetchQuality;
    final key = _deferredPrefetchForKey;
    final song = currentSong;
    if (quality == null || key == null || song == null) return;
    if (trackKey(song) != key) {
      _deferredPrefetchQuality = null;
      _deferredPrefetchForKey = null;
      return;
    }
    final total = _effectiveTrackDuration(song);
    if (total <= Duration.zero ||
        total - currentPos <= _deferredPrefetchLeadTime) {
      _deferredPrefetchQuality = null;
      _deferredPrefetchForKey = null;
      _scheduleNextPrefetch(quality);
    }
  }

  /// 只读音质与网络规划（用于下一首预缓冲，不提前写入自适应降档统计）。
  Future<({AudioQuality planned, QualityNetworkKind network})>
  _planQualityAndNetworkWithoutStats(AudioQuality requested) async {
    QualityNetworkKind network = QualityNetworkKind.unknown;
    try {
      network = await _networkProbe.current();
    } catch (_) {
      network = QualityNetworkKind.unknown;
    }
    if (!isAudioSessionControlsSupported ||
        !_hasQualityLimit ||
        requested != AudioQuality.lossless) {
      return (planned: requested, network: network);
    }
    final decision = decideQuality(
      requested: requested,
      network: adaptiveQualityEnabled ? network : QualityNetworkKind.unknown,
      bluetoothOutput: _session.currentRoute.hasBluetoothOutput,
      adaptiveEnabled: _hasQualityLimit,
      allowLosslessOnBluetooth: allowLosslessOnBluetooth,
    );
    return (planned: decision.effective, network: network);
  }

  Duration? _safeBufferedPosition() {
    try {
      return audioPlayer.bufferedPosition;
    } catch (_) {
      return null;
    }
  }

  bool _isCurrentTrackBufferHealthy(Duration currentPos, Duration total) {
    if (!_isCurrentTrackNetworkStream) return true;
    final buffered = _safeBufferedPosition();
    if (buffered == null) return true;
    if (buffered >= total - const Duration(seconds: 1)) return true;
    return buffered - currentPos >= _minCurrentBufferAhead;
  }

  bool _willSleepStopAfterCurrentSong(Duration remainingSong) {
    if (_sleepFinishCurrentSong) return true;
    if (!_sleepFinishCurrentSongOption) return false;
    final end = _sleepTimerEnd;
    if (end == null) return false;
    return end.difference(clock.now()) <= remainingSong;
  }

  void _invalidatePrebufferPlan() {
    _prebufferPlanSerial++;
    _prebufferPreparingKey = null;
    _prebufferAttemptedKey = null;
  }

  void _cancelNextPrebuffer() {
    _invalidatePrebufferPlan();
    _prebuffer.cancelPrepared();
  }

  void _reconcileNextPrebuffer() {
    final next = _nextSongForPrefetch();
    if (next == null) {
      _cancelNextPrebuffer();
      return;
    }
    final nextKey = next.hash.isNotEmpty ? next.hash : next.id;
    if (!_prebuffer.matchesPreparedTrack(nextKey)) {
      _cancelNextPrebuffer();
    } else {
      _prebufferAttemptedKey = null;
      _prebufferPreparingKey = null;
    }
  }

  /// 在列表循环尾声（剩余约 14 秒且当前曲缓冲健康时）触发下一首首段预缓冲。
  ///
  /// 复用既有 positionStream，不引入额外定时器或轮询；绝不修改队列、
  /// 待播队列、播放历史、统计或系统媒体信息。
  void _maybeTriggerNextPrebuffer(Duration currentPos) {
    if (!_prebuffer.isSupported || _disposed) return;
    final song = currentSong;
    if (song == null ||
        !isPlaying ||
        isPreparing ||
        _isChangingSource ||
        _isSeeking ||
        _isScrubbing ||
        isBuffering) {
      return;
    }
    if (audioPlayer.processingState != ProcessingState.ready) return;

    final total = _effectiveTrackDuration(song);
    if (total <= Duration.zero) return;
    final remaining = total - currentPos;

    // 拖回较早区间（> 25s）时主动释放旧预缓冲，避免长时占用内存。
    if (remaining > _prebufferCancelThreshold) {
      if (_prebuffer.hasPrepared || _prebufferPreparingKey != null) {
        _cancelNextPrebuffer();
      }
      return;
    }

    if (remaining > _prebufferTriggerLeadTime || remaining <= Duration.zero) {
      return;
    }
    if (_willSleepStopAfterCurrentSong(remaining)) {
      if (_prebuffer.hasPrepared || _prebufferPreparingKey != null) {
        _cancelNextPrebuffer();
      }
      return;
    }

    final next = _nextSongForPrefetch();
    if (next == null) {
      if (_prebuffer.hasPrepared || _prebufferPreparingKey != null) {
        _cancelNextPrebuffer();
      }
      return;
    }
    if (!_isCurrentTrackBufferHealthy(currentPos, total)) {
      if (_prebuffer.isPreparing) {
        _cancelNextPrebuffer();
      }
      return;
    }

    final nextKey = next.hash.isNotEmpty ? next.hash : next.id;
    if (nextKey.isEmpty) return;

    final attemptKey =
        '${trackKey(song)}->$nextKey|${audioQuality.apiValue}|'
        '${smartQualityEnabled ? 1 : 0}|${adaptiveQualityEnabled ? 1 : 0}|'
        '${allowLosslessOnBluetooth ? 1 : 0}|'
        '${_session.currentRoute.hasBluetoothOutput ? 1 : 0}|$_queueStateVersion';

    if (_prebufferAttemptedKey == attemptKey ||
        _prebufferPreparingKey == attemptKey) {
      return;
    }

    final serial = ++_prebufferPlanSerial;
    _prebufferPreparingKey = attemptKey;
    unawaited(
      _prepareNextPrebuffer(
        serial: serial,
        sourceSong: song,
        next: next,
        nextKey: nextKey,
        attemptKey: attemptKey,
      ),
    );
  }

  Future<void> _prepareNextPrebuffer({
    required int serial,
    required Song sourceSong,
    required Song next,
    required String nextKey,
    required String attemptKey,
  }) async {
    bool isStillValid() =>
        !_disposed &&
        serial == _prebufferPlanSerial &&
        isPlaying &&
        !isPreparing &&
        !_isChangingSource &&
        !isBuffering &&
        !_isSeeking &&
        !_isScrubbing &&
        identical(currentSong, sourceSong) &&
        _nextSongForPrefetch()?.matchesPlaybackTrack(next) == true;

    try {
      final requestedQuality = audioQuality;
      final smartEnabled = smartQualityEnabled;
      final (:planned, :network) = await _planQualityAndNetworkWithoutStats(
        requestedQuality,
      );
      if (!isStillValid() || network == QualityNetworkKind.none) return;

      // 本地下载或完整播放缓存已存在时直接跳过网络预缓冲。
      var local = await downloadController?.localPathFor(
        next,
        requestedQuality,
      );
      if (!isStillValid()) return;
      if (local == null && planned != requestedQuality) {
        local = await downloadController?.localPathFor(next, planned);
        if (!isStillValid()) return;
      }
      if (local != null) {
        _prebufferAttemptedKey = attemptKey;
        return;
      }

      var warmEntry = _warmCache.peekEntry(nextKey, planned);

      if (warmEntry == null) {
        // 原有地址预取正在途：不重复解析，等待下一拍 position 事件自然复用。
        if (_prefetching.contains(nextKey)) return;
        if (!_prefetching.add(nextKey)) return;
        try {
          final PlayUrl resolvedUrl;
          if (next.source == SongSource.netease) {
            resolvedUrl = await _resolveNeteasePlayUrl(next, planned);
          } else if (next.source == SongSource.kugou && !next.isCloudDrive) {
            resolvedUrl = await _api.songUrl(next, quality: planned);
          } else {
            return;
          }
          if (resolvedUrl.url.isEmpty ||
              (planned == AudioQuality.lossless &&
                  resolvedUrl.isLosslessSubstitute)) {
            if (isStillValid()) _prebufferAttemptedKey = attemptKey;
            return;
          }
          final now = DateTime.now();
          _warmCache.store(nextKey, planned, resolvedUrl, now: now);
          warmEntry = (url: resolvedUrl, at: now);
        } catch (error) {
          debugPrint(
            '[KA Music][prebuffer] resolve skip ${next.title}: $error',
          );
          _prebufferAttemptedKey = attemptKey;
          return;
        } finally {
          _prefetching.remove(nextKey);
        }
      }

      if (!isStillValid()) return;

      final target = NextTrackPrebufferTarget(
        trackKey: nextKey,
        requestedQuality: requestedQuality,
        plannedQuality: planned,
        effectiveQuality: planned,
        smartQualityEnabled: smartEnabled,
        playUrl: warmEntry.url,
        expiresAt: warmEntry.at.add(_warmCache.ttl),
      );
      _prebufferAttemptedKey = attemptKey;
      _prebuffer.start(
        target,
        network: network,
        onUrlInvalidated: (invalid) {
          _warmCache.remove(invalid.trackKey, invalid.plannedQuality);
          if (invalid.effectiveQuality != invalid.plannedQuality) {
            _warmCache.remove(invalid.trackKey, invalid.effectiveQuality);
          }
        },
      );
    } finally {
      if (_prebufferPreparingKey == attemptKey) {
        _prebufferPreparingKey = null;
      }
    }
  }

  Future<(PlayUrl, AudioQuality)> _resolvePlayUrl(
    Song song,
    int requestSerial, {
    AudioQuality? plannedQuality,
  }) async {
    // 自适应降档：移动网络/蓝牙下把无损降到 320K（只降不升）。
    final planned =
        plannedQuality ?? (await _decideQuality(audioQuality)).effective;
    if (requestSerial != _playRequestSerial) {
      return (PlayUrl(url: '', hash: song.hash), planned);
    }
    if (song.isCloudDrive) {
      return (await _api.cloudSongUrl(song), planned);
    }
    final songKey = song.hash.isNotEmpty ? song.hash : song.id;
    // 预取命中：直接复用预热地址，省掉一次解析往返。
    final warm = _warmCache.take(songKey, planned);
    if (warm != null) {
      debugPrint('[KA Music][prefetch] hit ${song.title} (${planned.badge})');
      unawaited(
        _statsService.recordQualityOutcome(prefetchHits: 1).catchError((_) {}),
      );
      return (warm, planned);
    }
    if (song.source == SongSource.netease) {
      return (await _resolveNeteasePlayUrl(song, planned), planned);
    }

    return _api.resolveKugou(
      song,
      planned,
      allowFallback: smartQualityEnabled,
      hashOnly: _isPersonalFmActive && _order.selected?.temporary != true,
      cancelled: () => requestSerial != _playRequestSerial,
    );
  }

  /// 网易云播放地址：统一走 wyy `/song/url`，失败按分类给出准确提示。
  ///
  /// 播放、切音质重载共用这一出口，避免某条路径继续使用旧 163 外链
  /// （旧外链对非免费曲只有 404/试听）。
  Future<PlayUrl> _resolveNeteasePlayUrl(
    Song song,
    AudioQuality quality,
  ) async {
    final result = await _api.neteaseSongUrlDetailed(song, quality: quality);
    final playUrl = result.playUrl;
    if (playUrl == null || playUrl.url.isEmpty) {
      throw Exception(result.userMessage);
    }
    return playUrl;
  }

  @override
  Future<bool> addToQueue(Song song) async => await playNextSongs([song]) > 0;

  /// 按顺序加入待播区，保留已排入的歌曲和位置。空队列首曲只选中，不起播。
  Future<int> playNextSongs(List<Song> songs) =>
      _enqueueSongs(songs, playNext: true);

  bool get canAppendToQueue => !_isPersonalFmActive;

  /// 追加到来源尾部，空队列选中首曲但不播放。私人 FM 不允许编辑推荐来源。
  Future<int> appendToQueue(List<Song> songs) =>
      _enqueueSongs(songs, playNext: false);

  Future<int> appendSongToQueue(Song song) => appendToQueue([song]);

  Future<int> _enqueueSongs(List<Song> songs, {required bool playNext}) async {
    if (songs.isEmpty || (!playNext && !canAppendToQueue)) return 0;
    final wasEmpty = currentSong == null;
    if (wasEmpty) {
      final song = songs.first;
      _leaveFm();
      _replaceSource([song], null);
      _order.select(_order.normal(song));
      currentSong = song;
      _resumePosition = null;
      position = positionNotifier.value = Duration.zero;
    }
    final added = playNext
        ? _order.appendPending(songs, current: currentSong!)
        : _order.appendSource(songs, shuffle: _shuffle);
    if (!wasEmpty && added == 0) return 0;
    if (!playNext && !wasEmpty) {
      // 手动扩展后，原歌单的迟到补全不能覆盖新队尾。
      _queueRebuildSerial++;
      _queueOrigin = null;
    }
    await _publishQueue();
    if (wasEmpty) {
      unawaited(_syncDesktopLyricsVisibility());
    }
    return added + (wasEmpty ? 1 : 0);
  }

  Song? get systemMediaSong => _audioHandler.publishedSong;

  Future<void> _playMediaQueueAt(int index) async {
    QueueStep? publishedStep() {
      final published = _audioHandler.queue.value;
      final current = _order.mediaCurrent;
      if (index < 0 ||
          index >= published.length ||
          _awaitingSourceLoad ||
          current == null ||
          !identical(current.song, systemMediaSong)) {
        return null;
      }
      final step = _order.mediaStep(index);
      if (step == null) return null;
      final song = step.song;
      final id = song.hash.isEmpty ? song.id : song.hash;
      return published[index].id == id ? step : null;
    }

    final step = publishedStep();
    if (step == null) return;
    final song = step.song;
    final anchor = step.anchor;

    final selection = ++_explicitSelectionSerial;
    final attempt = ++_playAttemptSerial;
    final intent = _playbackIntentSerial;
    final edit = _queueEditSerial;
    final source = _order.source;
    bool superseded() =>
        selection != _explicitSelectionSerial ||
        attempt != _playAttemptSerial ||
        intent != _playbackIntentSerial ||
        edit != _queueEditSerial ||
        !identical(source, _order.source);
    final activeSession = _isPlaybackSessionActive;
    if (!await _allowExternal(
          PlayOrigin.systemMedia,
          activeSession: activeSession,
        ) ||
        superseded()) {
      return;
    }
    if (_requiresLocalFilePreflight(song)) {
      final check = await _checkLocalFile(
        song,
        queueOrigin: PlayOrigin.systemMedia,
      );
      if (check != _FileCheck.available) return;
    }
    // 旧曲装入或系统重发可能改变当前项和列表引用，只要点中的位置仍映射到同一步骤即可。
    if (superseded()) return;
    final target = publishedStep();
    if (target == null ||
        !identical(target.song, song) ||
        target.anchor != anchor ||
        target.temporary != step.temporary) {
      return;
    }
    if (activeSession) _activeSystemMediaIntent = intent;
    try {
      await _playStep(target, PlayOrigin.systemMedia, incrementAttempt: false);
    } finally {
      if (activeSession &&
          _activeSystemMediaIntent == intent &&
          !_isChangingSource) {
        _activeSystemMediaIntent = null;
      }
    }
  }

  Future<void> _publishQueue({bool edited = true}) async {
    if (edited) _queueEditSerial++;
    _reconcileNextPrebuffer();
    _saveQueueState();
    notifyListeners();
    if (_awaitingSourceLoad) return;
    // 空播放器首次添加仍可在未起播时展示。切歌失败不能把页面选曲发布给系统。
    final song =
        systemMediaSong ?? (_playRequestSerial == 0 ? currentSong : null);
    final current = _order.mediaCurrent ?? _order.selected;
    if (!identical(current?.song, song)) return;
    final media = _order.mediaQueue(current);
    if (media.index < 0 && currentSong != null) return;
    await _audioHandler.setSongQueue(
      queueSongs: media.songs,
      queueIndex: media.index,
      currentSong: song,
    );
  }

  Future<void> clearUpcoming() async {
    _retainCurrent();
    await _publishQueue();
  }

  void _retainCurrent() {
    final song = currentSong;
    final wasConfirmed = _order.selectedIsConfirmed;
    _leaveFm();
    _replaceSource([?song], null);
    if (song != null) {
      _order.select(_order.normal(song));
      if (wasConfirmed && identical(_audioHandler.loadedSong, song)) {
        _order.confirm(song);
      }
    }
  }

  Future<void> removeQueueAt(int index) async {
    if (index == currentIndex || index < 0 || index >= queue.length) return;
    final source = _order.source;
    final offset = !identical(queue, source) && index > currentIndex ? 1 : 0;
    _queueRebuildSerial++;
    _queueOrigin = null;
    _order.removeSourceAt(index - offset, shuffle: _shuffle);
    if (_order.source.isEmpty) {
      final pending = pendingSongs;
      _retainCurrent();
      _order.pending = pending;
    }
    await _publishQueue();
  }

  Future<void> removePendingAt(int index) async {
    if (index < 0 || index >= pendingSongs.length) return;
    _order.pending = List.of(pendingSongs)..removeAt(index);
    await _publishQueue();
  }

  Future<void> movePending(int from, int to) async {
    if (from == to ||
        from < 0 ||
        to < 0 ||
        from >= pendingSongs.length ||
        to >= pendingSongs.length) {
      return;
    }
    final items = List.of(pendingSongs);
    items.insert(to, items.removeAt(from));
    _order.pending = items;
    await _publishQueue();
  }

  Future<void> playQueueAt(int index) async {
    if (index < 0 || index >= queue.length) return;
    _handleManualPlay();
    final step = index == currentIndex ? _order.selected : _order.stepAt(index);
    if (step == null) return;
    await _playStep(step, PlayOrigin.userTap);
  }

  Future<void> playPendingAt(int index) async {
    if (index < 0 || index >= pendingSongs.length) return;
    _handleManualPlay();
    await _playStep(_order.request(pendingSongs[index]), PlayOrigin.userTap);
  }

  /// 点击时的来源仍然有效才接受后台补全，点播和历史不参与匹配。
  Future<bool> replaceQueueIfMatches({
    required List<Song> expectedQueue,
    required List<Song> newQueue,
  }) async {
    if (_disposed ||
        !identical(_order.source, expectedQueue) ||
        newQueue.isEmpty) {
      return false;
    }
    final anchor = _order.anchor;
    if (anchor < 0 || trackIndex(newQueue, expectedQueue[anchor]) < 0) {
      return false;
    }
    _order.replaceSource(List.of(newQueue), shuffle: _shuffle);
    await _publishQueue(edited: false);
    return true;
  }

  Future<void> setAudioQuality(
    AudioQuality quality, {
    bool reloadCurrent = false,
  }) async {
    if (reloadCurrent && isLocalPlaybackFile) return;
    final preferenceChanged = audioQuality != quality;
    final needsReload =
        reloadCurrent &&
        currentSong != null &&
        !(isPlayingDownload &&
            _matchingDownload(currentSong!, _activeDownloadPath) != null) &&
        (!MacosSystemService.isMacOS ||
            preferenceChanged ||
            _activePlaybackQuality != quality ||
            currentActualQualityLabel.isNotEmpty);
    if (!preferenceChanged && !needsReload) {
      return;
    }

    final requestSerial = _playRequestSerial;
    if (preferenceChanged || !MacosSystemService.isMacOS) {
      audioQuality = quality;
      if (preferenceChanged) {
        _cancelNextPrebuffer();
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_audioQualitySettingKey, quality.apiValue);
      notifyListeners();
    }

    if (needsReload &&
        audioQuality == quality &&
        _playRequestSerial == requestSerial) {
      await _reloadCurrentSongForQuality(quality);
    }
  }

  /// 开关音质智能切换（播放失败时自动降级重试）。
  Future<void> setSmartQualityEnabled(bool enabled) async {
    if (smartQualityEnabled == enabled) return;
    smartQualityEnabled = enabled;
    _cancelNextPrebuffer();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_smartQualitySettingKey, enabled);
    notifyListeners();
  }

  /// 开关自适应降档（移动网络/蓝牙下把无损降到 320K）。
  Future<void> setAdaptiveQualityEnabled(bool enabled) async {
    if (adaptiveQualityEnabled == enabled) return;
    adaptiveQualityEnabled = enabled;
    _cancelNextPrebuffer();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bluetoothLimitKey, !allowLosslessOnBluetooth);
    await prefs.setBool(_adaptiveQualitySettingKey, enabled);
    notifyListeners();
  }

  /// 蓝牙输出时是否仍按用户设置请求无损。
  Future<void> setAllowLosslessOnBluetooth(bool enabled) async {
    if (allowLosslessOnBluetooth == enabled) return;
    allowLosslessOnBluetooth = enabled;
    _cancelNextPrebuffer();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bluetoothLimitKey, !enabled);
    notifyListeners();
  }

  /// 开机自启播放开关当前是否已开启（从持久化存储读取）。
  ///
  /// 供启动流程判断是否需要预加载上次播放：开启时由首页自动播放逻辑
  /// 接管，避免两套加载流程竞争覆盖同一播放源。
  static Future<bool> isAutoPlayOnStartup() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_autoPlayOnStartupSettingKey) ?? false;
  }

  /// “恢复上次播放列表”开关当前是否已开启（从持久化存储读取）。
  static Future<bool> isResumeLastPlaylistOnStartup() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_resumeLastPlaylistOnStartupSettingKey) ?? false;
  }

  /// 开关开机自启播放（推荐歌单）。
  ///
  /// 与“恢复上次播放列表”互斥：开启时自动关闭另一项，两项只能启用其一。
  Future<void> setAutoPlayOnStartupEnabled(bool enabled) async {
    if (autoPlayOnStartupEnabled == enabled) return;
    autoPlayOnStartupEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoPlayOnStartupSettingKey, enabled);
    if (enabled && resumeLastPlaylistOnStartupEnabled) {
      resumeLastPlaylistOnStartupEnabled = false;
      await prefs.setBool(_resumeLastPlaylistOnStartupSettingKey, false);
    }
    notifyListeners();
  }

  /// 开关“打开应用时自动加载并播放上一次播放的列表”。
  ///
  /// 与“开机自启播放（推荐歌单）”互斥：开启时自动关闭另一项，保持只启用其一。
  Future<void> setResumeLastPlaylistOnStartupEnabled(bool enabled) async {
    if (resumeLastPlaylistOnStartupEnabled == enabled) return;
    resumeLastPlaylistOnStartupEnabled = enabled;
    if (enabled && autoPlayOnStartupEnabled) {
      autoPlayOnStartupEnabled = false;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_autoPlayOnStartupSettingKey, false);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_resumeLastPlaylistOnStartupSettingKey, enabled);
    notifyListeners();
  }

  /// 开关连接新音频设备自动播放功能。
  Future<void> setAutoPlayOnDeviceConnected(bool enabled) async {
    if (autoPlayOnDeviceConnected == enabled) return;
    autoPlayOnDeviceConnected = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoPlayOnDeviceConnectedSettingKey, enabled);
    notifyListeners();
  }

  /// 开关蓝牙/耳机断开时是否立即停止播放（防误外放）。
  Future<void> setAutoPauseOnDeviceDisconnect(bool enabled) async {
    if (autoPauseOnDeviceDisconnect == enabled) return;
    autoPauseOnDeviceDisconnect = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoPauseOnDeviceDisconnectSettingKey, enabled);
    notifyListeners();
  }

  /// 开关音量均衡功能；底层不支持或应用失败时回滚状态并返回 false。
  Future<bool> setVolumeNormalizationEnabled(bool enabled) async {
    if (volumeNormalizationEnabled == enabled) return true;
    volumeNormalizationEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_volumeNormalizationEnabledSettingKey, enabled);
    final applied = await _applyVolumeNormalization();
    if (enabled && !applied) {
      volumeNormalizationEnabled = false;
      await prefs.setBool(_volumeNormalizationEnabledSettingKey, false);
      notifyListeners();
      return false;
    }
    notifyListeners();
    return true;
  }

  /// 车载蓝牙歌词功能是否受支持（仅 Android）。
  bool get isBluetoothLyricsSupported =>
      BluetoothLyricsService.isSupportedPlatform;

  /// 开关向普通蓝牙车机同步歌词标题。
  Future<void> setBluetoothLyricsTitleSyncEnabled(bool enabled) async {
    if (bluetoothLyricsTitleSyncEnabled == enabled) return;
    bluetoothLyricsTitleSyncEnabled = enabled;
    _audioHandler.setBluetoothLyricsTitleSync(
      bluetoothLyricsEnabled && enabled,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bluetoothLyricsTitleSyncSettingKey, enabled);
    _announceBluetoothLyrics();
    notifyListeners();
  }

  Future<void> setBluetoothLyricsEnabled(bool enabled) async {
    if (bluetoothLyricsEnabled == enabled) return;
    bluetoothLyricsEnabled = enabled;
    _audioHandler.setBluetoothLyricsTitleSync(
      enabled && bluetoothLyricsTitleSyncEnabled,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bluetoothLyricsEnabledSettingKey, enabled);
    // 关闭时，清理残留广播
    if (!enabled && currentSong != null) {
      unawaited(
        _bluetoothLyrics.broadcastMetaChanged(
          title: currentSong!.title,
          artist: currentSong!.artist,
          album: currentSong!.albumName,
          lyric: '',
          position: position,
          duration: _effectiveTrackDuration(currentSong!),
          playing: isPlaying,
          trackIndex: currentIndex,
          listSize: queue.length,
        ),
      );
      _audioHandler.updateLyricMetadata(lyricText: null);
    } else if (enabled) {
      // 打开时立即推送一次当前状态
      _announceBluetoothLyrics();
    }
    notifyListeners();
  }

  /// 读取本地播放统计。
  Future<PlaybackStats> getPlaybackStats() async {
    await _flushListenStats(immediate: true);
    return _statsService.getStats();
  }

  /// 清空成功时切分当前播放时段，保留待上报时长，丢弃此前的本地重试量。
  Future<void> clearPlaybackStats() => _clearingPlaybackStats ??= _statsService
      .clear()
      .then((_) {
        _collectListeningTime(paused: false);
        _pendingLocalListenTime = Duration.zero;
      })
      .whenComplete(() => _clearingPlaybackStats = null);

  /// 读取播放历史。
  Future<List<Song>> getPlaybackHistory({int limit = 100}) =>
      _historyService.getHistory(limit: limit);

  /// 读取播放历史总数（轻量计数，不反序列化 Song 对象）。
  Future<int> getPlaybackHistoryCount() => _historyService.count();

  /// 清空播放历史。
  Future<void> clearPlaybackHistory() => _historyService.clear();

  Future<void> setPlaybackSpeed(double speed) async {
    final clamped = speed.clamp(0.5, 3.0);
    if ((playbackSpeed - clamped).abs() < 0.001) {
      return;
    }
    playbackSpeed = clamped;
    await audioPlayer.setSpeed(clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_playbackSpeedSettingKey, clamped);
    notifyListeners();
  }

  /// 设置应用内独立播放音量（0.0~1.0）并持久化。
  ///
  /// 拖动到 0 时进入静音但保留上次有效非静音音量，避免取消静音时突然放大。
  Future<void> setVolume(double value, {bool persist = true}) async {
    final clamped = value.clamp(0.0, 1.0);
    final prevEffective = volume;
    final prevMuted = _isMuted;
    if (clamped <= 0.0001) {
      _isMuted = true;
    } else {
      _volume = clamped;
      _isMuted = false;
    }
    final nextEffective = volume;
    await _session.setUserVolume(nextEffective);
    final changed =
        (prevEffective - nextEffective).abs() >= 0.0005 ||
        prevMuted != _isMuted;
    if (changed) {
      volumeNotifier.value = nextEffective;
      if (!persist) {
        _volumeDragDirty = true;
        if (prevMuted != _isMuted) {
          notifyListeners();
        }
      }
    }
    if (persist) {
      if (changed || _volumeDragDirty) {
        _volumeDragDirty = false;
        notifyListeners();
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_playerVolumeSettingKey, _volume);
      await prefs.setBool(_playerMutedSettingKey, _isMuted);
    }
  }

  /// 切换静音状态：静音时保留原音量，取消静音精确恢复（无固定 80% 跳变）。
  Future<void> toggleMute() async {
    if (isMuted) {
      _isMuted = false;
      if (_volume <= 0.0001) {
        _volume = 0.2;
      }
    } else {
      _isMuted = true;
    }
    final nextEffective = volume;
    await _session.setUserVolume(nextEffective);
    volumeNotifier.value = nextEffective;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_playerVolumeSettingKey, _volume);
    await prefs.setBool(_playerMutedSettingKey, _isMuted);
  }

  /// 相对增减音量（用于键盘快捷键与鼠标滚轮微调）。
  Future<void> adjustVolume(double delta) async {
    final base = volume;
    final next = (((base + delta) * 100).round() / 100.0).clamp(0.0, 1.0);
    await setVolume(next);
  }

  Future<void> setBassBoostEnabled(bool enabled) async {
    if (bassBoostEnabled == enabled) {
      return;
    }
    bassBoostEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bassBoostEnabledSettingKey, enabled);
    await _applyBassBoost();
    audioEffectsRevisionNotifier.value++;
    notifyListeners();
  }

  Future<void> setBassBoostStrength(
    double strength, {
    bool persist = true,
  }) async {
    final nextStrength = strength.clamp(0.0, 1.0);
    final valueChanged = (bassBoostStrength - nextStrength).abs() >= 0.001;
    if (!valueChanged && !persist) {
      return;
    }
    if (valueChanged) {
      bassBoostStrength = nextStrength;
      if (bassBoostEnabled) {
        unawaited(_applyBassBoost());
      }
      audioEffectsRevisionNotifier.value++;
    }
    if (persist) {
      notifyListeners();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_bassBoostStrengthSettingKey, bassBoostStrength);
    }
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    if (equalizerEnabled == enabled) {
      return;
    }
    equalizerEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_equalizerEnabledSettingKey, enabled);
    await _applyEqualizer();
    audioEffectsRevisionNotifier.value++;
    notifyListeners();
  }

  Future<void> setEqualizerBandLevel(
    int index,
    int levelMillibels, {
    bool persist = true,
  }) async {
    if (index < 0 || index >= equalizerLevels.length) {
      return;
    }
    final clamped = levelMillibels.clamp(
      equalizerConfig.minMillibels,
      equalizerConfig.maxMillibels,
    );
    final valueChanged = equalizerLevels[index] != clamped;
    if (!valueChanged && !persist) {
      return;
    }
    var presetChanged = false;
    if (valueChanged) {
      presetChanged = equalizerPresetName != '自定义';
      equalizerLevels = List<int>.of(equalizerLevels)..[index] = clamped;
      equalizerPresetName = '自定义';
      if (equalizerEnabled) {
        unawaited(_applyEqualizer());
      }
      audioEffectsRevisionNotifier.value++;
    }
    if (persist || presetChanged) {
      notifyListeners();
    }

    if (persist) {
      await _persistEqualizer();
    }
  }

  Future<void> applyEqualizerPreset(AudioEffectPreset preset) async {
    equalizerPresetName = preset.name;
    equalizerLevels = _clampEqualizerLevels(
      _levelsForBandCount(preset.levels, equalizerLevels.length),
      equalizerConfig,
    );
    await _persistEqualizer();
    if (equalizerEnabled) {
      await _applyEqualizer();
    }
    audioEffectsRevisionNotifier.value++;
    notifyListeners();
  }

  Future<void> resetEqualizer() async {
    await applyEqualizerPreset(equalizerPresets.first);
  }

  int _startLyricSession(Song song) {
    final session = ++_lyricSessionSerial;
    _pendingLyrics = null;
    _lyricRequestFailed = false;
    unawaited(loadLyrics(song, expectedLyricSession: session));
    return session;
  }

  bool _isLyricRequestActive(Song song, int? expectedLyricSession) =>
      !_disposed &&
      (expectedLyricSession == null ||
          expectedLyricSession == _lyricSessionSerial) &&
      currentSong?.matchesPlaybackTrack(song) == true;

  bool _isWaitingForSourceSwap(Song song, {int? expectedLyricSession}) {
    if (expectedLyricSession != null) {
      // 音源失败至重试之间也只暂存，不能把新词写到上次发布的媒体项。
      return _loadedLyricSessionSerial != expectedLyricSession;
    }
    return _isChangingSource && !identical(_audioHandler.loadedSong, song);
  }

  List<LyricLine>? _stagedLyricsFor(Song song, int? session) {
    final staged = _pendingLyrics;
    if (staged == null ||
        staged.lyricSession != session ||
        !staged.song.matchesPlaybackTrack(song)) {
      return null;
    }
    return staged.lines;
  }

  bool _matchesLoadedMediaSong(Song song) {
    final loadedSong = _audioHandler.loadedSong;
    // 前后台切换及位置回调也能触发重发。同一对象重选失败时仍须保留旧发布。
    if (_lyricSessionSerial != 0 &&
        (_loadedLyricSessionSerial != _lyricSessionSerial ||
            !identical(systemMediaSong, song))) {
      return false;
    }
    return loadedSong == null || identical(loadedSong, song);
  }

  void _applyOrStageLyrics(
    Song song,
    List<LyricLine> nextLines, {
    int? expectedLyricSession,
  }) {
    if (!_isLyricRequestActive(song, expectedLyricSession)) return;
    if (_isWaitingForSourceSwap(
      song,
      expectedLyricSession: expectedLyricSession,
    )) {
      _pendingLyrics = (
        song: song,
        lyricSession: expectedLyricSession,
        lines: nextLines,
      );
      return;
    }
    _pendingLyrics = null;
    if (!listEquals(lyrics, nextLines)) {
      lyrics = nextLines;
      // 过期缓存刷新后行号可以不变，系统歌词仍要替换旧正文。
      _lastSuperLyricIndex = -1;
      notifyListeners();
    }
    _syncLoadedLyricsOutputs(song, expectedLyricSession: expectedLyricSession);
  }

  void _commitPendingLyrics(Song song, int lyricSession) {
    final lines = _stagedLyricsFor(song, lyricSession);
    if (lines == null) return;
    _pendingLyrics = null;
    if (!listEquals(lyrics, lines)) lyrics = lines;
  }

  void _syncLoadedLyricsOutputs(Song song, {int? expectedLyricSession}) {
    if (!_isLyricRequestActive(song, expectedLyricSession)) return;
    if (_isWaitingForSourceSwap(
      song,
      expectedLyricSession: expectedLyricSession,
    )) {
      return;
    }
    if (!_matchesLoadedMediaSong(song)) return;
    final index = activeLyricIndex;
    _syncDesktopLyrics(index);
    _syncDesktopKaraokeProgress(currentIndex: index, force: true);
    _syncSuperLyricFromPosition(index);
    _announceBluetoothLyrics(index);
  }

  Future<void> loadLyrics(Song song, {int? expectedLyricSession}) async {
    if (_lyricSessionSerial != 0) expectedLyricSession ??= _lyricSessionSerial;
    final cache = cacheService;
    final cacheKey = 'cache_lyric_${song.hash}';

    if (song.source == SongSource.local) {
      final lines = await LocalLyricsService(
        api: _api,
        cache: cache,
        embeddedLyricsReader: localMusic?.getEmbeddedLyrics,
      ).load(song);
      _applyOrStageLyrics(
        song,
        lines,
        expectedLyricSession: expectedLyricSession,
      );
      return;
    }

    // 1. 先读缓存，命中则立即显示（切源期间先暂存，避免按上一曲进度/元数据错位推送）
    var hasCachedLyrics = false;
    if (cache != null) {
      try {
        final cached = await cache.read<List<LyricLine>>(
          cacheKey,
          // 空数组是有效命中。损坏的行不能被过滤成“没有歌词”并沿用 30 天。
          decode: (json) => (json['lines'] as List).map((line) {
            if (line is! Map<String, dynamic> ||
                line['text'] is! String ||
                (line['timeMs'] is! int && asInt(line['timeMs']) == null)) {
              throw const FormatException('歌词缓存行缺少时间或正文');
            }
            return LyricLine.fromCache(line);
          }).toList(),
          ttl: const Duration(days: 30),
        );
        if (!_isLyricRequestActive(song, expectedLyricSession)) return;
        if (cached != null) {
          hasCachedLyrics = true;
          _applyOrStageLyrics(
            song,
            cached.data,
            expectedLyricSession: expectedLyricSession,
          );
          if (!cached.isStale) return;
        }
      } catch (_) {}
    }

    // 2. 只有缓存过期或缺失才联网。
    try {
      final fresh = await _api.lyrics(song);
      if (!_isLyricRequestActive(song, expectedLyricSession)) return;
      _applyOrStageLyrics(
        song,
        fresh,
        expectedLyricSession: expectedLyricSession,
      );
      // 写缓存（空歌词也缓存，避免重复请求）
      if (cache != null) {
        unawaited(
          cache.write(cacheKey, {
            'lines': fresh.map((l) => l.toCache()).toList(),
          }),
        );
      }
      return;
    } catch (_) {
      // 缓存过期且离线刷新失败时，不得把已暂存或已展示的缓存歌词覆写为空列表。
      if (_isLyricRequestActive(song, expectedLyricSession) &&
          !hasCachedLyrics &&
          _stagedLyricsFor(song, expectedLyricSession) == null &&
          lyrics.isEmpty) {
        _lyricRequestFailed = true;
      }
    }
    _syncLoadedLyricsOutputs(song, expectedLyricSession: expectedLyricSession);
  }

  Future<void> togglePlay({PlayOrigin origin = PlayOrigin.userTap}) async {
    _cancelAutomaticResume();
    if (audioPlayer.playing) {
      await _enginePause();
      // 暂停瞬间落盘一次进度：用户经常暂停后直接退出，5 秒定时器
      // 可能还没触发，位置会停留在上一次保存点。
      _saveCurrentPosition();
    } else {
      if (origin == PlayOrigin.userTap) _handleManualPlay();
      final preparation = _prepareSelectedPlay(origin);
      if (preparation != null) {
        await preparation;
        return;
      }
      final intentSerial = _playbackIntentSerial;
      if (audioPlayer.processingState == ProcessingState.completed) {
        await _engineSeek(Duration.zero);
        _completedPlayRequest = null;
        if (audioPlayer.processingState != ProcessingState.completed) {
          _completionConsumed = false;
        }
      }
      await _startPlayback(expectedIntent: intentSerial, origin: origin);
    }
  }

  /// 当前歌曲是否支持高潮片段。
  ///
  /// 只有酷狗提供 `/song/climax`；网易云的 hash 是 `ne_<id>`，接口只返回
  /// 空对象 `{}`，本地歌曲同理，所以直接判定不支持，避免点了才报错。
  bool get isClimaxSupported {
    final song = currentSong;
    if (song == null) return false;
    if (song.source != SongSource.kugou) return false;
    return song.hash.isNotEmpty && !song.hash.startsWith('ne_');
  }

  /// 试听当前歌曲的高潮片段：定位到高潮开始并播放，到高潮结束自动暂停。
  /// 返回是否成功（无高潮片段或失败时返回 false）。
  Future<bool> playClimaxPreview() async {
    final song = currentSong;
    if (song == null || !isClimaxSupported) return false;
    final request = _playRequestSerial;
    final intent = _playbackIntentSerial;
    final attempt = _playAttemptSerial;
    bool superseded() =>
        request != _playRequestSerial ||
        attempt != _playAttemptSerial ||
        intent != _playbackIntentSerial ||
        !identical(currentSong, song);
    try {
      // 切歌时已经预取过就直接用，避免每次点击都多打一次接口
      final cached = climax;
      final data = cached != null && cached.isValid
          ? cached
          : await _api.songClimax(song.hash);
      if (data == null || superseded()) return false;
      climax = data;
      // 定位期间也可能收到切歌或暂停，确认仍是本次试听后才设置停止时间。
      await seek(data.startTime);
      if (superseded()) return false;
      _climaxEndTime = data.endTime;
      await play();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 高潮试听播放到结束时间时自动暂停。
  void _maybeStopClimaxPreview(Duration value) {
    final end = _climaxEndTime;
    if (end == null || value < end) return;
    _climaxEndTime = null;
    _cancelAutomaticResume();
    _guard.recordPause(PauseCause.completion, _currentRouteSnapshot());
    unawaited(_enginePause(userInitiated: false));
  }

  /// 异步获取当前歌曲高潮时间，用于进度条标记（失败静默）。
  Future<void> _loadClimax(Song song) async {
    // 网易云 / 本地歌曲没有高潮数据，不发无效请求
    if (song.source != SongSource.kugou ||
        song.hash.isEmpty ||
        song.hash.startsWith('ne_')) {
      if (currentSong?.hash == song.hash && climax != null) {
        climax = null;
        notifyListeners();
      }
      return;
    }
    try {
      final result = await _api.songClimax(song.hash);
      if (_disposed || currentSong?.hash != song.hash) return;
      climax = result;
      notifyListeners();
    } catch (_) {
      if (currentSong?.hash == song.hash) {
        climax = null;
      }
    }
  }

  Future<void> play({PlayOrigin origin = PlayOrigin.userTap}) async {
    if (!audioPlayer.playing) {
      await togglePlay(origin: origin);
    }
  }

  /// Pause currently playing audio for the recognition microphone session.
  /// The recognition occupancy gate is raised even when playback is already
  /// paused. The return value only reports whether playback was paused here.
  @override
  Future<bool> suspendForRecognition({String sessionId = ''}) {
    // 页面交叠时，新会话接管同一次临停，等暂停完成后再开麦。
    _recognitionSessionId = sessionId;
    return _recognitionPause ??= _pauseForRecognition();
  }

  Future<bool> _pauseForRecognition() async {
    final wasPlaying = audioPlayer.playing || isPlaying;
    // 尚无播放意图时只临时占用音频，释放后首页仍可按设置自启。
    if (wasPlaying || !canStartAutomatically) _cancelAutomaticResume();
    _recognitionSuspendedSong = wasPlaying ? currentSong : null;
    _recognitionSuspendedIntent = wasPlaying ? _playbackIntentSerial : null;
    if (wasPlaying) await _enginePause(userInitiated: false);
    notifyListeners();
    return wasPlaying;
  }

  /// End the recognition pause and optionally resume the same playback.
  /// A new user pause, selection, or playback intent always wins over resume.
  @override
  Future<void> resumeAfterRecognition({
    required bool shouldResume,
    String sessionId = '',
  }) async {
    if (_recognitionSessionId != sessionId) return;
    final song = _recognitionSuspendedSong;
    final intent = _recognitionSuspendedIntent;
    _recognitionSessionId = null;
    _recognitionPause = null;
    _recognitionSuspendedSong = null;
    _recognitionSuspendedIntent = null;
    notifyListeners();
    if (!shouldResume ||
        song == null ||
        currentSong?.matchesPlaybackTrack(song) != true ||
        intent != _playbackIntentSerial ||
        _guard.lastPause == PauseCause.user) {
      return;
    }
    try {
      await _startPlayback(
        expectedIntent: _playbackIntentSerial,
        origin: PlayOrigin.automatic,
      );
    } catch (_) {
      // Recognition must not surface a playback recovery failure as a
      // recognition error. The player remains paused and can be retried by
      // the regular play entry point.
    }
  }

  Future<void> pause() async {
    _cancelAutomaticResume();
    _cancelNextPrebuffer();
    // 无条件记录用户暂停（即使引擎已停）：阻断此后一切自动恢复，
    // 包括通话结束后按打断前的在播状态误恢复。
    _guard.recordPause(PauseCause.user, _currentRouteSnapshot());
    if (audioPlayer.playing) {
      await togglePlay();
    } else {
      // 引擎回落到暂停时，媒体服务可能还在等待下一次重试。
      _audioHandler.cancelPendingPlay();
    }
  }

  void previewSeek(Duration position) {
    final startedScrubbing = !_isScrubbing;
    _isScrubbing = true;
    _isSeeking = true;
    _setPositionBase(position, playing: false);
    if (startedScrubbing) {
      notifyListeners();
    }
  }

  Future<void> seek(
    Duration position, {
    Song? expectedSong,
    int? expectedPlayRequest,
  }) async {
    if ((expectedSong != null &&
            (currentSong?.hash != expectedSong.hash ||
                currentSong?.id != expectedSong.id ||
                currentSong?.source != expectedSong.source)) ||
        (expectedPlayRequest != null &&
            expectedPlayRequest != _playRequestSerial)) {
      _isScrubbing = false;
      return;
    }
    final serial = ++_seekSerial;
    final target = _clampPosition(position);
    _invalidatePrebufferPlan();
    // 手动/系统拖拽定位退出高潮试听自动暂停区间，避免越过旧结束点被误停。
    _climaxEndTime = null;
    if (_isChangingSource) _pendingLoadPosition = target;
    if (_resumePosition != null) _resumePosition = target;
    seekRevision++;
    _isScrubbing = false;
    _isSeeking = true;
    _setPositionBase(target, playing: isPlaying);
    notifyListeners();

    try {
      await _engineSeek(target);
      if (serial != _seekSerial) {
        return;
      }
      _setPositionBase(target, playing: isPlaying);
      _syncLyricsFromPosition(forceKaraoke: true);
      if (audioPlayer.processingState != ProcessingState.completed) {
        _completedPlayRequest = null;
        _completionConsumed = false;
      }
      if (!isPlaying) {
        _saveCurrentPosition();
      }
      notifyListeners();
    } finally {
      if (serial == _seekSerial) {
        _isSeeking = false;
        _isScrubbing = false;
        final song = currentSong;
        if (song != null) {
          final total = _effectiveTrackDuration(song);
          if (total > Duration.zero &&
              total - target > _prebufferCancelThreshold) {
            _cancelNextPrebuffer();
          }
        }
      }
    }
  }

  /// 用户切换下一首（界面按钮/通知栏/耳机键）。
  Future<void> next() => _navigate(PlayOrigin.userTap);
  Future<void> previous() => _navigate(PlayOrigin.userTap, back: true);
  Future<void> externalSkip({bool back = false}) =>
      _navigate(PlayOrigin.externalLink, back: back);

  Future<bool> _allowExternal(
    PlayOrigin origin, {
    bool activeSession = false,
  }) async {
    if (isRecognitionActive) return false;
    final selection = _explicitSelectionSerial;
    final intent = _playbackIntentSerial;
    await _audioSessionReady;
    return selection == _explicitSelectionSerial &&
        intent == _playbackIntentSerial &&
        _guard.decide(
              origin,
              _currentRouteSnapshot(),
              activeSession: activeSession,
            ) ==
            PlayDecision.allow;
  }

  Future<void> _navigate(PlayOrigin origin, {bool back = false}) async {
    if (!_fmAccountValid || isRecognitionActive) return;
    // 同一队尾的续杯已经在途。所有入口都在登记选曲前合并，仍允许点播插队。
    if (!back &&
        _isLoadingPersonalFm &&
        _isPersonalFmActive &&
        _order.next(shuffle: false, fm: true) == null) {
      return;
    }
    final isAutomatic =
        origin == PlayOrigin.automatic || origin == PlayOrigin.trackTransition;
    final activeSession =
        origin == PlayOrigin.systemMedia && _isPlaybackSessionActive;
    final intentAtEntry = _playbackIntentSerial;
    final selection = isAutomatic ? null : ++_explicitSelectionSerial;
    if (origin == PlayOrigin.userTap) {
      _handleManualPlay();
    } else if (!isAutomatic &&
        !await _allowExternal(origin, activeSession: activeSession)) {
      return;
    }
    if (selection != null && selection != _explicitSelectionSerial) return;
    if (activeSession) _activeSystemMediaIntent = intentAtEntry;
    final step = back
        ? _order.previous(shuffle: _shuffle, fm: _isPersonalFmActive)
        : _order.next(shuffle: _shuffle, fm: _isPersonalFmActive);
    try {
      if (step != null) {
        await _playStep(step, origin);
      } else if (!back && _isPersonalFmActive) {
        await _loadNextPersonalFmBatch(origin);
      } else if (back) {
        await seek(Duration.zero);
      }
    } finally {
      if (activeSession &&
          _activeSystemMediaIntent == intentAtEntry &&
          !_isChangingSource) {
        _activeSystemMediaIntent = null;
      }
    }
  }

  void _maybeHandleNativeCompletion() {
    if (audioPlayer.processingState == ProcessingState.completed) {
      // 同一个 completed 只处理一次。
      //
      // just_audio 的 completed 是**状态**不是事件：切歌收尾时引擎可能还没
      // 把它翻成 ready，此时 [_finishSourceChange] 与 [_handleCompleted] 的
      // finally 都会轮询到这里，把「新歌刚起播」误判成「又播完了」，
      // 于是多切一首。
      //
      // 注意不能用 `!audioPlayer.playing` 来区分：真实播完的那一刻
      // just_audio 的 playing 仍是 true，加那个条件会让自动切歌彻底失效。
      if (_completionConsumed) return;
      unawaited(_handleCompleted());
    }
  }

  bool get _canHandleCompletion =>
      !_isChangingSource &&
      _handlingCompletionRequest != _playRequestSerial &&
      _completedPlayRequest != _playRequestSerial &&
      audioPlayer.playing &&
      // 曲终连续顺播走 trackTransition：仍严格拦截断连、用户暂停与强焦点丢失，
      // 但不被「仅通话蓝牙共存（isAmbiguous）」或提示音降音（ducked）掐断。
      _guard.decide(PlayOrigin.trackTransition, _currentRouteSnapshot()) ==
          PlayDecision.allow &&
      currentSong != null &&
      identical(_audioHandler.loadedSong, currentSong);

  Future<void> _handleCompleted() async {
    if (!_canHandleCompletion) {
      if (_handlingCompletionRequest != _playRequestSerial &&
          _completedPlayRequest != _playRequestSerial &&
          audioPlayer.processingState == ProcessingState.completed) {
        debugPrint(
          '[KA Music][playback] skip completion: '
          'changing=$_isChangingSource playing=${audioPlayer.playing} '
          'loadedMatch=${identical(_audioHandler.loadedSong, currentSong)} '
          'route=${_currentRouteSnapshot().short} guard=$_guard',
        );
      }
      return;
    }
    _completionConsumed = true;
    final requestSerial = _playRequestSerial;
    final completedSong = currentSong;
    _handlingCompletionRequest = requestSerial;
    _completionFallbackTimer?.cancel();
    _completedPlayRequest = requestSerial;
    final intentSerial = _playbackIntentSerial;

    try {
      if (_sleepFinishCurrentSong) {
        _executeSleepTimer();
        return;
      }

      // Windows 上 just_audio_windows 的 WinRT MediaPlayer 在触发 completed
      // 事件时，native 回调仍在后台线程执行。若立即调用 setUrl() 加载新音源，
      // 会与 COM 平台线程产生竞态，导致 "Lost connection to device" 进程崩溃。
      // 延迟 100ms 让 native 层完成 completed 状态的清理，再切换到下一首。
      if (!kIsWeb && Platform.isWindows) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // 延迟后重新检查状态，避免在延迟期间用户手动切歌
        if (requestSerial != _playRequestSerial ||
            !identical(completedSong, currentSong) ||
            _completedPlayRequest != requestSerial ||
            intentSerial != _playbackIntentSerial) {
          return;
        }
      }

      if (!_order.hasPriority &&
          !_isPersonalFmActive &&
          playbackMode == PlaybackMode.singleLoop) {
        await _engineSeek(Duration.zero);
        if (requestSerial != _playRequestSerial ||
            intentSerial != _playbackIntentSerial) {
          return;
        }
        _completedPlayRequest = null;
        await _startPlayback(
          expectedIntent: intentSerial,
          origin: PlayOrigin.trackTransition,
        );
        if (requestSerial == _playRequestSerial &&
            audioPlayer.processingState != ProcessingState.completed) {
          // 位置兜底触发单曲循环时 processingState 从未变成 completed，
          // 必须显式复位，否则下一轮自然播完会被 _completionConsumed 吞掉。
          _completionConsumed = false;
        }
        return;
      }

      await _navigate(PlayOrigin.trackTransition);
    } catch (error) {
      if (requestSerial == _playRequestSerial &&
          intentSerial == _playbackIntentSerial) {
        errorMessage = error.toString();
        notifyListeners();
      }
    } finally {
      if (_handlingCompletionRequest == requestSerial) {
        _handlingCompletionRequest = null;
        // 短音源可能在起播确认完成前已经播完，补查当前音源的状态。
        _maybeHandleNativeCompletion();
      }
    }
  }

  void _maybeCompleteFromPosition(Duration value) {
    if (duration <= Duration.zero ||
        _isSeeking ||
        _isScrubbing ||
        _completionFallbackTimer?.isActive == true ||
        audioPlayer.processingState == ProcessingState.completed) {
      return;
    }

    final remaining = duration - value;
    if (remaining.inMilliseconds > 750) {
      return;
    }
    if (!_canHandleCompletion) {
      return;
    }

    final delay =
        (remaining > Duration.zero ? remaining : Duration.zero) +
        const Duration(milliseconds: 180);
    final requestSerial = _playRequestSerial;
    final intentSerial = _playbackIntentSerial;
    final seekSerial = _seekSerial;
    _completionFallbackTimer = Timer(delay, () {
      if (_isSeeking ||
          _isScrubbing ||
          requestSerial != _playRequestSerial ||
          intentSerial != _playbackIntentSerial ||
          seekSerial != _seekSerial ||
          audioPlayer.processingState != ProcessingState.ready) {
        return;
      }
      final currentPosition = audioPlayer.position;
      if (duration > Duration.zero &&
          duration - currentPosition <= const Duration(milliseconds: 220)) {
        unawaited(_handleCompleted());
      }
    });
  }

  Future<void> _applyLoadedPosition(int request) async {
    final pending = _pendingLoadPosition;
    if (pending != null) {
      final target = _clampPosition(pending);
      final serial = _seekSerial;
      await _engineSeek(target);
      if (request != _playRequestSerial) return;
      if (serial == _seekSerial) {
        _setPositionBase(target, playing: isPlaying);
        _syncLyricsFromPosition();
      }
    }
    _pendingLoadPosition = null;
    _resumePosition = null;
  }

  Future<void> retryOnlineQuality() =>
      _reloadCurrentSongForQuality(audioQuality, onlineOnly: true);

  Future<void> _reloadCurrentSongForQuality(
    AudioQuality quality, {
    bool onlineOnly = false,
  }) async {
    final song = currentSong;
    if (song == null || !_fmAccountValid) {
      return;
    }

    final intentSerial = _playbackIntentSerial;
    final loadedBeforeReload = _audioHandler.loadedSong;
    final targetPosition =
        _pendingLoadPosition ??
        _resumePosition ??
        (identical(_audioHandler.loadedSong, song)
            ? smoothPosition
            : Duration.zero);
    // 先占用 requestSerial 再 await，避免探测期间用户点下一首被旧请求覆盖。
    // 同曲切音质保留当前 _lyricSessionSerial，让在途歌词返回后仍可正常展示。
    var lyricSession = _lyricSessionSerial;
    final requestSerial = _beginSourceChange(
      playOrigin:
          _pendingPlayOrigin ??
          (audioPlayer.playing ? PlayOrigin.userTap : null),
      incrementAttempt: false,
    );
    _deferredPrefetchQuality = null;
    _deferredPrefetchForKey = null;
    _cancelNextPrebuffer();
    errorMessage = null;
    notifyListeners();

    try {
      // 切音质同样走自适应策略：蓝牙/移动网络下不会真的去拉无损。
      final planned = (await _decideQuality(quality)).effective;
      if (!_currentSourceRequest(requestSerial)) return;

      String url;
      String? networkUrl;
      PlayUrl? resolved;
      final local = onlineOnly
          ? null
          : await downloadController?.localPathFor(song, planned);
      if (!_currentSourceRequest(requestSerial)) return;
      final download = _matchingDownload(song, local);
      if (local != null) {
        url = local;
      } else if (song.source == SongSource.local) {
        if (_requiresLocalFilePreflight(song) &&
            !await File(song.id).exists()) {
          throw FileSystemException('本地音频文件不存在或已移动', song.id);
        }
        url = song.id;
      } else {
        final PlayUrl playUrl;
        if (song.isCloudDrive) {
          playUrl = await _api.cloudSongUrl(song);
        } else if (song.source == SongSource.netease) {
          // 切音质同样走 wyy /song/url；不能回落旧 163 外链，否则正常
          // 起播后切音质会再次拿到 404 / 试听片段，绕过试听过滤。
          playUrl = await _resolveNeteasePlayUrl(song, planned);
        } else {
          (playUrl, _) = await _api.resolveKugou(
            song,
            planned,
            allowFallback: false,
            hashOnly: _isPersonalFmActive && _order.selected?.temporary != true,
            cancelled: () => requestSerial != _playRequestSerial,
          );
        }
        if (playUrl.url.isEmpty) {
          throw Exception('当前音质暂时没有可播放地址');
        }
        url = playUrl.url;
        networkUrl = playUrl.url;
        resolved = playUrl;
      }
      await _serializeSourceChange(() async {
        if (!_currentSourceRequest(requestSerial)) return;
        _prebuffer.releaseActive();
        await _loadSongIntoHandler(
          song: song,
          url: url,
          requestSerial: requestSerial,
          targetPosition: targetPosition,
        );
        if (!_currentSourceRequest(requestSerial) ||
            lyricSession != _lyricSessionSerial) {
          return;
        }
        // 本次重载会在定位后重新起播，旧窗口到此失效。暂停时发起的
        // 换档没有这个后续动作，装入期间新收到的播放命令仍然有效。
        if (_pendingSourcePlay?.serial == _playbackIntentSerial) {
          _audioHandler.cancelPendingPlay();
        }
        _isCurrentTrackNetworkStream = networkUrl != null;
        // 仅选中尚未取词，或首次装入前取词已失败，才补取一次。
        // 有效空结果和在途请求都沿用原会话，后续切档不触发循环重试。
        if (lyricSession == 0 ||
            (_loadedLyricSessionSerial != lyricSession &&
                _lyricRequestFailed)) {
          lyricSession = _startLyricSession(song);
        }
        _loadedLyricSessionSerial = lyricSession;
        _commitPendingLyrics(song, lyricSession);
        _recordLoadedQuality(
          song.source == SongSource.local ? null : planned,
          download,
          resolved,
        );
        notifyListeners();
        await _applyLoadedPosition(requestSerial);
        if (requestSerial != _playRequestSerial) return;
        _syncLoadedLyricsOutputs(song, expectedLyricSession: lyricSession);
        await _session.setSwitchMuted(false);
        if (requestSerial != _playRequestSerial) return;
        await _startPendingPlayback(requestSerial);
        if (requestSerial != _playRequestSerial) return;
        if (audioPlayer.playing &&
            (_pendingSourcePlay?.serial ?? intentSerial) ==
                _playbackIntentSerial) {
          _armNextPrefetch(song, planned);
        }
        // 切音质稳定播放后再后台缓存
        final cacheUrl = networkUrl;
        if (cacheUrl != null) {
          _schedulePlayCache(song, planned, cacheUrl);
        }
      });
    } catch (error) {
      if (_currentSourceRequest(requestSerial)) {
        if (!identical(_audioHandler.loadedSong, song) ||
            !identical(loadedBeforeReload, song)) {
          _pendingSourcePlay = null;
          _audioHandler.cancelPendingPlay();
          await _enginePause(userInitiated: false);
          if (requestSerial != _playRequestSerial) return;
        }
        errorMessage = error.toString();
        notifyListeners();
      }
    } finally {
      // 选曲时取消了旧快照定时器。换档接管取链后，暂停或失败都没有起播确认。
      if (requestSerial == _playRequestSerial &&
          _queueDirty &&
          _queueSaveTimer?.isActive != true) {
        _saveQueueState();
      }
      _finishSourceChange(requestSerial);
    }
  }

  void _handleInterruption(AudioInterruptionEvent event) {
    if (event.begin) {
      _autoResumeTimer?.cancel();
      _autoResumeSerial++;
      final wasPlaying = audioPlayer.playing || _pendingPlayOrigin != null;
      final route = _currentRouteSnapshot();
      // just_audio 的自动打断已关闭，duck 的音量恢复也由这里接管。
      if (event.type == AudioInterruptionType.duck) {
        if (audioInterruptionEnabled) {
          _session.setDucking(true);
          _guard.recordInterruptionBegin(
            InterruptionPhase.ducked,
            wasPlaying: wasPlaying,
            currentRoute: route,
          );
        }
        return;
      }
      // 音频焦点丢失可能没有单独的 duck 结束事件。
      _session.setDucking(false);
      _cancelNextPrebuffer();
      if (audioInterruptionEnabled) {
        _interruptedIntent = wasPlaying ? _playbackIntentSerial : null;
        // pause 对应瞬时焦点丢失（来电等）；unknown 对应永久丢失。
        // 永久丢失可能没有 end 事件。用户可以主动播放，成功后再解除限制。
        _guard.recordInterruptionBegin(
          event.type == AudioInterruptionType.pause
              ? InterruptionPhase.transient
              : InterruptionPhase.permanent,
          wasPlaying: wasPlaying,
          currentRoute: route,
        );
        unawaited(_enginePause(userInitiated: false));
      } else if (wasPlaying) {
        // 阻止打断模式：不暂停、不标记焦点阶段；闸门在焦点 none 下
        // 放行，这里只负责把可能被系统层掐断的播放拉回来。
        _scheduleAutomaticResume(
          const Duration(milliseconds: 300),
          enabled: () => !audioInterruptionEnabled,
        );
      }
    } else {
      final wasPlayingAtBegin = _guard.resumeAfterInterruption;
      _guard.recordInterruptionEnd(
        permanentLossResolved: event.type == AudioInterruptionType.unknown,
      );
      _session.setDucking(false);
      if (event.type != AudioInterruptionType.duck &&
          audioInterruptionEnabled &&
          (!autoResumeAfterInterruption ||
              event.type != AudioInterruptionType.pause)) {
        // The source may still be loading. A denied resume also revokes
        // that pending request, so its eventual completion cannot play.
        _cancelAutomaticResume();
      }
      if (event.type == AudioInterruptionType.pause &&
          wasPlayingAtBegin &&
          (autoResumeAfterInterruption || (!audioInterruptionEnabled)) &&
          currentSong != null) {
        _scheduleAutomaticResume(
          const Duration(milliseconds: 500),
          enabled: () =>
              autoResumeAfterInterruption || !audioInterruptionEnabled,
        );
      } else if (audioPlayer.playing &&
          audioPlayer.processingState == ProcessingState.completed) {
        // 若曲终恰逢短暂打断/降音且期间未能消费 completed，焦点恢复后立即补检。
        _maybeHandleNativeCompletion();
      }
    }
  }

  /// 路由事件分发（AudioRouteMonitor 的唯一消费入口）。
  void _handleRouteChange(AudioRouteChange change) {
    switch (change.reason) {
      case AudioRouteChangeReason.abandoned:
        _cancelNextPrebuffer();
        // becomingNoisy 缺席时的兜底通道（B2）：与快通道同一处理，幂等。
        _handleRouteAbandoned(change.context ?? 'device-removed');
      case AudioRouteChangeReason.ready:
        if (_hasQualityLimit && audioQuality == AudioQuality.lossless) {
          _cancelNextPrebuffer();
        }
        _handleRouteReady(change);
      case AudioRouteChangeReason.snapshot:
        if (_hasQualityLimit && audioQuality == AudioQuality.lossless) {
          _cancelNextPrebuffer();
        }
        // 快照刷新不需要动作：decide 在每次播放时实时读取当前路由。
        break;
    }
  }

  /// 外部媒体输出丢失（拔耳机/蓝牙断开）：暂停并记录断连挂起。
  ///
  /// becomingNoisy 快通道与设备移除兜底通道共用；重复触发幂等。
  void _handleRouteAbandoned(String source) {
    debugPrint('[KA Music][gate] route abandoned ($source)');
    final route = _currentRouteSnapshot();
    if (autoPauseOnDeviceDisconnect) {
      // 断开即暂停（默认开启）：立即停下并记录「因断连暂停」。
      // 该挂起只在路由回连（ready）时解除——绝不从扬声器自动续播
      // （I1/B2/B4/B6）。
      _cancelAutomaticResume();
      // 先暂停再恢复 duck 音量，避免拔耳机瞬间满音量爆音（B8）。
      unawaited(_enginePause(userInitiated: false));
      _session.setDucking(false);
      _guard.recordPause(PauseCause.disconnect, route);
      // B6：跨进程持久化，重启后的自启动流程不得在扬声器上恢复。
      _persistDisconnectPause(true);
      return;
    }
    // B7 修复：断连后的行为不再与「阻止打断」开关耦合。
    // 原实现里「阻止打断 + 关闭断开暂停」会完全忽略拔耳机，
    // 音乐从扬声器继续放；现在无论焦点策略如何都走暂停，
    // 仅在开启 autoResumeAfterInterruption 时按兼容旧行为恢复。
    final wasPlaying = audioPlayer.playing || _pendingPlayOrigin != null;
    unawaited(_enginePause(userInitiated: false));
    if (wasPlaying) {
      // 兼容旧行为：按打断语义记录，随后可恢复（含在扬声器上恢复，
      // 这是用户显式关闭「断开停止播放」后选择的行为）。
      _guard.recordPause(PauseCause.interruption, route);
      if (autoResumeAfterInterruption && currentSong != null) {
        _scheduleAutomaticResume(
          const Duration(milliseconds: 500),
          enabled: () => autoResumeAfterInterruption,
        );
      }
    }
  }

  /// 外部输出确认可用（重连/插入，经防抖确认）。
  ///
  /// 三件事（B4/B5）：
  /// 1. 解除断连挂起：断连暂停后的自动续播在此恢复资格；
  ///    deferred 的恢复（通话结束但 A2DP 未回等）也由这里唤醒重试；
  /// 2. 连接新设备自动播放：ready 已含 isOutput + 非 SCO-only 确认，
  ///    修复旧实现「设备出现≠路由生效/SCO 输入也触发」的缺陷；
  /// 3. 车机歌词公告：设备就绪后主动刷新（#161）。
  void _handleRouteReady(AudioRouteChange change) {
    debugPrint('[KA Music][gate] route ready -> ${change.snapshot.short}');
    final disconnectResolved = _guard.recordRouteReady(change.snapshot);
    debugPrint('[KA Music][gate] routeReady resolved=$disconnectResolved');

    // 断连恢复与新设备自动播放是两个独立开关，等待结束后仍要满足其一。
    bool enabled() =>
        !isRecognitionActive &&
        ((disconnectResolved && autoResumeAfterInterruption) ||
            (autoPlayOnDeviceConnected &&
                _guard.focus == InterruptionPhase.none));
    if (enabled() && currentSong != null && !audioPlayer.playing) {
      _scheduleAutomaticResume(
        const Duration(milliseconds: 300),
        enabled: enabled,
      );
    }

    // 车机刚建立连接时接收端可能尚未注册完成：先主动刷新一次，
    // 再延迟补发一次，避免第二次连接后一直收不到歌词（#161）。
    _announceBluetoothLyrics();
    _scheduleBluetoothLyricsAnnouncement();
  }

  /// 统一的引擎暂停出口：打上「本应用主动暂停」时间戳，
  /// 供 [_detectUnexpectedEnginePause] 区分系统被动暂停。
  Future<void> _enginePause({bool userInitiated = true}) async {
    _cancelNextPrebuffer();
    _lastSelfPauseAt = DateTime.now();
    await _audioHandler.pause(userInitiated: userInitiated);
  }

  /// 最近一次由本应用主动发起的暂停时间。
  DateTime? _lastSelfPauseAt;

  /// 引擎在无本应用暂停请求的情况下停止（真机实测 MIUI 拔蓝牙不发
  /// becomingNoisy、设备事件也可能缺席，AudioTrack 被系统直接停掉）。
  ///
  /// 处理：主动向系统做一次权威路由查询（getDevices），若已无外部
  /// 媒体输出，则按「断连暂停」归因——阻断后续一切自动/系统来源的
  /// 扬声器外放（B2/B3 的最后一道兜底）。
  Future<void> _detectUnexpectedEnginePause() async {
    // 自然播完不是断连：processingState 已到 completed 时直接忽略
    // （兜底 playerState 与 processingState 两条事件流的到达顺序）。
    if (audioPlayer.processingState == ProcessingState.completed) return;
    // 已有明确归因（用户暂停/断连/打断记录在先）时不覆盖。
    if (_guard.lastPause != null) return;
    // 我们自己刚发起的暂停（含其状态回调延迟到达）。
    final selfPauseAt = _lastSelfPauseAt;
    if (selfPauseAt != null &&
        DateTime.now().difference(selfPauseAt) < const Duration(seconds: 3)) {
      return;
    }
    // 暂停前的路由与播放意图：必须“外部输出 -> 无外部输出”才是断连。
    // 原本就在扬声器上被系统停掉，不能归因为断连（否则会误禁后续自动播放）。
    final routeBefore = _currentRouteSnapshot();
    final intentSerial = _playbackIntentSerial;
    debugPrint('[KA Music][gate] unexpected engine pause; probing route');
    final snapshot = await _session.refreshRoute();
    // 异步查询期间可能已开始新播放/自然播完/已有归因：放弃本次判定。
    if (intentSerial != _playbackIntentSerial ||
        audioPlayer.playing ||
        audioPlayer.processingState == ProcessingState.completed ||
        _guard.lastPause != null) {
      debugPrint('[KA Music][gate] pause probe superseded; skip');
      return;
    }
    final lostExternal =
        routeBefore.known &&
        routeBefore.hasExternalOutput &&
        snapshot.known &&
        !snapshot.hasExternalOutput;
    if (lostExternal) {
      debugPrint(
        '[KA Music][gate] route lost external output '
        '(${routeBefore.short} -> ${snapshot.short}) -> disconnect hold',
      );
      _cancelAutomaticResume();
      _guard.recordPause(PauseCause.disconnect, snapshot);
      _persistDisconnectPause(true);
    } else {
      debugPrint(
        '[KA Music][gate] unexpected pause, route=${routeBefore.short}'
        ' -> ${snapshot.short} (no action)',
      );
    }
  }

  void _cancelAutomaticResume() {
    _autoResumeTimer?.cancel();
    _autoResumeTimer = null;
    _activeSystemMediaIntent = null;
    _autoResumeSerial++;
    _playbackIntentSerial++;
  }

  /// 通知栏/锁屏/耳机键的暂停（经 handler 转发）：等同用户暂停，
  /// 阻断此后所有自动恢复。
  void _handleExternalPause() {
    _cancelAutomaticResume();
    _cancelNextPrebuffer();
    _guard.recordPause(PauseCause.user, _currentRouteSnapshot());
  }

  /// 用户显式播放入口的安全清理（I3/I4）。
  void _handleManualPlay() {
    _cancelAutomaticResume();
    // 清除断连/用户暂停挂起；焦点阶段若被永久抢占，由随后
    // handler.play 内的 setActive(true) 重新申请并恢复。
    _guard.recordUserPlay();
    _session.setDucking(false);
    _persistDisconnectPause(false);
  }

  bool? _persistedDisconnectPause;

  /// 持久化/清除「因断连暂停」标记（B6）。
  void _persistDisconnectPause(bool paused) {
    if (_persistedDisconnectPause == paused) return;
    _persistedDisconnectPause = paused;
    unawaited(
      SharedPreferences.getInstance()
          .then((prefs) => prefs.setBool(_disconnectPauseKey, paused))
          .catchError((Object error) {
            if (_persistedDisconnectPause == paused) {
              _persistedDisconnectPause = null;
            }
            debugPrint('[KA Music][gate] persist disconnect failed: $error');
            return false;
          }),
    );
  }

  /// 上次运行是否因耳机/蓝牙断开而暂停（用于启动时禁止自动播放）。
  static Future<bool> isPausedByDisconnect() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_disconnectPauseKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 当前媒体路由快照。
  AudioRouteSnapshot _currentRouteSnapshot() {
    return _session.currentRoute;
  }

  void _scheduleAutomaticResume(
    Duration delay, {
    required bool Function() enabled,
  }) {
    _autoResumeTimer?.cancel();
    final serial = ++_autoResumeSerial;
    final intentSerial = _playbackIntentSerial;
    _autoResumeTimer = Timer(delay, () async {
      await _audioSessionReady;
      if (serial != _autoResumeSerial ||
          !enabled() ||
          isRecognitionActive ||
          audioPlayer.playing ||
          isPreparing ||
          _isChangingSource ||
          currentSong == null) {
        return;
      }
      await _startPlayback(
        expectedIntent: intentSerial,
        origin: PlayOrigin.automatic,
      );
      if (serial == _autoResumeSerial &&
          audioPlayer.playing &&
          audioPlayer.processingState == ProcessingState.completed) {
        // 曲终瞬间恰逢通话/瞬时打断：焦点归还起播后状态仍停在 completed，补切下一首。
        _maybeHandleNativeCompletion();
      }
    });
  }

  Future<void> setAudioInterruptionEnabled(bool enabled) async {
    if (audioInterruptionEnabled == enabled) return;
    audioInterruptionEnabled = enabled;
    if (!enabled) _session.setDucking(false);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_audioInterruptionEnabledSettingKey, enabled);
    // 设置变更后立即重新配置 AudioSession，使新策略生效
    unawaited(_session.configure(enabled));
    notifyListeners();
  }

  Future<void> setAutoResumeAfterInterruption(bool enabled) async {
    if (autoResumeAfterInterruption == enabled) return;
    autoResumeAfterInterruption = enabled;
    // 关闭恢复时同时撤销仍在加载的旧音源，保留打断后新发起的手动播放。
    if (!enabled &&
        audioInterruptionEnabled &&
        _interruptedIntent == _playbackIntentSerial &&
        !audioPlayer.playing) {
      _cancelAutomaticResume();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoResumeAfterInterruptionSettingKey, enabled);
    notifyListeners();
  }

  Future<void> setDesktopLyricsEnabled(bool enabled) async {
    if (desktopLyricsEnabled == enabled) return;
    desktopLyricsEnabled = enabled;
    _desktopLyricsUserDismissed = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_desktopLyricsEnabledSettingKey, enabled);
    notifyListeners();

    if (enabled) {
      final hasPermission = await _desktopLyrics.checkPermission();
      if (!hasPermission) {
        desktopLyricsEnabled = false;
        await prefs.setBool(_desktopLyricsEnabledSettingKey, false);
        notifyListeners();
        await _desktopLyrics.requestPermission();
        return;
      }
      await _syncDesktopLyricsVisibility();
    } else {
      await _desktopLyrics.hide();
    }
  }

  bool get _shouldShowDesktopLyrics {
    return desktopLyricsEnabled &&
        (_desktopLyricsPreviewVisible ||
            (!_desktopLyricsUserDismissed &&
                currentSong != null &&
                (!_isAppForeground || DesktopLyricsService.showsInForeground)));
  }

  Future<void> _syncDesktopLyricsVisibility() async {
    final serial = ++_desktopLyricsSyncSerial;
    if (!_shouldShowDesktopLyrics) {
      await _desktopLyrics.hide();
      return;
    }

    final song = currentSong;
    if (song == null && !_desktopLyricsPreviewVisible) return;
    final lines = _desktopLines(activeLyricIndex);
    final shown = await _desktopLyrics.show(
      title: song?.title ?? 'KA Music 桌面歌词预览',
      artist: song?.artist ?? '',
      current: lines.current,
      next: lines.next,
      isPlaying: isPlaying,
    );
    // 后发的 show/hide 已接管窗口，旧请求不得关闭新窗口。
    if (!shown || serial != _desktopLyricsSyncSerial) return;
    if (_disposed || !_shouldShowDesktopLyrics) {
      await _desktopLyrics.hide();
      return;
    }
    _sendDesktopLyricsState();
  }

  void _sendDesktopLyricsState() {
    _syncDesktopLyrics();
    _syncDesktopPlayState();
    _syncDesktopKaraokeProgress(force: true);
  }

  ({String current, String next}) _desktopLines(int index) {
    if (lyrics.isEmpty) {
      return _desktopLyricsPreviewVisible
          ? (current: 'KA Music 桌面歌词样式预览', next: '调整字体、颜色与透明度实时生效')
          : (current: '', next: '');
    }
    final current = index.clamp(0, lyrics.length - 1);
    return (
      current: lyrics[current].text,
      next: current + 1 < lyrics.length ? lyrics[current + 1].text : '',
    );
  }

  void _syncDesktopLyrics([int? currentIndex]) {
    if (!_shouldShowDesktopLyrics) return;
    _lastDesktopLyricIndex = currentIndex ?? activeLyricIndex;
    final lines = _desktopLines(_lastDesktopLyricIndex);
    _desktopLyrics.updateLyrics(current: lines.current, next: lines.next);
  }

  void _syncDesktopPlayState() {
    if (!_shouldShowDesktopLyrics) return;
    _desktopLyrics.updatePlayState(isPlaying: isPlaying);
  }

  int _desktopLyricsSyncSerial = 0;
  int _lastDesktopLyricIndex = -1;
  int _lastKaraokeIndex = -1;
  DateTime? _lastKaraokeAnchorAt;
  Duration? _lastKaraokeAnchorPos;
  bool? _lastKaraokePlaying;
  int _lastSuperLyricIndex = -1;
  // 初始为 false：App 启动时通常处于暂停态，若初始为 true，
  // 首个 position tick 就会向系统发送一次无意义的 stop/playstate 广播。
  bool _lastSuperLyricPlaying = false;
  int _lastBluetoothLyricIndex = -1;
  bool _lastBluetoothPlaying = false;

  // 暂停时没有连续的位置事件，补偿变化与跳转完成也要刷新各输出。
  void _syncLyricsFromPosition({bool forceKaraoke = false}) {
    final position = lyrics.isEmpty ? Duration.zero : lyricPosition;
    final index = lyricIndexAt(lyrics, position);
    if (_shouldShowDesktopLyrics && index >= 0) {
      final lineChanged = index != _lastDesktopLyricIndex;
      if (lineChanged) {
        _syncDesktopLyrics(index);
      }
      _syncDesktopKaraokeProgress(
        currentPosition: position,
        currentIndex: index,
        force: forceKaraoke || lineChanged,
      );
    }
    _syncSuperLyricFromPosition(index);
    _syncBluetoothLyricsFromPosition(index);
  }

  void _syncSuperLyricFromPosition(int index) {
    if (currentSong == null) return;
    if (lyrics.isEmpty) {
      // 无歌词时若上一首/上一状态仍在展示系统歌词，立即发送 stop 清掉残留词。
      if (_lastSuperLyricPlaying) {
        _lastSuperLyricPlaying = false;
        _lastSuperLyricIndex = -1;
        unawaited(_superLyric.sendStop());
      }
      return;
    }
    // 行变化且正在播放 → 发歌词
    final lineChanged = isPlaying && (index != _lastSuperLyricIndex);
    // 从暂停切到播放 → 重新发送当前行
    final resumed = isPlaying && !_lastSuperLyricPlaying;
    if (lineChanged || resumed) {
      _lastSuperLyricIndex = index;
      _lastSuperLyricPlaying = true;
      final line = lyrics[index];
      final lineEndTime =
          line.time +
          (lyricDurationAt(lyrics, index, duration) ?? Duration.zero);
      unawaited(
        _superLyric.sendLyric(
          song: currentSong!,
          line: line,
          lineEndTime: lineEndTime,
        ),
      );
    } else if (!isPlaying && _lastSuperLyricPlaying) {
      // 切到暂停：发送 stop
      _lastSuperLyricPlaying = false;
      unawaited(_superLyric.sendStop());
    }
  }

  /// 位置流中的车载蓝牙歌词同步入口。
  void _syncBluetoothLyricsFromPosition([int? currentIndex]) {
    if (!bluetoothLyricsEnabled) return;
    if (currentSong == null) return;
    final index = currentIndex ?? activeLyricIndex;
    final lineChanged = index != _lastBluetoothLyricIndex;
    final playingChanged = isPlaying != _lastBluetoothPlaying;
    // 状态或行变化时推送
    if (lineChanged || playingChanged) {
      _pushBluetoothLyricForCurrentLine(
        index: index,
        forcePlayState: playingChanged,
      );
    }
  }

  /// 强制重新发布当前歌曲的 MediaSession 歌词与播放状态。
  ///
  /// 播放/暂停状态和歌词行缓存只能避免重复广播，无法覆盖以下场景：
  /// - 应用重启或恢复上次播放后，MediaSession 已被系统重建；
  /// - 车机断开后重新连接，接收端重新注册广播；
  /// - 用户重新打开「车载蓝牙歌词」开关。
  ///
  /// 这些场景必须忽略缓存，主动发送一次完整状态。
  void _announceBluetoothLyrics([int? index]) {
    if (!bluetoothLyricsEnabled || currentSong == null) return;
    _lastBluetoothLyricIndex = -1;
    _pushBluetoothLyricForCurrentLine(
      index: index,
      force: true,
      forcePlayState: true,
    );
  }

  /// 延迟补发歌词状态，等待车机端接收器完成注册。
  void _scheduleBluetoothLyricsAnnouncement({
    Duration delay = const Duration(milliseconds: 900),
  }) {
    if (!bluetoothLyricsEnabled || currentSong == null) return;
    _bluetoothAnnounceTimer?.cancel();
    _bluetoothAnnounceTimer = Timer(delay, _announceBluetoothLyrics);
  }

  /// 推送当前行歌词到车载蓝牙（MediaSession extras + 系统广播）。
  ///
  /// - [force]：忽略行/状态缓存直接发送一次（用于用户刚打开开关时）
  /// - [index]：当前歌词行索引，-1 表示无歌词；默认取 activeLyricIndex
  /// - [forcePlayState]：即使行未变也发送 playStateChanged 广播
  void _pushBluetoothLyricForCurrentLine({
    bool force = false,
    int? index,
    bool forcePlayState = false,
  }) {
    if (!bluetoothLyricsEnabled || currentSong == null) return;
    final song = currentSong!;
    if (!_matchesLoadedMediaSong(song)) return;
    final resolvedIndex = index ?? activeLyricIndex;
    // 行变化判定基准快照（下方 if/else 会更新 _lastBluetoothLyricIndex）
    final prevIndex = _lastBluetoothLyricIndex;

    final String lyricText;
    final String? translationText;
    final String? romanizationText;
    if (lyrics.isEmpty || resolvedIndex < 0) {
      lyricText = '';
      translationText = null;
      romanizationText = null;
      _lastBluetoothLyricIndex = -1;
    } else {
      final clampedIndex = resolvedIndex.clamp(0, lyrics.length - 1);
      final line = lyrics[clampedIndex];
      lyricText = line.text;
      translationText = line.translation;
      romanizationText = line.romanization;
      _lastBluetoothLyricIndex = clampedIndex;
    }

    _lastBluetoothPlaying = isPlaying;

    // 1. MediaSession extras 歌词字段（部分 App/Xposed 读取 MediaSession）
    _audioHandler.updateLyricMetadata(
      lyricText: lyricText.isEmpty ? null : lyricText,
      translationText: translationText,
      romanizationText: romanizationText,
    );

    // 2. 系统广播 + 各 App 自定义广播
    // 行变化判定必须用快照对比：不能用恒真的 lyricText.isNotEmpty，
    // 否则 lineChanged 恒真、forcePlayState 分支永远无法执行，
    // 播放/暂停状态广播会被静默吞掉。
    final trackDuration = _effectiveTrackDuration(song);
    final lineChanged = force || prevIndex != _lastBluetoothLyricIndex;
    if (lineChanged) {
      unawaited(
        _bluetoothLyrics.broadcastMetaChanged(
          title: song.title,
          artist: song.artist,
          album: song.albumName,
          lyric: lyricText,
          position: position,
          duration: trackDuration,
          playing: isPlaying,
          trackIndex: currentIndex,
          listSize: queue.length,
        ),
      );
    }
    // 播放/暂停状态变化独立发送，不依赖行是否变化。
    if (forcePlayState) {
      unawaited(
        _bluetoothLyrics.broadcastPlayStateChanged(
          title: song.title,
          artist: song.artist,
          album: song.albumName,
          position: position,
          duration: trackDuration,
          playing: isPlaying,
        ),
      );
    }
  }

  Duration _effectiveTrackDuration(Song song) {
    if (duration > Duration.zero) return duration;
    return song.duration ?? Duration.zero;
  }

  void _syncDesktopKaraokeProgress({
    Duration? currentPosition,
    int? currentIndex,
    bool force = false,
  }) {
    if (!DesktopLyricsService.supportsKaraokeProgress ||
        !_shouldShowDesktopLyrics ||
        lyrics.isEmpty) {
      return;
    }
    final pos = currentPosition ?? lyricPosition;
    final index = currentIndex ?? lyricIndexAt(lyrics, pos);
    if (index < 0 || index >= lyrics.length) return;
    final now = DateTime.now();
    if (!force &&
        index == _lastKaraokeIndex &&
        isPlaying == _lastKaraokePlaying &&
        _lastKaraokeAnchorAt != null &&
        _lastKaraokeAnchorPos != null) {
      final elapsed = isPlaying
          ? Duration(
              microseconds:
                  (now.difference(_lastKaraokeAnchorAt!).inMicroseconds *
                          playbackSpeed)
                      .round(),
            )
          : Duration.zero;
      final expected = _lastKaraokeAnchorPos! + elapsed;
      if ((pos - expected).abs() < const Duration(milliseconds: 250)) {
        return;
      }
    }
    final line = lyrics[index];
    final lineDuration = lyricDurationAt(lyrics, index, duration);
    final durationMs = lineDuration?.inMilliseconds ?? 0;
    if (durationMs <= 0 && line.words.isNotEmpty) return;
    final scaledDuration = durationMs > 0
        ? Duration(
            milliseconds: (durationMs / playbackSpeed).round().clamp(1, 600000),
          )
        : null;
    final elapsedMs = pos.inMilliseconds - line.time.inMilliseconds;
    _lastKaraokeIndex = index;
    _lastKaraokeAnchorAt = now;
    _lastKaraokeAnchorPos = pos;
    _lastKaraokePlaying = isPlaying;
    unawaited(
      _desktopLyrics.updateKaraokeProgress(
        progress: durationMs > 0
            ? (elapsedMs / durationMs).clamp(0.0, 1.0)
            : 1.0,
        lineDuration: scaledDuration,
        isPlaying: isPlaying,
      ),
    );
  }

  Future<void> updateDesktopLyricsSettings(
    DesktopLyricsSettings settings,
  ) async {
    desktopLyricsSettings = settings;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _desktopLyricsSettingsKey,
      jsonEncode(settings.toMap()),
    );
    notifyListeners();
    await _desktopLyrics.updateSettings(settings);
  }

  bool get isDesktopLyricsSupported => DesktopLyricsService.isSupportedPlatform;

  /// 是否支持悬浮窗样式/位置设置（macOS 状态栏歌词复用系统样式，不暴露无效浮窗配置）。
  bool get isDesktopLyricsStyleSupported =>
      isDesktopLyricsSupported &&
      !(!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);

  void setAppForeground(bool isForeground) {
    if (isForeground) {
      // 点开软件或切回前台时，重置用户本次临时关闭悬浮窗的标记，恢复自启动
      _desktopLyricsUserDismissed = false;
    }
    if (_isAppForeground == isForeground) return;
    _isAppForeground = isForeground;
    if (!isForeground) {
      if (!isPlaying) {
        _cancelNextPrebuffer();
      }
      // 退到后台时立刻落盘一次完整队列与未结算听歌统计（仅在状态由前转后时执行一次，
      // 避免 inactive -> hidden -> paused 连续触发三次全量序列化）。
      _queueSaveTimer?.cancel();
      if (_queueDirty) {
        unawaited(_persistQueueState());
      } else {
        _saveCurrentPosition();
      }
      if (_listenTimeStartedAt != null) {
        _collectListeningTime(paused: false);
        final account = _listeningAccount;
        if (account != null) unawaited(_persistPendingListenTime(account));
      }
      unawaited(_flushListenStats(immediate: true));
    }
    if (isForeground) {
      _superLyric.resetRetryBackoff();
      _listeningAccount?.failures = 0;
      _listeningAccount?.retryAfter = null;
      // 用户重新打开应用时，车机可能早已连接，不会再有 devicesStream 事件。
      _scheduleBluetoothLyricsAnnouncement(
        delay: const Duration(milliseconds: 300),
      );
    }
    if (desktopLyricsEnabled && !DesktopLyricsService.showsInForeground) {
      if (!_desktopLyricsPreviewVisible) {
        _desktopLyrics.setAppForeground(isForeground: isForeground);
      }
      unawaited(_syncDesktopLyricsVisibility());
    }
  }

  Future<void> setDesktopLyricsPreviewVisible(bool visible) async {
    if (_desktopLyricsPreviewVisible == visible) return;
    _desktopLyricsPreviewVisible = visible;
    if (visible) {
      _desktopLyricsUserDismissed = false;
    }
    await _syncDesktopLyricsVisibility();
  }

  Future<void> _handleDesktopLyricsVisibility({
    required bool visible,
    required bool userClosed,
  }) async {
    if (!userClosed) {
      // Android 启动服务与创建悬浮窗是异步的。窗口就绪后补发最新进度和歌词。
      if (visible && DesktopLyricsService.supportsKaraokeProgress) {
        if (_disposed || !_shouldShowDesktopLyrics) {
          await _desktopLyrics.hide();
        } else {
          _sendDesktopLyricsState();
        }
      }
      return;
    }
    if (DesktopLyricsService.showsInForeground) {
      // macOS 状态栏歌词菜单点击“关闭状态栏歌词”时直接关闭开关并补发 hide，
      // 防止在途 show 与窗口焦点切换竞态遗留孤儿 NSStatusItem。
      _desktopLyricsSyncSerial++;
      desktopLyricsEnabled = false;
      _desktopLyricsUserDismissed = false;
      _desktopLyricsPreviewVisible = false;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_desktopLyricsEnabledSettingKey, false);
      unawaited(_desktopLyrics.hide());
      notifyListeners();
      return;
    }
    // Android 桌面歌词悬浮窗点击“关闭”按钮：仅临时隐藏本次后台悬浮窗，
    // 不修改持久化设置开关 desktopLyricsEnabled，保证下次“点开软件自启动”。
    _desktopLyricsSyncSerial++;
    _desktopLyricsUserDismissed = true;
    _desktopLyricsPreviewVisible = false;
    notifyListeners();
  }

  Future<void> _handleDesktopLyricsLockChanged({
    required bool locked,
    required bool passthrough,
  }) async {
    final next = desktopLyricsSettings.copyWith(
      locked: locked,
      passthrough: locked ? true : passthrough,
    );
    desktopLyricsSettings = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_desktopLyricsSettingsKey, jsonEncode(next.toMap()));
    notifyListeners();
  }

  /// 获取用户是否在当前后台会话中临时关闭了桌面歌词
  bool get isDesktopLyricsUserDismissed => _desktopLyricsUserDismissed;

  Future<bool> checkDesktopLyricsPermission() =>
      _desktopLyrics.checkPermission();

  Future<void> requestDesktopLyricsPermission() =>
      _desktopLyrics.requestPermission();

  bool get isSleepTimerActive =>
      sleepTimerRemaining != null && sleepTimerRemaining! > Duration.zero;

  bool get isSleepFinishCurrentSong => _sleepFinishCurrentSong;
  bool get sleepFinishCurrentSongOption => _sleepFinishCurrentSongOption;

  /// Set a sleep timer that pauses playback immediately or after current song finishes when it expires.
  void setSleepTimer(Duration duration, {bool finishCurrentSong = false}) {
    _sleepFinishCurrentSongOption = finishCurrentSong;
    _sleepFinishCurrentSong = false;
    _sleepTimer?.cancel();
    _sleepTimerEnd = clock.now().add(duration);
    sleepTimerRemaining = duration;
    notifyListeners();

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final end = _sleepTimerEnd;
      if (end == null) return;
      final remaining = end.difference(clock.now());
      if (remaining <= Duration.zero) {
        if (_sleepFinishCurrentSongOption) {
          _sleepTimer?.cancel();
          _sleepTimer = null;
          _sleepTimerEnd = null;
          _sleepFinishCurrentSong = true;
          _cancelNextPrebuffer();
          sleepTimerRemaining = null;
          notifyListeners();
        } else {
          _executeSleepTimer();
        }
      } else {
        // 仅更新倒计时细粒度通道，避免每秒全量广播导致整应用与小部件重建。
        sleepTimerRemaining = remaining;
      }
    });
  }

  /// Set a sleep timer that finishes the current song, then stops.
  void setSleepTimerFinishSong(Duration duration) {
    setSleepTimer(duration, finishCurrentSong: true);
  }

  /// Update the sleep timer finish song option dynamically.
  void updateSleepTimerOption(bool finishCurrentSong) {
    if (_sleepTimer != null || _sleepFinishCurrentSong) {
      _sleepFinishCurrentSongOption = finishCurrentSong;
      // If the timer has already expired and is waiting for song to finish,
      // and they turn it OFF, we should stop immediately.
      if (!finishCurrentSong && _sleepFinishCurrentSong) {
        _executeSleepTimer();
      } else {
        notifyListeners();
      }
    }
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepFinishCurrentSong = false;
    _sleepFinishCurrentSongOption = false;
    sleepTimerRemaining = null;
    notifyListeners();
  }

  void _executeSleepTimer() {
    // 取链和焦点恢复都可能晚于定时结束。允许完成预载，但撤销此前的起播意图。
    _cancelAutomaticResume();
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepFinishCurrentSong = false;
    _sleepFinishCurrentSongOption = false;
    sleepTimerRemaining = null;
    _cancelNextPrebuffer();
    notifyListeners();
    // 睡眠定时到点：按完成语义记录，阻断其后一切自动恢复，不得覆盖成 PauseCause.user。
    _guard.recordPause(PauseCause.completion, _currentRouteSnapshot());
    unawaited(_enginePause(userInitiated: false));
  }

  Future<void> _restoreSettings() async {
    final prefs = await SharedPreferences.getInstance();
    addListeningTimeEnabled =
        prefs.getBool(_listenTimeSettingKey) ?? addListeningTimeEnabled;
    keepScreenOnEnabled =
        prefs.getBool(_keepScreenOnSettingKey) ?? keepScreenOnEnabled;
    lyricBlurEnabled = prefs.getBool(_lyricBlurSettingKey) ?? true;
    playerGameEnabled =
        prefs.getBool(_playerGameEnabledSettingKey) ?? playerGameEnabled;
    lyricOffsetMs = (prefs.getInt(_lyricOffsetSettingKey) ?? lyricOffsetMs)
        .clamp(-maxLyricOffsetMs, maxLyricOffsetMs);
    // 底部播放器收藏按钮固定展示（不再提供关闭开关）。
    showMiniPlayerFavorite = true;
    final savedQuality = prefs.getString(_audioQualitySettingKey);
    if (savedQuality != null) {
      audioQuality = AudioQuality.fromApiValue(savedQuality);
    }
    smartQualityEnabled =
        prefs.getBool(_smartQualitySettingKey) ?? smartQualityEnabled;
    adaptiveQualityEnabled =
        prefs.getBool(_adaptiveQualitySettingKey) ?? adaptiveQualityEnabled;
    // 旧版总开关关闭时，即使保存了蓝牙限制也不应重新生效。
    final limitBluetooth = prefs.getBool(_bluetoothLimitKey);
    allowLosslessOnBluetooth = limitBluetooth != null
        ? !limitBluetooth
        : !adaptiveQualityEnabled ||
              (prefs.getBool(_allowLosslessOnBluetoothSettingKey) ?? false);
    autoPlayOnStartupEnabled =
        prefs.getBool(_autoPlayOnStartupSettingKey) ?? autoPlayOnStartupEnabled;
    resumeLastPlaylistOnStartupEnabled =
        prefs.getBool(_resumeLastPlaylistOnStartupSettingKey) ??
        resumeLastPlaylistOnStartupEnabled;
    equalizerEnabled =
        prefs.getBool(_equalizerEnabledSettingKey) ?? equalizerEnabled;
    equalizerPresetName =
        prefs.getString(_equalizerPresetSettingKey) ?? equalizerPresetName;
    equalizerLevels = _restoreEqualizerLevels(
      prefs.getString(_equalizerLevelsSettingKey),
    );
    equalizerConfig = EqualizerConfig.fallback(equalizerLevels);
    equalizerLevels = _clampEqualizerLevels(equalizerLevels, equalizerConfig);
    bassBoostEnabled =
        prefs.getBool(_bassBoostEnabledSettingKey) ?? bassBoostEnabled;
    bassBoostStrength =
        prefs.getDouble(_bassBoostStrengthSettingKey) ?? bassBoostStrength;
    audioInterruptionEnabled =
        prefs.getBool(_audioInterruptionEnabledSettingKey) ??
        audioInterruptionEnabled;
    autoResumeAfterInterruption =
        prefs.getBool(_autoResumeAfterInterruptionSettingKey) ??
        autoResumeAfterInterruption;
    autoPlayOnDeviceConnected =
        prefs.getBool(_autoPlayOnDeviceConnectedSettingKey) ??
        autoPlayOnDeviceConnected;
    autoPauseOnDeviceDisconnect =
        prefs.getBool(_autoPauseOnDeviceDisconnectSettingKey) ??
        autoPauseOnDeviceDisconnect;
    volumeNormalizationEnabled =
        prefs.getBool(_volumeNormalizationEnabledSettingKey) ??
        volumeNormalizationEnabled;
    bluetoothLyricsEnabled =
        prefs.getBool(_bluetoothLyricsEnabledSettingKey) ??
        bluetoothLyricsEnabled;
    if (_disposed) return;
    _listenPrefs = prefs;
    _api.userId.addListener(_switchListeningAccount);
    _switchListeningAccount();
    bluetoothLyricsTitleSyncEnabled =
        prefs.getBool(_bluetoothLyricsTitleSyncSettingKey) ?? true;
    // 跨重启恢复断连挂起：磁盘标记必须进入内存闸门，否则「开机自启播放」
    // 与系统媒体入口会在扬声器上放行（B6 的跨重启语义）。
    final restoredDisconnectPause = prefs.getBool(_disconnectPauseKey) ?? false;
    _persistedDisconnectPause = restoredDisconnectPause;
    if (restoredDisconnectPause) {
      _guard.recordPause(PauseCause.disconnect, _currentRouteSnapshot());
      debugPrint('[KA Music][gate] restored disconnect hold from disk');
    }
    _audioHandler.setBluetoothLyricsTitleSync(
      bluetoothLyricsEnabled && bluetoothLyricsTitleSyncEnabled,
    );
    playbackSpeed = prefs.getDouble(_playbackSpeedSettingKey) ?? playbackSpeed;
    final savedVolume = prefs.getDouble(_playerVolumeSettingKey);
    final savedMuted = prefs.getBool(_playerMutedSettingKey);
    if (savedVolume != null) {
      final clamped = savedVolume.clamp(0.0, 1.0);
      if (clamped > 0.0001) {
        _volume = clamped;
      } else {
        // 兼容旧版将静音直接落盘为 0.0 的情况：保持静音，恢复安全默认基准音量。
        _volume = 0.2;
        _isMuted = savedMuted ?? true;
      }
    }
    if (savedMuted != null) {
      _isMuted = savedMuted;
    }
    volumeNotifier.value = volume;
    desktopLyricsEnabled =
        prefs.getBool(_desktopLyricsEnabledSettingKey) ?? desktopLyricsEnabled;
    final dlSettingsRaw = prefs.getString(_desktopLyricsSettingsKey);
    if (dlSettingsRaw != null && dlSettingsRaw.isNotEmpty) {
      try {
        final map = jsonDecode(dlSettingsRaw);
        if (map is Map<String, dynamic>) {
          desktopLyricsSettings = DesktopLyricsSettings.fromMap(map);
        }
      } catch (_) {}
    }
    unawaited(audioPlayer.setSpeed(playbackSpeed));
    if (savedVolume != null || savedMuted != null) {
      unawaited(_session.setUserVolume(volume));
    }
    if (desktopLyricsEnabled) {
      unawaited(_desktopLyrics.updateSettings(desktopLyricsSettings));
      unawaited(_syncDesktopLyricsVisibility());
    }
    _syncListeningTimeTracker();
    unawaited(_refreshEqualizerConfig());
    unawaited(_applyEqualizer());
    unawaited(_applyBassBoost());
    unawaited(_applyVolumeNormalization());
    notifyListeners();
    if (!_settingsRestored.isCompleted) {
      _settingsRestored.complete();
    }
  }

  List<int> _restoreEqualizerLevels(String? raw) {
    if (raw == null || raw.isEmpty) {
      return List<int>.of(_defaultEqualizerLevels);
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final levels = decoded
            .whereType<num>()
            .map((value) => value.round())
            .toList();
        if (levels.isNotEmpty) {
          return _levelsForBandCount(levels, _defaultEqualizerLevels.length);
        }
      }
    } catch (_) {}
    return List<int>.of(_defaultEqualizerLevels);
  }

  Future<void> _persistEqualizer() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_equalizerEnabledSettingKey, equalizerEnabled);
    await prefs.setString(_equalizerPresetSettingKey, equalizerPresetName);
    await prefs.setString(
      _equalizerLevelsSettingKey,
      jsonEncode(equalizerLevels),
    );
  }

  List<int> _clampEqualizerLevels(List<int> levels, EqualizerConfig config) {
    return [
      for (final level in levels)
        level.clamp(config.minMillibels, config.maxMillibels),
    ];
  }

  Future<void> _refreshEqualizerConfig() async {
    if (!isAudioEffectsSupported) {
      return;
    }
    final config = await _audioEffects.equalizerConfig(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
    );
    if (config == null || config.bands.isEmpty) {
      return;
    }
    equalizerConfig = config;
    final resized = equalizerLevels.length != config.bands.length
        ? _levelsForBandCount(equalizerLevels, config.bands.length)
        : equalizerLevels;
    final clamped = _clampEqualizerLevels(resized, config);
    if (!listEquals(equalizerLevels, clamped)) {
      equalizerLevels = clamped;
      unawaited(_persistEqualizer());
    }
    notifyListeners();
  }

  Future<void> _applyEqualizer() async {
    if (!isAudioEffectsSupported) {
      return;
    }
    await _audioEffects.configureEqualizer(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
      enabled: equalizerEnabled,
      levels: equalizerLevels,
    );
  }

  Future<void> _applyBassBoost() async {
    if (!isBassBoostSupported) {
      return;
    }

    await _audioEffects.configureBassBoost(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
      enabled: bassBoostEnabled,
      strength: bassBoostStrength,
    );
  }

  Future<bool> _applyVolumeNormalization() async {
    if (!isAudioEffectsSupported) {
      return false;
    }

    return _audioEffects.configureVolumeNormalization(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
      enabled: volumeNormalizationEnabled,
    );
  }

  void _switchListeningAccount() {
    final user = _api.userId.value;
    // 切号时立即分隔仍在播放的这段时间，设备本地统计连续累计。
    _collectListeningTime(paused: false);
    final previous = _listeningAccount;
    if (previous != null) unawaited(_persistPendingListenTime(previous));
    _listeningRevision++;
    if (user == null) {
      _listeningAccount = null;
      return;
    }
    _listeningAccount = _listeningAccounts.putIfAbsent(user, () {
      // 旧全局键没有归属，不能把它计入下一个登录的账号。
      final key = '$_pendingListenTimeKey.$user';
      final ms = _listenPrefs.getInt(key) ?? 0;
      return _ListeningAccount(key, Duration(milliseconds: math.max(0, ms)));
    });
  }

  void _syncListeningTimeTracker() {
    final shouldTrack =
        addListeningTimeEnabled && isPlaying && currentSong != null;
    if (shouldTrack) {
      _listenTimeStartedAt ??= listeningTimeNow();
      _listenTimeTimer ??= Timer.periodic(
        _listenTimeCheckInterval,
        (_) => unawaited(_onListenTimeTick()),
      );
      return;
    }

    _pauseListeningTimeTracker();
  }

  /// 每 15 秒一次：内存合并累计本地统计（按 60 秒窗口批量落盘），并按 5 分钟周期向服务端上报。
  Future<void> _onListenTimeTick() async {
    _collectListeningTime(paused: false);
    await _flushListenStats(immediate: false);
    await _maybeReportListeningTime();
  }

  void _collectListeningTime({required bool paused}) {
    final startedAt = _listenTimeStartedAt;
    if (startedAt == null) return;
    final now = listeningTimeNow();
    _listenTimeStartedAt = paused ? null : now;
    final elapsed = now.difference(startedAt);
    if (elapsed <= Duration.zero) return;
    _pendingLocalListenTime += elapsed;
    final account = _listeningAccount;
    if (account != null) account.pending += elapsed;
  }

  void _pauseListeningTimeTracker() {
    if (_listenTimeStartedAt != null) {
      _collectListeningTime(paused: true);
      final account = _listeningAccount;
      if (account != null) unawaited(_persistPendingListenTime(account));
      // 暂停/切歌时立刻把已听时长结进本地统计，避免只听了十几秒就退出
      // 导致这段时间完全没有被记录。
      unawaited(_flushListenStats(immediate: true));
    } else if (_statsService.pendingListenTime > Duration.zero) {
      unawaited(_flushListenStats(immediate: true));
    }
    _listenTimeTimer?.cancel();
    _listenTimeTimer = null;
  }

  /// 把尚未计入本地统计的听歌时长增量写入统计。
  ///
  /// 与服务端上报完全解耦：接口失败、未登录、离线播放都不影响本地统计。
  /// 周期性 15s tick 以 `immediate: false` 合并缓冲，暂停/切歌/退后台/销毁时立刻落盘。
  Future<void> _flushListenStats({bool immediate = false}) async {
    // 清空期间先累计，避免把清空前的重试量排到删除操作之后写回。
    if (_clearingPlaybackStats != null) return;
    final delta = _pendingLocalListenTime;
    if (delta >= const Duration(seconds: 1)) {
      _pendingLocalListenTime = Duration.zero;
      try {
        await _statsService.addListenTime(delta, immediate: immediate);
      } catch (_) {
        // 等待写盘时可能已经暂停或再次结算，合并重试，不能覆盖新时段。
        _pendingLocalListenTime += delta;
      }
      return;
    }
    if (immediate) {
      try {
        await _statsService.flush();
      } catch (_) {}
    }
  }

  void _resetListeningTimeTracker() {
    _listenTimeStartedAt = null;
    _pendingLocalListenTime = Duration.zero;
    _listeningRevision++;
    final account = _listeningAccount;
    if (account != null) {
      account.pending = Duration.zero;
      account.gradeSeconds = 0;
      account.failures = 0;
      account.retryAfter = null;
      unawaited(_persistPendingListenTime(account));
    }
    _listenTimeTimer?.cancel();
    _listenTimeTimer = null;
  }

  Future<void> _persistPendingListenTime(_ListeningAccount account) async {
    try {
      final ms = account.pending.inMilliseconds;
      if (ms > 0) {
        await _listenPrefs.setInt(account.key, ms);
      } else {
        await _listenPrefs.remove(account.key);
      }
    } catch (error) {
      debugPrint('[KA Music][listen-time] persist pending failed: $error');
    }
  }

  Future<void> _maybeReportListeningTime() async {
    final account = _listeningAccount;
    if (account == null ||
        account.reporting ||
        !addListeningTimeEnabled ||
        account.pending < listenTimeReportInterval) {
      return;
    }
    final retryAfter = account.retryAfter;
    if (retryAfter != null && listeningTimeNow().isBefore(retryAfter)) return;

    final revision = _listeningRevision;
    account.reporting = true;
    try {
      final serverSeconds = await _api.listeningGradeSeconds();
      // 查询期间退出或切换账号，不能携带旧基线发起下一次写入。
      if (_disposed ||
          revision != _listeningRevision ||
          !addListeningTimeEnabled) {
        return;
      }
      if (serverSeconds == null) throw StateError('听歌等级基线无效');
      final baseline = math.max(serverSeconds, account.gradeSeconds);
      final accepted = await _api.reportListeningTime(
        baselineSeconds: baseline,
        deltaSeconds: listenTimeReportInterval.inSeconds,
      );
      if (!accepted) throw StateError('听歌等级时长上报被服务端拒绝');
      account.failures = 0;
      account.retryAfter = null;
      account.gradeSeconds = baseline + listenTimeReportInterval.inSeconds;
      if (account.pending >= listenTimeReportInterval) {
        account.pending -= listenTimeReportInterval;
        await _persistPendingListenTime(account);
      }
    } catch (error) {
      if (revision != _listeningRevision) return;
      final idx = account.failures.clamp(
        0,
        _listenReportBackoffDelays.length - 1,
      );
      account.retryAfter = listeningTimeNow().add(
        _listenReportBackoffDelays[idx],
      );
      account.failures++;
      debugPrint('[KA Music][listen-time] report failed: $error');
    } finally {
      account.reporting = false;
    }
  }

  void _schedulePlayCache(
    Song song,
    AudioQuality quality,
    String networkUrl, {
    PlaybackCapture? capture,
  }) {
    _playCacheTimer?.cancel();
    if (currentActualQualityLabel.isNotEmpty) {
      unawaited(capture?.discard());
      return;
    }
    _playCacheTimer = Timer(const Duration(seconds: 15), () {
      final downloads = downloadController;
      if (downloads == null || currentSong?.hash != song.hash || !isPlaying) {
        unawaited(capture?.discard());
        return;
      }
      unawaited(
        capture == null
            ? downloads.cacheForPlayback(song, quality, networkUrl)
            : downloads.publishPlaybackCapture(capture),
      );
    });
  }

  Future<void> _loadNextPersonalFmBatch(PlayOrigin origin) async {
    final current = currentSong;
    if (!_isPersonalFmActive || current == null || _isLoadingPersonalFm) return;
    final song = _order.anchor < 0 ? current : _order.source[_order.anchor];
    final isOverplay =
        origin == PlayOrigin.automatic || origin == PlayOrigin.trackTransition;
    _isLoadingPersonalFm = true;
    final requestSerial = ++_personalFmRequestSerial;
    final intentSerial = _playbackIntentSerial;
    final selection = _explicitSelectionSerial;
    errorMessage = null;
    notifyListeners();
    try {
      var incoming = _order.selected?.temporary == true
          ? await _api.personalFm()
          : await _api.personalFm(
              hash: song.hash.isEmpty ? null : song.hash,
              songId: song.id.isEmpty ? null : song.id,
              playtime: smoothPosition.inSeconds,
              isOverplay: isOverplay,
            );
      if (requestSerial != _personalFmRequestSerial ||
          intentSerial != _playbackIntentSerial ||
          selection != _explicitSelectionSerial) {
        return;
      }
      if (!_isPersonalFmActive || currentSong != current) {
        return;
      }

      var additions = _personalFmAdditions(incoming, current);
      if (additions.isEmpty && !_order.hasPriority) {
        incoming = await _api.personalFm();
        if (requestSerial != _personalFmRequestSerial ||
            intentSerial != _playbackIntentSerial ||
            selection != _explicitSelectionSerial ||
            !_isPersonalFmActive ||
            currentSong != current) {
          return;
        }
        additions = _personalFmAdditions(incoming, current);
      }
      if (additions.isEmpty && !_order.hasPriority) {
        errorMessage = '私人 FM 暂时没有新的推荐歌曲';
        return;
      }

      if (additions.isNotEmpty) {
        _order.replaceSource([..._order.source, ...additions], shuffle: false);
      }
      // 续杯期间也可能产生点播。保留已取回的推荐，仍按统一优先级选择。
      final step = _order.next(shuffle: false, fm: true);
      if (step != null) await _playStep(step, origin);
    } catch (error) {
      if (requestSerial == _personalFmRequestSerial &&
          intentSerial == _playbackIntentSerial &&
          selection == _explicitSelectionSerial) {
        if (_order.hasPriority) {
          await _playStep(_order.next(shuffle: false, fm: true)!, origin);
          return;
        }
        errorMessage = error.toString();
      }
    } finally {
      if (requestSerial == _personalFmRequestSerial) {
        _isLoadingPersonalFm = false;
        notifyListeners();
      }
    }
  }

  List<Song> _personalFmAdditions(List<Song> incoming, Song current) {
    return incoming
        .where((song) => !song.matchesPlaybackTrack(current))
        .take(5)
        .toList();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_lastSuperLyricPlaying) unawaited(_superLyric.sendStop());
    _api.userId.removeListener(_onFmAccountChanged);
    _api.userId.removeListener(_switchListeningAccount);
    // 让仍在解析播放地址或等待切换音源的请求立即失效，避免销毁后继续更新状态。
    _playRequestSerial++;
    _personalFmRequestSerial++;
    _queueRebuildSerial++;
    _invalidatePrebufferPlan();
    unawaited(_prebuffer.dispose());
    _cancelAutomaticResume();
    _pauseListeningTimeTracker();
    unawaited(_statsService.dispose());
    _stopPositionSaving();
    _queueSaveTimer?.cancel();
    _playCacheTimer?.cancel();
    _bluetoothAnnounceTimer?.cancel();
    _sleepTimer?.cancel();
    _positionSub.cancel();
    _durationSub.cancel();
    _stateSub.cancel();
    _processingStateSub.cancel();
    _androidAudioSessionSub.cancel();
    _session.dispose();
    _completionFallbackTimer?.cancel();
    unawaited(
      _audioEffects.configureEqualizer(
        audioSessionId:
            _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
        enabled: false,
        levels: equalizerLevels,
      ),
    );
    unawaited(
      _audioEffects.configureBassBoost(
        audioSessionId:
            _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
        enabled: false,
        strength: bassBoostStrength,
      ),
    );
    unawaited(
      _audioEffects.configureVolumeNormalization(
        audioSessionId:
            _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
        enabled: false,
      ),
    );
    _audioHandler.detachTransportControls();
    _desktopLyrics.setVisibilityChangedHandler(null);
    _desktopLyrics.setLockChangedHandler(null);
    unawaited(_audioHandler.close());
    unawaited(_desktopLyrics.hide());
    positionNotifier.dispose();
    playbackTrackNotifier.dispose();
    sleepTimerRemainingNotifier.dispose();
    volumeNotifier.dispose();
    audioEffectsRevisionNotifier.dispose();
    super.dispose();
  }

  void _setPositionBase(Duration value, {required bool playing}) {
    final clamped = _clampPosition(value);
    position = clamped;
    positionNotifier.value = clamped;
    _positionClock
      ..stop()
      ..reset();
    if (playing) {
      _positionClock.start();
    }
  }

  Duration _clampPosition(Duration value) {
    if (value < Duration.zero) {
      return Duration.zero;
    }
    if (duration > Duration.zero && value > duration) {
      return duration;
    }
    return value;
  }

  List<int> _levelsForBandCount(List<int> source, int count) {
    if (count <= 0) {
      return const [];
    }
    if (source.length == count) {
      return List<int>.of(source);
    }
    if (source.length == 1) {
      return List<int>.filled(count, source.first);
    }

    return [
      for (var index = 0; index < count; index++)
        source[((index / math.max(1, count - 1)) * (source.length - 1))
            .round()],
    ];
  }

  // ===== 播放队列持久化 =====

  int _queueStateVersion = 1;
  int _persistedQueueVersion = 0;
  Song? _lastPersistedSong;
  String? _lastSavedPositionPayload;

  bool get _queueDirty =>
      _persistedQueueVersion != _queueStateVersion ||
      !identical(currentSong, _lastPersistedSong);

  /// 保存播放队列状态到本地存储（防抖 500ms）。
  void _saveQueueState() {
    _queueStateVersion++;
    _queueSaveTimer?.cancel();
    _queueSaveTimer = Timer(
      const Duration(milliseconds: _queueSaveDebounceMs),
      () => _persistQueueState(),
    );
  }

  final _stateStore = PlaybackStateStore();

  Future<void> _persistQueueState() async {
    final version = _queueStateVersion;
    final song = currentSong;
    final savedToFile = await _stateStore.writeQueue(
      mode: playbackMode,
      song: song,
      queue: _order.source,
      origin: _queueOrigin,
      navigation: {
        ..._order.snapshot(),
        'fm': _isPersonalFmActive,
        if (_isPersonalFmActive) 'fmAccountId': _fmAccountId,
      },
    );
    if (!savedToFile) return;
    if (_queueStateVersion == version && identical(currentSong, song)) {
      _persistedQueueVersion = version;
      _lastPersistedSong = song;
    }

    // 快照写完后再读取引擎进度，未加载的恢复歌曲不能被 0 覆盖。
    final record = _buildPositionRecord();
    if (record != null) {
      if (record != _lastSavedPositionPayload) {
        final wrote = await _stateStore.writePosition(record);
        if (wrote) _lastSavedPositionPayload = record;
      }
    } else if (song == null && _audioHandler.loadedSong == null) {
      _lastSavedPositionPayload = null;
      await _stateStore.clearPosition();
    }
    await _stateStore.finishQueueMigration();
  }

  /// 按播放态同步定时保存进度：仅在真实播放中运行 5 秒定时器，暂停/空闲即停。
  void _syncPositionSaving() {
    if (_disposed) return;
    if (isPlaying) {
      if (_positionSaveTimer == null) {
        _startPositionSaving();
      }
    } else {
      _stopPositionSaving();
    }
  }

  /// 启动定时保存播放进度（每 5 秒）。
  void _startPositionSaving() {
    _positionSaveTimer?.cancel();
    _positionSaveTimer = Timer.periodic(_positionSaveInterval, (_) {
      if (!isPlaying) {
        _stopPositionSaving();
        return;
      }
      _saveCurrentPosition();
    });
  }

  /// 保存当前播放进度。
  ///
  /// 进度必须与歌曲绑定（hash + 毫秒）一起存：只存毫秒的话，切歌与写盘
  /// 交错时会把这个位置错配到下一首歌上，重进软件就跳到错误位置。
  void _saveCurrentPosition() {
    final payload = _buildPositionRecord();
    if (payload == null || payload == _lastSavedPositionPayload) return;
    _lastSavedPositionPayload = payload;
    unawaited(
      _stateStore.writePosition(payload).then((wrote) {
        if (!wrote && _lastSavedPositionPayload == payload) {
          _lastSavedPositionPayload = null;
        }
      }),
    );
  }

  /// 生成要落盘的进度记录；null 表示保持磁盘原值不改写。
  String? _buildPositionRecord() {
    final loaded = _audioHandler.loadedSong;
    final loadedHash = loaded?.hash.isNotEmpty == true ? loaded!.hash : null;
    return resolvePositionRecord(
      currentSongHash: currentSong?.hash,
      loadedSongHash: loadedHash,
      playerPosition: audioPlayer.position,
      pendingResume: _resumePosition,
    );
  }

  /// 停止定时保存播放进度。
  void _stopPositionSaving() {
    _positionSaveTimer?.cancel();
    _positionSaveTimer = null;
  }

  /// 同步保存当前播放状态（用于 dispose 时紧急保存）。
  void persistCurrentStateSync() {
    if (_queueDirty) {
      unawaited(_persistQueueState());
    } else {
      _saveCurrentPosition();
    }
  }

  /// 用服务端「继续播放」列表填充队列并定位到第一首（不自动播放）。
  void restoreFromServerQueue(List<Song> songs) {
    if (songs.isEmpty || currentSong != null || !canStartAutomatically) {
      return;
    }
    _replaceSource(List.of(songs), null);
    _order.select(_order.normal(songs.first));
    currentSong = songs.first;
    position = Duration.zero;
    positionNotifier.value = Duration.zero;
    // 服务端「继续播放」不提供精确到毫秒的进度，清掉本地待恢复值，
    // 避免把上一次本地记录的进度套到这首歌上。
    _resumePosition = null;
    notifyListeners();
    if (DesktopLyricsService.showsInForeground) {
      unawaited(_syncDesktopLyricsVisibility());
    }
  }

  /// 从本地存储恢复播放队列、当前歌曲和播放进度。
  Future<bool> restoreQueueState() async {
    bool superseded() =>
        _queueEditSerial != 0 ||
        _playAttemptSerial != 0 ||
        _playRequestSerial != 0 ||
        _isLoadingPersonalFm;
    if (superseded()) return false;
    final snapshot = await _stateStore.readQueue();
    final restoredQueue = snapshot.queue;
    final restoredSong = snapshot.song;
    final restoredOrigin = snapshot.origin;

    // 快照和进度读完再一起应用，避免旧队列覆盖读取期间用户点选的新歌。
    if (superseded()) return false;
    final target = restoredSong != null && restoredSong.hash.isNotEmpty
        ? restoredSong
        : restoredQueue.firstOrNull ?? currentSong;
    final savedPosition = await _stateStore.readPosition(target?.hash);
    if (superseded()) return false;

    playbackMode = snapshot.mode ?? playbackMode;

    if (target != null) {
      if (snapshot.navigation['fm'] == true) {
        final user = _api.userId.value;
        if (snapshot.navigation['fmAccountId'] != user) return true;
        // 旧快照和当前身份均无 ID 时仅展示原队列，禁止预载、起播、续杯。
        // 第一次确认账号即退出旧模式，不能把推荐直接归给新登录的用户。
        _fmAccountId = user;
        _personalFmMode = user == null
            ? _PersonalFmMode.awaitingAccount
            : _PersonalFmMode.active;
      }
      _order.restore(
        restoredQueue,
        target,
        snapshot.navigation,
        shuffle: _shuffle,
      );
      _cancelNextPrebuffer();
      currentSong = _order.selected!.song;
    }

    if (savedPosition != null && savedPosition > Duration.zero) {
      position = savedPosition;
      positionNotifier.value = position;
      _resumePosition = savedPosition;
    } else {
      position = Duration.zero;
      positionNotifier.value = Duration.zero;
      _resumePosition = null;
    }

    _queueOrigin = restoredOrigin;
    if (snapshot.fromFile) {
      _persistedQueueVersion = _queueStateVersion;
      _lastPersistedSong = currentSong;
    }
    notifyListeners();
    if (DesktopLyricsService.showsInForeground && currentSong != null) {
      unawaited(_syncDesktopLyricsVisibility());
    }

    if (snapshot.fromFile) await _stateStore.finishQueueMigration();
    if (superseded()) return false;
    // 队列残缺（只剩一首或为空）时按来源补全，保证能继续切歌。
    // 放在 notifyListeners 之后：界面先用已恢复内容渲染，补全后台完成。
    if (restoredOrigin != null && _order.source.length <= 1) {
      unawaited(_rebuildQueueFromOrigin());
    }
    return true;
  }

  /// 按记忆的队列来源重新拉取完整歌单/专辑，并用它替换当前队列。
  ///
  /// 只在队列明显残缺时触发；当前歌曲不在新队列里就补到队尾，
  /// 避免 currentIndex 变成 -1 导致「下一首」原地不动。
  Future<void> _rebuildQueueFromOrigin() async {
    final origin = _queueOrigin;
    if (origin == null || _order.source.isEmpty) return;
    final rebuildSerial = ++_queueRebuildSerial;
    final original = _order.source;
    try {
      final songs = await _fetchOriginSongs(origin);
      if (rebuildSerial != _queueRebuildSerial ||
          _queueOrigin != origin ||
          songs.isEmpty ||
          !identical(original, _order.source)) {
        return;
      }
      final rebuilt = List.of(songs);
      if (trackIndex(rebuilt, original.first) < 0) rebuilt.add(original.first);
      await replaceQueueIfMatches(expectedQueue: original, newQueue: rebuilt);
    } catch (_) {
      // 重建失败保持已恢复的队列，用户重新点歌单也能恢复
    }
  }

  /// 按队列来源拉取完整歌曲列表（歌单 / 专辑 / 排行榜）。
  Future<List<Song>> _fetchOriginSongs(QueueOrigin origin) async {
    if (origin.isRank) {
      final page = await _api.rankSongs(origin.id, pageSize: 500);
      return page.songs;
    }
    return origin.isAlbum
        ? _api.albumSongs(origin.id, pageSize: 5000)
        : _api.playlistSongs(origin.id, fetchAll: true);
  }

  /// 在恢复队列后加载并准备播放当前歌曲（默认不自动播放，仅预加载）。
  ///
  /// [autoPlay] 为 true 时（“恢复上次播放列表”开机模式）加载完成后立即播放；
  /// 是否真的允许出声由统一闸门决定：冷启动恢复的断连挂起会在扬声器上
  /// 推迟自动起播，路由已回到外部设备时则正常恢复。
  Future<void> prepareRestoredSong({
    bool autoPlay = false,
    Song? expectedSong,
  }) async {
    final attempt = _playAttemptSerial;
    await _settingsRestored.future;
    if (attempt != _playAttemptSerial || !_fmAccountValid) return;
    final song = expectedSong ?? currentSong;
    if (song == null ||
        (expectedSong != null && !identical(currentSong, expectedSong))) {
      return;
    }
    final requestSerial = _beginSourceChange(
      playOrigin: autoPlay ? PlayOrigin.automatic : null,
    );
    debugPrint(
      '[KA Music][playback] restore-request=$requestSerial begin '
      'autoPlay=$autoPlay',
    );
    climax = null;
    unawaited(_loadClimax(song));
    final lyricSession = _startLyricSession(song);

    // 在加载前保存恢复的进度（loadSong 会重置 position 为 0）。
    // 优先用磁盘上待应用的进度，其次才是内存中的 position。
    final restoredPosition = _resumePosition ?? position;
    notifyListeners();

    try {
      String url;
      AudioQuality? loadedQuality;
      PlayUrl? resolved;
      final requestedQuality = audioQuality;
      var plannedQuality = requestedQuality;
      var local = await downloadController?.localPathFor(
        song,
        requestedQuality,
        restoring: true,
      );
      if (requestSerial != _playRequestSerial) return;
      if (local == null && song.source != SongSource.local) {
        plannedQuality = (await _decideQuality(requestedQuality)).effective;
        if (requestSerial != _playRequestSerial) return;
        if (plannedQuality != requestedQuality) {
          local = await downloadController?.localPathFor(
            song,
            plannedQuality,
            restoring: true,
          );
          if (requestSerial != _playRequestSerial) return;
        }
      }
      final download = _matchingDownload(song, local);
      if (local != null) {
        url = local;
        loadedQuality = song.source == SongSource.local ? null : plannedQuality;
      } else if (song.source == SongSource.local) {
        if (_requiresLocalFilePreflight(song) &&
            !await File(song.id).exists()) {
          throw FileSystemException('本地音频文件不存在或已移动', song.id);
        }
        url = song.id;
        loadedQuality = null;
      } else {
        final (playUrl, resolvedQuality) = await _resolvePlayUrl(
          song,
          requestSerial,
          plannedQuality: plannedQuality,
        );
        if (requestSerial != _playRequestSerial) return;
        if (playUrl.url.isEmpty) return;
        url = playUrl.url;
        loadedQuality = resolvedQuality;
        resolved = playUrl;
      }

      // 恢复音源与用户主动点歌共用同一串行队列。覆盖安装后，
      // 此预加载可能与“播放全部”同时发生；旧恢复请求一旦失效，
      // 不得再覆盖用户新选择的音源或播放状态。
      await _serializeSourceChange(() async {
        if (requestSerial != _playRequestSerial) return;
        _prebuffer.releaseActive();
        await _loadSongIntoHandler(
          song: song,
          url: url,
          requestSerial: requestSerial,
          targetPosition: restoredPosition,
        );
        if (requestSerial != _playRequestSerial) return;
        _isCurrentTrackNetworkStream =
            local == null && song.source != SongSource.local;
        _loadedLyricSessionSerial = lyricSession;
        _recordLoadedQuality(loadedQuality, download, resolved);
        notifyListeners();

        await _applyLoadedPosition(requestSerial);
        if (requestSerial != _playRequestSerial) return;

        _commitPendingLyrics(song, lyricSession);
        notifyListeners();
        _syncLoadedLyricsOutputs(song, expectedLyricSession: lyricSession);
        _syncPositionSaving();
        await _session.setSwitchMuted(false);
        if (requestSerial != _playRequestSerial) return;
        await _startPendingPlayback(requestSerial);
      });
    } catch (e) {
      if (requestSerial == _playRequestSerial) {
        debugPrint('[KA Music] Failed to prepare restored song: $e');
      }
    } finally {
      _finishSourceChange(requestSerial);
    }
  }
}
