import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/shuffle_cycle.dart';
import '../models/music_models.dart';
import '../services/audio_effects_service.dart';
import '../services/cache_service.dart';
import '../services/cover_service.dart';
import '../services/desktop_lyrics_service.dart';
import '../services/file_cache_store.dart';
import '../services/music_api.dart';
import '../services/network_probe.dart';
import '../services/local_lyrics_service.dart';
import '../services/quality_policy.dart';
import '../services/url_warm_cache.dart';
import '../services/music_audio_handler.dart';
import '../services/audio_route_monitor.dart';
import '../services/playback_guard.dart';
import '../services/bluetooth_lyrics_service.dart';
import '../services/playback_history_service.dart';
import '../services/playback_stats_service.dart';
import '../services/super_lyric_service.dart';
import '../services/netease_image_provider.dart';
import 'download_controller.dart';
import 'local_music_controller.dart';

enum PlaybackMode { playlistLoop, shuffle, singleLoop }

/// 播放队列的来源（歌单 / 专辑）。
///
/// 只持久化队列本身不够：进程被系统回收时快照可能缺失或残缺，重启后队列
/// 退化成单曲，点「下一首」看起来毫无反应。记住来源后，恢复时发现队列
/// 不完整就能按来源重新拉一遍，保证切歌始终在原来的歌单里进行。
class QueueOrigin {
  const QueueOrigin({required this.kind, required this.id, this.title});

  const QueueOrigin.playlist({required String id, String? title})
    : this(kind: 'playlist', id: id, title: title);

  const QueueOrigin.album({required String id, String? title})
    : this(kind: 'album', id: id, title: title);

  /// 排行榜来源：重启后可重新拉取整榜，保证「下一首」仍在榜内。
  const QueueOrigin.rank({required String id, String? title})
    : this(kind: 'rank', id: id, title: title);

  final String kind;
  final String id;
  final String? title;

  bool get isAlbum => kind == 'album';

  bool get isRank => kind == 'rank';

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'id': id,
    if (title != null) 'title': title,
  };

  static QueueOrigin? fromJson(Object? value) {
    if (value is! Map) return null;
    final map = asMap(value);
    final kind = asString(map['kind']);
    final id = asString(map['id']);
    if (kind == null || id == null || id.isEmpty) return null;
    return QueueOrigin(kind: kind, id: id, title: asString(map['title']));
  }
}

/// 解析磁盘上保存的播放进度。
///
/// 新格式是 `{"hash": "...", "ms": 12345}`，只有 hash 与 [songHash] 一致
/// 才采用，避免把上一首的位置套到新歌上；旧格式是纯 int 毫秒值，直接兼容。
/// 返回 null 表示没有可用进度。
Duration? parseSavedPosition(Object? raw, String? songHash) {
  if (raw is int) {
    return raw > 0 ? Duration(milliseconds: raw) : null;
  }
  if (raw is! String || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return null;
    final hash = asString(decoded['hash']);
    final ms = asInt(decoded['ms']);
    if (ms == null || ms <= 0) return null;
    if (songHash != null && songHash.isNotEmpty && hash != songHash) {
      return null;
    }
    return Duration(milliseconds: ms);
  } catch (_) {
    return null;
  }
}

/// 生成要落盘的播放进度记录（JSON 字符串）。
///
/// 返回 `null` 表示「保持磁盘上已有记录不变，不要改写」。
///
/// 恢复播放后音源还没加载完成时，[loadedSongHash] 为空，此时
/// [playerPosition] 通常是 0（恢复进度还没 seek 到引擎上）。若照写，退到后台
/// 的立即落盘就会把磁盘里恢复出来的进度（例如 120 秒）抹成 0。
/// 因此：音源已加载时按实际加载的歌曲写实时位置；音源未加载但有待应用的
/// [pendingResume] 时写回该恢复进度；否则不改写磁盘。
String? resolvePositionRecord({
  required String? currentSongHash,
  required String? loadedSongHash,
  required Duration playerPosition,
  Duration? pendingResume,
}) {
  final hasSource = loadedSongHash != null && loadedSongHash.isNotEmpty;
  if (hasSource) {
    return jsonEncode({
      'hash': loadedSongHash,
      'ms': playerPosition.inMilliseconds,
    });
  }
  if (currentSongHash == null || currentSongHash.isEmpty) return null;
  if (pendingResume != null && pendingResume > Duration.zero) {
    return jsonEncode({
      'hash': currentSongHash,
      'ms': pendingResume.inMilliseconds,
    });
  }
  // 没有可用进度可写：保留磁盘原值，避免用 0 覆盖，也不要误删。
  return null;
}

/// 合并「按来源重建的队列」与重建期间用户手动插入的歌曲。
///
/// 后台按来源拉完整歌单时，用户可能已用「下一首播放」插入了歌曲。直接用
/// [rebuilt] 覆盖 [currentQueue] 会把这些歌弄丢。这里以 [rebuilt] 为骨架，
/// 把 [currentQueue] 相对 [originalQueue] 新增、且 [rebuilt] 不含的歌曲，
/// 按原顺序插回当前歌曲之后。
List<Song> mergeRebuiltQueue({
  required List<Song> originalQueue,
  required List<Song> currentQueue,
  required List<Song> rebuilt,
  required Song currentSong,
}) {
  String id(Song song) => song.hash.isNotEmpty ? song.hash : song.id;
  final currentId = id(currentSong);
  final originalIds = originalQueue.map(id).toSet();
  final rebuiltIds = rebuilt.map(id).toSet();
  final insertions = currentQueue
      .where(
        (song) =>
            !originalIds.contains(id(song)) && !rebuiltIds.contains(id(song)),
      )
      .toList();
  if (insertions.isEmpty) return rebuilt;

  final result = List<Song>.of(rebuilt);
  final currentIndex = result.indexWhere((song) => id(song) == currentId);
  final base = currentIndex < 0 ? 0 : currentIndex + 1;
  final insertAt = base > result.length ? result.length : base;
  result.insertAll(insertAt, insertions);
  return result;
}

class AudioEffectPreset {
  const AudioEffectPreset({required this.name, required this.levels});

  final String name;
  final List<int> levels;
}

class PlayerController extends ChangeNotifier {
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
  static const _desktopLyricsEnabledSettingKey =
      'settings.desktop_lyrics_enabled';
  static const _desktopLyricsSettingsKey = 'settings.desktop_lyrics_settings';
  static const _smartQualitySettingKey = 'settings.smart_quality_enabled';
  static const _adaptiveQualitySettingKey = 'settings.adaptive_quality_enabled';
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
  static const _queueKey = 'playback.queue';
  static const _currentSongKey = 'playback.current_song';
  static const _currentPositionKey = 'playback.current_position';
  static const _playbackModeKey = 'playback.mode';

  /// 播放状态快照（队列 + 当前歌曲 + 播放模式一次写入）。
  ///
  /// 旧实现把这几个字段拆成多次 `setString` 写入，进程在两次写入之间被杀
  /// 就会出现「当前歌曲已保存、队列没保存」的残缺状态：重启后只剩一首歌，
  /// 点「下一首」永远原地不动，必须重新进歌单点播才能恢复。
  static const _stateKey = 'playback.state_snapshot';
  /// 断连暂停持久化（B6）：进程被杀/重启后自启动流程读到它
  /// 就不自动播放，保证「拔耳机→暂停」的保护跨重启仍然 fail-closed。
  static const _disconnectPauseKey = 'playback.paused_by_disconnect';
  static const _queueSaveDebounceMs = 500;
  static const _positionSaveInterval = Duration(seconds: 5);
  static const _listenTimeReportInterval = Duration(minutes: 5);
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
  }) : _audioSessionProvider =
           audioSessionProvider ?? (() => AudioSession.instance) {
    // 设置恢复完成（含跨重启断连标记）前，闸门不做任何裁决：
    // 系统媒体入口可能在冷启动时抢先到达。
    unawaited(() async {
      try {
        await _restoreSettings();
      } finally {
        if (!_settingsRestored.isCompleted) _settingsRestored.complete();
      }
    }());
    unawaited(_superLyric.registerPublisher());
    _audioHandler.attachTransportControls(
      onNext: next,
      onPrevious: previous,
      onPause: _handleExternalPause,
      onPlay: _handleManualPlay,
    );
    // 系统媒体会话（耳机键/车机/锁屏）直达 play()，必须过同一套闸门。
    _audioHandler.attachPlaybackGate(
      (origin) => _guard.decide(origin, _currentRouteSnapshot()),
    );
    _audioHandler.attachGateReady(() => _settingsRestored.future);
    _desktopLyrics.setVisibilityChangedHandler(_handleDesktopLyricsVisibility);
    _positionSub = audioPlayer.positionStream.listen((value) {
      if (!_isSeeking) {
        _setPositionBase(value, playing: isPlaying);
      }
      _maybeCompleteFromPosition(value);
      _maybeStopClimaxPreview(value);
      _maybeSyncDesktopLyricFromPosition();
      _syncSuperLyricFromPosition();
      _syncBluetoothLyricsFromPosition();
      // position 高频变化仅推送到 positionNotifier，避免全量广播触发整页 rebuild
    });
    // Send timing anchors; Android animates karaoke progress at display refresh.
    SchedulerBinding.instance.addPersistentFrameCallback((_) {
      if (_shouldShowDesktopLyrics &&
          isPlaying &&
          lyrics.isNotEmpty &&
          !_isScrubbing) {
        _syncDesktopKaraokeProgress();
      }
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
          unawaited(_detectUnexpectedEnginePause());
        }
      }
      _syncListeningTimeTracker();
      _syncDesktopPlayState();
      _syncBluetoothLyricsFromPosition();
      notifyListeners();
    });
    _processingStateSub = audioPlayer.processingStateStream.distinct().listen((
      state,
    ) {
      if (state == ProcessingState.completed) {
        _maybeHandleNativeCompletion();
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
      (_) => _setupAudioSessionListeners(),
    );
    unawaited(_audioSessionReady);
  }

  final MusicApi _api;
  final MusicAudioHandler _audioHandler;
  final Future<AudioSession> Function() _audioSessionProvider;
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
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _becomingNoisySub;
  StreamSubscription<AudioRouteChange>? _routeChangeSub;
  final Stopwatch _positionClock = Stopwatch();
  // 平滑位置的上一次取值：用于过滤位置流的小幅倒退（音频缓冲/时钟抖动），
  // 避免歌词高亮和卡拉OK进度出现回跳。seek/换歌的大跨度回退会重建基线。
  Duration _lastSmoothPosition = Duration.zero;
  final _shuffleCycle = ShuffleCycle<String>();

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
  DateTime? _listenTimeStartedAt;
  Duration _pendingListenTime = Duration.zero;

  /// 上一次写入本地听歌统计的累计时长（用于增量落盘）。
  Duration _lastStatsFlush = Duration.zero;
  bool _isReportingListenTime = false;

  /// 听歌等级上报的本地账本（单调递增基线，秒）及其所属会话标识。
  int _gradeLedgerSeconds = 0;
  String? _gradeLedgerSession;
  int _seekSerial = 0;
  bool _isSeeking = false;
  bool _isScrubbing = false;
  int? _handlingCompletionRequest;
  int _playRequestSerial = 0;

  /// 队列重建代次。
  ///
  /// 队列重建是「后台补全」，与播放请求（[prepareRestoredSong]、用户点歌）
  /// 是两条独立的链路，不能共用 [_playRequestSerial]：恢复预加载会自增
  /// 播放序号，若共用同一个序号，网络稍慢的重建就会被误判为过期而直接
  /// 放弃，导致 `QueueOrigin` 补全永远不生效。这里单独计数，只用于让
  /// 新的重建/用户换队列使旧重建失效。
  int _queueRebuildSerial = 0;
  Future<void> _sourceChangeTail = Future<void>.value();
  bool _isPersonalFmActive = false;
  bool _isLoadingPersonalFm = false;
  int _personalFmRequestSerial = 0;
  int? _completedPlayRequest;
  bool _isAppForeground = true;
  bool _desktopLyricsPreviewVisible = false;

  /// 用户是否在本次后台运行中主动点击悬浮窗“关闭”按钮临时关闭了桌面歌词。
  /// 当用户再次“点开软件”（应用回到前台）时，会自动重置为 false，
  /// 使得桌面歌词重新“自启动”，而不会因为临时关闭悬浮窗而永久关闭设置开关。
  bool _desktopLyricsUserDismissed = false;

  Song? currentSong;
  List<Song> queue = const [];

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
  PlaybackMode playbackMode = PlaybackMode.playlistLoop;
  Duration position = Duration.zero;

  /// 播放进度的高频通道。position 每 ~200ms 随音频 tick 变化，
  /// 若走 notifyListeners 会让所有订阅者全量 rebuild；改为独立
  /// ValueNotifier 后，只有进度条/时间等真正需要 position 的 UI 订阅它。
  final ValueNotifier<Duration> positionNotifier = ValueNotifier(Duration.zero);
  Duration duration = Duration.zero;
  bool isPlaying = false;
  bool isBuffering = false;
  bool isPreparing = false;
  bool _isChangingSource = false;
  bool addListeningTimeEnabled = true;
  bool keepScreenOnEnabled = false;
  bool lyricBlurEnabled = true;
  bool playerGameEnabled = true;

  /// 歌词延迟补偿（毫秒）：正值表示歌词延后显示，负值表示提前显示。
  ///
  /// 蓝牙/车机等链路存在固定延迟时，用户可手动补偿（issue #205）。
  int lyricOffsetMs = 0;

  /// 歌词延迟补偿的最大绝对值。
  static const int maxLyricOffsetMs = 3000;

  /// 底部悬浮播放器是否显示收藏角标（issue #206：误触率高，可关闭）。
  bool showMiniPlayerFavorite = true;

  /// 默认 320K（高品音质）——P0 策略提升：
  /// 128K 起播体验差，320K 在正常网络下起播速度差异可忽略。
  /// 已设置过的用户从持久化读取，不受此默认值影响。
  AudioQuality audioQuality = AudioQuality.high;

  /// 按曲记忆本会话内「上次成功起播的档位」（P0 策略）。
  /// key = song.hash（网易云为 ne_ 前缀 hash）。
  /// 同曲重播直接用有效档，不再重复试探降级链。
  /// 仅内存不落盘：跨会话版权/网络状况可能变化，旧记忆可能已失效。
  final _effectiveQuality = <String, AudioQuality>{};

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

  /// 当前歌曲实际音质标签：与设置档位不一致时显示（如「实际 320K」）。
  String get currentActualQualityLabel => PlayUrl.qualityLabelFor(
    br: _currentActualBr,
    format: _currentActualFormat,
    requested: audioQuality,
  );

  bool get isPersonalFmActive => _isPersonalFmActive;

  bool get isLoadingPersonalFm => _isLoadingPersonalFm;

  /// 是否开启音质智能切换（播放失败时自动降级重试）。
  /// P0 策略：默认开启，让首次失败的降级自动生效。
  /// 已设置过的用户从持久化读取，不受此默认值影响。
  bool smartQualityEnabled = true;

  /// 自适应降档（P1）：移动网络或蓝牙输出时把无损自动降到 320K。
  /// 只降不升，用户设置在 Wi-Fi + 有线/扬声器下始终按原样生效。
  bool adaptiveQualityEnabled = true;

  /// 蓝牙输出时仍然请求无损。默认关闭：A2DP 链路本身有损，
  /// 无损经蓝牙传输没有实际收益，还会增加缓冲与弱网卡顿。
  bool allowLosslessOnBluetooth = false;

  /// 网络类型探测（短 TTL 缓存，避免连续切歌重复查询）。
  final NetworkProbe _networkProbe = NetworkProbe();

  /// 下一首播放地址预热（P2）：切歌时直接命中，省一次解析往返。
  final UrlWarmCache _warmCache = UrlWarmCache();

  /// 正在预取的歌曲 hash，避免同一首重复发起。
  final Set<String> _prefetching = <String>{};

  /// 最近一次解析实际请求的档位（起播后预取复用同一档位）。
  AudioQuality? _lastResolvedQuality;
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

  /// 双源路由监听（C2 先挂载提供快照；ready/abandoned 消费在 C3 接入）。
  late final AudioRouteMonitor _routeMonitor = AudioRouteMonitor(
    sessionProvider: _audioSessionProvider,
  );
  int _autoResumeSerial = 0;
  int _playbackIntentSerial = 0;
  int? _pendingPlaybackIntent;
  bool _isSwitchMuted = false;
  bool _isDucking = false;
  double? _volumeBeforeAttenuation;
  double? _appliedAttenuation;
  Duration? sleepTimerRemaining;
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
        : (!isPlaying ? position : position + _positionClock.elapsed);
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
    final identicalIndex = queue.indexWhere((item) => identical(item, song));
    if (identicalIndex >= 0) {
      return identicalIndex;
    }
    final identity = _songIdentity(song);
    if (identity.isNotEmpty) {
      final idIndex = queue.indexWhere(
        (item) => _songIdentity(item) == identity,
      );
      if (idIndex >= 0) {
        return idIndex;
      }
    }
    if (song.hash.isNotEmpty) {
      final hashIndex = queue.indexWhere((item) => item.hash == song.hash);
      if (hashIndex >= 0) {
        return hashIndex;
      }
    }
    if (song.id.isNotEmpty) {
      final idIndex = queue.indexWhere((item) => item.id == song.id);
      if (idIndex >= 0) {
        return idIndex;
      }
    }
    return -1;
  }

  int get activeLyricIndex {
    if (lyrics.isEmpty) {
      return -1;
    }
    final position = lyricPosition;
    var index = 0;
    for (var i = 0; i < lyrics.length; i++) {
      if (position >= lyrics[i].time) {
        index = i;
      } else {
        break;
      }
    }
    return index;
  }

  /// 应用歌词延迟补偿后的播放位置，供歌词高亮/滚动/逐字进度统一使用。
  Duration get lyricPosition =>
      smoothPosition - Duration(milliseconds: lyricOffsetMs);

  /// 设置歌词延迟补偿（毫秒，范围 ±[maxLyricOffsetMs]）。
  Future<void> setLyricOffsetMs(int offsetMs) async {
    final clamped = offsetMs.clamp(-maxLyricOffsetMs, maxLyricOffsetMs);
    if (lyricOffsetMs == clamped) return;
    lyricOffsetMs = clamped;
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
    return switch (playbackMode) {
      PlaybackMode.playlistLoop => '歌单循环',
      PlaybackMode.shuffle => '随机播放',
      PlaybackMode.singleLoop => '单曲循环',
    };
  }

  PlaybackMode cyclePlaybackMode() {
    _shuffleCycle.clear();
    playbackMode = switch (playbackMode) {
      PlaybackMode.playlistLoop => PlaybackMode.shuffle,
      PlaybackMode.shuffle => PlaybackMode.singleLoop,
      PlaybackMode.singleLoop => PlaybackMode.playlistLoop,
    };
    if (playbackMode == PlaybackMode.shuffle && queue.isNotEmpty) {
      final currentIdentity = currentSong == null
          ? null
          : _songIdentity(currentSong!);
      _shuffleCycle.reset(
        queue.map(_songIdentity).where((identity) => identity.isNotEmpty),
        current: currentIdentity,
      );
    }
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

  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
  }) async {
    final effectiveOrigin = playOrigin ??
        (userInitiated ? PlayOrigin.userTap : PlayOrigin.automatic);
    if (userInitiated) _handleManualPlay();
    final intentSerial = _playbackIntentSerial;
    final requestSerial = _beginSourceChange(playbackIntent: intentSerial);
    // 每首新歌重置上次解析档位，避免本地播放路径沿用上一首的值。
    _lastResolvedQuality = null;
    debugPrint(
      '[KA Music][playback] request=$requestSerial begin '
      'incomingQueue=${queue?.length ?? 0}',
    );
    final isPlayingWithinCurrentQueue =
        _isPersonalFmActive &&
        (queue == null ||
            identical(queue, this.queue) ||
            _isSameQueue(queue, this.queue));
    final shouldPreserveFm =
        preservePersonalFmSession || isPlayingWithinCurrentQueue;
    if (!shouldPreserveFm) {
      _isPersonalFmActive = false;
      _isLoadingPersonalFm = false;
      _personalFmRequestSerial++;
    }
    _climaxEndTime = null;
    climax = null;
    _playCacheTimer?.cancel();
    unawaited(downloadController?.cancelActivePlayCache());
    errorMessage = null;
    final replacesQueue =
        queue != null && queue.isNotEmpty && !_isSameQueue(queue, this.queue);
    final previousSong = currentSong;
    if (previousSong != null &&
        previousSong != song &&
        audioPlayer.playing &&
        audioPlayer.processingState != ProcessingState.completed &&
        _handlingCompletionRequest == null) {
      // 切歌时暂时静音，保留后台播放的音频焦点和 WakeLock。
      unawaited(_setSwitchMuted(true));
    }
    currentSong = song;
    // 用户主动点歌/切歌后，磁盘上待恢复的进度不再适用
    _resumePosition = null;
    if (queue != null && queue.isNotEmpty) {
      this.queue = queue;
      // 只有换了一整套队列时才更新来源；在队列内部切歌不能把来源丢掉
      if (replacesQueue) {
        _queueOrigin = origin;
      } else if (origin != null) {
        _queueOrigin = origin;
      }
    } else if (this.queue.isEmpty) {
      this.queue = [song];
      _queueOrigin = origin;
    }
    final songIdentity = _songIdentity(song);
    if (playbackMode == PlaybackMode.shuffle && replacesQueue) {
      _shuffleCycle.reset(
        this.queue.map(_songIdentity).where((identity) => identity.isNotEmpty),
        current: songIdentity,
      );
    } else if (playbackMode == PlaybackMode.shuffle &&
        songIdentity.isNotEmpty) {
      _shuffleCycle.markPlayed(songIdentity);
    }
    lyrics = const [];
    _lastDesktopLyricIndex = -1;
    _lastSuperLyricIndex = -1;
    _lastSuperLyricPlaying = true;
    _lastBluetoothLyricIndex = -1;
    // 新歌曲尚未起播，首个位置 tick 应能重新发布真实播放状态。
    _lastBluetoothPlaying = false;
    _saveQueueState();
    _startPositionSaving();
    notifyListeners();
    // 预缓存封面图，避免打开播放页时出现纯色背景闪烁
    _precacheCover(song);
    unawaited(_syncDesktopLyricsVisibility());
    unawaited(_loadClimax(song));

    try {
      String url;
      String? networkUrl;
      debugPrint(
        '[KA Music][playback] request=$requestSerial local-lookup begin',
      );
      final local = await downloadController?.localPathFor(song, audioQuality);
      if (requestSerial != _playRequestSerial) return;
      debugPrint(
        '[KA Music][playback] request=$requestSerial local-lookup complete '
        'found=${local != null}',
      );
      if (local != null) {
        url = local;
        // 本地播放无服务端码率信息，重置避免沿用上一首的实际档位。
        _currentActualBr = null;
        _currentActualFormat = null;
      } else if (song.source == SongSource.local) {
        url = song.id;
        _currentActualBr = null;
        _currentActualFormat = null;
      } else {
        debugPrint(
          '[KA Music][playback] request=$requestSerial url-resolve begin',
        );
        final playUrl = await _resolvePlayUrl(song);
        if (requestSerial != _playRequestSerial) return;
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
        // P0：记录服务端实际返回的码率/格式，供 UI 显示真实音质。
        _currentActualBr = playUrl.actualBr;
        _currentActualFormat = playUrl.actualFormat;
      }
      if (requestSerial != _playRequestSerial) return;

      // setUrl/setAudioSource 不能并发执行。快速点击“下一曲”时，让已经开始的
      // 音源切换先安全结束，再由最后一次请求接管，避免旧请求反向覆盖新歌曲。
      debugPrint(
        '[KA Music][playback] request=$requestSerial source-queue enter',
      );
      await _serializeSourceChange(() async {
        if (requestSerial != _playRequestSerial) return;
        debugPrint(
          '[KA Music][playback] request=$requestSerial source-load begin',
        );
        await _loadSongIntoHandler(
          song: song,
          url: url,
          queueSongs: this.queue,
          queueIndex: currentIndex,
        );
        if (requestSerial != _playRequestSerial) return;
        debugPrint(
          '[KA Music][playback] request=$requestSerial source-loaded '
          'local=${networkUrl == null}',
        );

        // 由当前请求解除静音，包括接管旧切歌请求时留下的静音。
        await _setSwitchMuted(false);
        if (requestSerial != _playRequestSerial) return;
        isPreparing = false;
        notifyListeners();
        unawaited(loadLyrics(song));
        await _startPlayback(
          expectedIntent: intentSerial,
          expectedRequest: requestSerial,
          origin: effectiveOrigin,
        );
        if (requestSerial != _playRequestSerial) return;
        unawaited(_applyVolumeNormalization());
        unawaited(_applyEqualizer());
        unawaited(_applyBassBoost());
        debugPrint(
          '[KA Music][playback] request=$requestSerial started '
          'playing=${audioPlayer.playing} '
          'state=${audioPlayer.processingState.name}',
        );

        // 记录播放历史与本地播放统计（后台执行，不阻塞播放）
        unawaited(_historyService.record(song));
        unawaited(_statsService.recordPlay(song));
        // 起播确认后再预取下一首：此刻队列与 currentIndex 才是最终状态，
        // 在解析阶段预取会因队列尚未定稿而预热错曲目。
        _scheduleNextPrefetch(_lastResolvedQuality ?? audioQuality);
        // 稳定播放 15 秒后再后台缓存（避免快速切歌重复消耗大量流量）
        if (networkUrl != null) {
          _schedulePlayCache(
            song,
            _lastResolvedQuality ?? audioQuality,
            networkUrl,
          );
        }
      });
    } catch (error) {
      if (requestSerial != _playRequestSerial) return;
      debugPrint('[KA Music][playback] request=$requestSerial failed: $error');
      errorMessage = error.toString();
      unawaited(_enginePause());
      notifyListeners();
    } finally {
      _finishSourceChange(requestSerial);
    }
  }

  int _beginSourceChange({required int? playbackIntent}) {
    _pendingPlaybackIntent = playbackIntent;
    _completionFallbackTimer?.cancel();
    isPreparing = true;
    _isChangingSource = true;
    return ++_playRequestSerial;
  }

  void _finishSourceChange(int requestSerial) {
    if (requestSerial != _playRequestSerial) return;
    _pendingPlaybackIntent = null;
    _isChangingSource = false;
    unawaited(_setSwitchMuted(false));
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

  /// 加载音源；遇到原生播放器卡死时重建播放器并重试一次。
  ///
  /// 用户看到的应当是「重新加载了一下就好了」，而不是「必须重启软件」。
  Future<void> _loadSongIntoHandler({
    required Song song,
    required String url,
    required List<Song> queueSongs,
    required int queueIndex,
  }) async {
    try {
      await _audioHandler.loadSong(
        song: song,
        url: url,
        queueSongs: queueSongs,
        queueIndex: queueIndex,
      );
    } on SourceSwapTimeoutException {
      debugPrint(
        '[KA Music][playback] source swap timed out for ${song.hash.isEmpty ? song.id : song.hash}, '
        'rebuilding native player and retrying',
      );
      if (!await _audioHandler.resetAudioPlatform()) rethrow;
      await _audioHandler.loadSong(
        song: song,
        url: url,
        queueSongs: queueSongs,
        queueIndex: queueIndex,
      );
    }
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
        expectedIntent != _playbackIntentSerial) {
      return;
    }
    // 唯一播放闸门（I5）：三路状态（焦点/暂停原因/路由）在这里汇成
    // 一次决策。defer 时静默等待路由/焦点事件再次触发；deny 时丢弃
    // 并写日志供定位（不再出现「点了没反应」的无声卡死——B1）。
    final decision = _guard.decide(origin, _currentRouteSnapshot());
    if (decision != PlayDecision.allow) {
      debugPrint(
        '[KA Music][gate] ${origin.name} -> ${decision.name} '
        'route=${_currentRouteSnapshot().short} guard=$_guard',
      );
      return;
    }
    // 不再播放器自己起播：统一走 handler 的闸门出口（内部路径，
    // 用户意图已在公开入口处理，不重复触发 transport 回调）。
    await _audioHandler.playInternal(origin);
    // 真正起播成功 ⇒ 闸门已确认安全上下文（路由/焦点）：断连归因随之
    // 解除，持久化标记一并清除。此前 automatic 恢复成功后仍保留标记，
    // 导致下次重启继续被判为「断连暂停」而禁止自动播放。
    if (audioPlayer.playing) {
      // 起播确认：自然播完/打断这两类「上一次为何停下」的归因到此过期。
      // 保留它们会让被动暂停兜底与打断恢复资格在会话内永久失效。
      _guard.markPlaybackStarted();
      if (_guard.lastPause == PauseCause.disconnect) {
        _guard.resolveDisconnectHold();
      }
      _persistDisconnectPause(false);
    }
    // 每次（重新）起播都刷新一次当前歌词元数据。车机重新连接、
    // 应用重启恢复播放时，旧的 MediaSession/广播状态可能已失效。
    _announceBluetoothLyrics();
  }

  /// 启动固定为“红心 Radio + 根据口味”的私人 FM 会话。
  Future<bool> startPersonalFm({List<Song>? initialSongs}) async {
    if (_isLoadingPersonalFm) {
      return false;
    }
    _handleManualPlay();
    final intentSerial = _playbackIntentSerial;
    _pendingPlaybackIntent = intentSerial;

    _isLoadingPersonalFm = true;
    final requestSerial = ++_personalFmRequestSerial;
    errorMessage = null;
    notifyListeners();
    try {
      final songs = initialSongs?.isNotEmpty == true
          ? List<Song>.of(initialSongs!)
          : await _api.personalFm();
      if (requestSerial != _personalFmRequestSerial ||
          intentSerial != _playbackIntentSerial) {
        return false;
      }
      if (songs.isEmpty) {
        errorMessage = '暂时没有新的私人 FM 推荐';
        return false;
      }

      _isPersonalFmActive = true;
      await playSong(
        songs.first,
        queue: songs,
        preservePersonalFmSession: true,
        userInitiated: false,
      );
      return errorMessage == null;
    } catch (error) {
      if (requestSerial == _personalFmRequestSerial) {
        errorMessage = error.toString();
      }
      return false;
    } finally {
      if (requestSerial == _personalFmRequestSerial) {
        if (_pendingPlaybackIntent == intentSerial) {
          _pendingPlaybackIntent = null;
        }
        _isLoadingPersonalFm = false;
        notifyListeners();
      }
    }
  }

  /// 预缓存歌曲封面到 Flutter ImageCache，打开播放页时可立即显示。
  ///
  /// 地址按显示尺寸规格化：网易云封面原图 1~2MB，取 `?param=480y480` 只有
  /// 300KB 左右（见 [CoverService.sized]）。歌曲完全没有封面时再按来源补取。
  void _precacheCover(Song song) {
    final coverUrl = CoverService.sized(song.coverUrl, 240);
    if (coverUrl != null && coverUrl.isNotEmpty) {
      _resolveCoverProvider(coverUrl);
      return;
    }
    unawaited(
      CoverService.instance.resolve(song).then((url) {
        if (url == null || url.isEmpty) return;
        _resolveCoverProvider(CoverService.sized(url, 240) ?? url);
      }),
    );
  }

  /// 按来源选择合适的 ImageProvider 预热。
  ///
  /// 网易云必须走 [NeteaseImageProvider]：它在 HttpClient 层用 `set` 覆盖
  /// User-Agent；用 `NetworkImage(headers:)` 会变成两个 User-Agent 而被 403。
  void _resolveCoverProvider(String url) {
    if (url.startsWith('content://')) return; // 本地封面走原生加载，不预缓存
    final ImageProvider provider = CoverService.isNeteaseImage(url)
        ? NeteaseImageProvider(url)
        : NetworkImage(url);
    provider.resolve(ImageConfiguration.empty);
  }

  /// 解析播放地址。
  ///
  /// - 云盘歌曲走 [MusicApi.cloudSongUrl]
  /// - 网易云歌曲走 wyy `/song/url`（与下载同源）
  /// - 其它歌曲走 [MusicApi.songUrl]，开启智能音质时在网络请求失败
  ///   或返回空地址时自动降级重试（lossless -> high -> standard）。
  ///
  /// [smartQualityEnabled] 时按曲记忆有效档位（会话内），同曲重播
  /// 直接用上次成功的那档，不再重复试探降级链。
  /// 结合当前网络与输出路由，算出本次实际请求的档位。
  ///
  /// 自适应降档关闭、或用户本来就没选无损时直接返回原档位，
  /// 不查网络也不看路由，避免无谓的系统调用。
  Future<QualityDecision> _decideQuality(AudioQuality requested) async {
    if (!adaptiveQualityEnabled || requested != AudioQuality.lossless) {
      return QualityDecision(requested: requested, effective: requested);
    }
    final network = await _networkProbe.current();
    final decision = decideQuality(
      requested: requested,
      network: network,
      bluetoothOutput: _routeMonitor.current.hasBluetoothOutput,
      adaptiveEnabled: adaptiveQualityEnabled,
      allowLosslessOnBluetooth: allowLosslessOnBluetooth,
    );
    if (decision.downgraded) {
      // 本地埋点：只累加计数，不上传。
      unawaited(_statsService.recordQualityOutcome(adaptiveDowngrades: 1));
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
    unawaited(_statsService.recordQualityOutcome(prefetchAttempts: 1));
    unawaited(() async {
      try {
        // 下一首本地已有下载/缓存时不需要预热地址。
        final local = await downloadController?.localPathFor(next, quality);
        if (local != null) return;
        final PlayUrl url;
        if (next.source == SongSource.netease) {
          url = await _resolveNeteasePlayUrl(next, quality);
        } else if (next.source == SongSource.kugou && !next.isCloudDrive) {
          url = await _api.songUrl(
            next,
            quality: quality,
            hashOnly: _isPersonalFmActive,
          );
        } else {
          return;
        }
        if (url.url.isEmpty) return;
        _warmCache.store(key, quality, url);
        debugPrint('[KaMusic][prefetch] warm ${next.title} (${quality.badge})');
      } catch (error) {
        debugPrint('[KaMusic][prefetch] skip ${next.title}: $error');
      } finally {
        _prefetching.remove(key);
      }
    }());
  }

  /// 取队列里的下一首（仅用于预取）。
  ///
  /// 随机播放的「下一首」由 [ShuffleCycle] 抽取且会推进内部状态，
  /// 预取不能去抽（会打乱真正的播放顺序），因此随机模式下直接不预取；
  /// 私人 FM 的下一批歌曲要等当前批次播完才拉取，同样跳过。
  Song? _nextSongForPrefetch() {
    // 只有列表循环能确定「下一首就是队列里的下一项」：
    // 随机播放由 ShuffleCycle 抽取（抽取会推进状态，不能预取），
    // 单曲循环的下一首是原地重播、私人 FM 要等当前批次播完再拉，都不适合预取。
    if (playbackMode != PlaybackMode.playlistLoop) return null;
    if (_isPersonalFmActive) return null;
    final list = queue;
    if (list.length < 2) return null;
    final index = currentIndex;
    if (index < 0) return null;
    if (index < list.length - 1) return list[index + 1];
    // 列表循环到末尾会回到第一首。
    return list.first;
  }

  Future<PlayUrl> _resolvePlayUrl(Song song) async {
    if (song.source == SongSource.local) {
      return PlayUrl(url: song.id, hash: song.hash);
    }
    if (song.isCloudDrive) {
      return _api.cloudSongUrl(song);
    }
    // 自适应降档：移动网络/蓝牙下把无损降到 320K（只降不升）。
    final planned = (await _decideQuality(audioQuality)).effective;
    // 预取命中：直接复用预热地址，省掉一次解析往返。
    final songKey = song.hash.isNotEmpty ? song.hash : song.id;
    final warm = _warmCache.take(songKey, planned);
    if (warm != null) {
      _lastResolvedQuality = planned;
      debugPrint('[KaMusic][prefetch] hit ${song.title} (${planned.badge})');
      unawaited(_statsService.recordQualityOutcome(prefetchHits: 1));
      return warm;
    }
    if (song.source == SongSource.netease) {
      return _resolveNeteasePlayUrl(song, planned);
    }

    // 按曲记忆：上次成功起播的档位直接使用，跳过试探。
    final remembered = _effectiveQuality[songKey];
    final requestQuality =
        smartQualityEnabled && remembered != null && remembered.index < planned.index
        ? remembered
        : planned;

    try {
      final playUrl = await _api.songUrl(
        song,
        quality: requestQuality,
        hashOnly: _isPersonalFmActive,
      );
      if (playUrl.url.isNotEmpty || !smartQualityEnabled) {
        _effectiveQuality[songKey] = requestQuality;
        _lastResolvedQuality = requestQuality;
        return playUrl;
      }
      // 返回空地址：按智能音质策略降级重试
      final fallback = _nextLowerQuality(requestQuality);
      if (fallback == null) return playUrl;
      final retryUrl = await _api.songUrl(
        song,
        quality: fallback,
        hashOnly: _isPersonalFmActive,
      );
      if (retryUrl.url.isNotEmpty) {
        _effectiveQuality[songKey] = fallback;
        _lastResolvedQuality = fallback;
        debugPrint(
          '[KaMusic][smart-quality] ${requestQuality.badge} 空地址，'
          '已降级为 ${fallback.badge}（记入本曲有效档位）',
        );
      }
      return retryUrl;
    } catch (error) {
      if (!smartQualityEnabled) rethrow;
      // 网络请求失败：尝试降级重试
      final fallback = _nextLowerQuality(requestQuality);
      if (fallback == null) rethrow;
      try {
        final retryUrl = await _api.songUrl(
          song,
          quality: fallback,
          hashOnly: _isPersonalFmActive,
        );
        if (retryUrl.url.isNotEmpty) {
          _effectiveQuality[songKey] = fallback;
          _lastResolvedQuality = fallback;
          debugPrint(
            '[KaMusic][smart-quality] ${requestQuality.badge} 失败，'
            '已降级为 ${fallback.badge}（记入本曲有效档位）',
          );
          return retryUrl;
        }
      } catch (_) {
        // 降级也失败，抛出原始错误
      }
      rethrow;
    }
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

  /// 返回更低一档的音质；已是最低档时返回 null。
  AudioQuality? _nextLowerQuality(AudioQuality quality) {
    switch (quality) {
      case AudioQuality.lossless:
        return AudioQuality.high;
      case AudioQuality.high:
        return AudioQuality.standard;
      case AudioQuality.standard:
        return null;
    }
  }

  Future<bool> addToQueue(Song song) async {
    final songKey = song.hash.isNotEmpty ? song.hash : song.id;
    final currentSongKey = currentSong == null
        ? ''
        : (currentSong!.hash.isNotEmpty ? currentSong!.hash : currentSong!.id);
    if (songKey.isNotEmpty && songKey == currentSongKey) {
      return false;
    }

    final nextQueue = List<Song>.of(queue);
    final existingIndex = nextQueue.indexWhere((item) {
      final itemKey = item.hash.isNotEmpty ? item.hash : item.id;
      return itemKey.isNotEmpty && itemKey == songKey;
    });
    if (existingIndex >= 0) {
      nextQueue.removeAt(existingIndex);
    }

    if (nextQueue.isEmpty) {
      nextQueue.add(song);
    } else {
      final index = currentIndex;
      final insertIndex = index < 0
          ? 0
          : (index + 1).clamp(0, nextQueue.length);
      nextQueue.insert(insertIndex, song);
    }

    queue = nextQueue;
    await _audioHandler.setSongQueue(
      queueSongs: queue,
      queueIndex: currentIndex,
      currentSong: currentSong,
    );
    _saveQueueState();
    notifyListeners();
    return true;
  }

  /// 当当前队列仍是 [expectedQueue] 时，用 [newQueue] 补齐播放队列。
  ///
  /// 歌单页会先用已经展示的歌曲立即开始播放，再在后台拉取完整歌单。
  /// 只有用户期间没有切换到其他队列时才应用刷新结果，避免后台请求覆盖
  /// 用户随后主动选择的新歌单。
  Future<bool> replaceQueueIfMatches({
    required List<Song> expectedQueue,
    required List<Song> newQueue,
  }) async {
    final song = currentSong;
    if (song == null ||
        newQueue.isEmpty ||
        !_isSameQueue(queue, expectedQueue)) {
      return false;
    }

    final currentIdentity = _songIdentity(song);
    if (!newQueue.any((item) => _songIdentity(item) == currentIdentity)) {
      return false;
    }

    queue = List<Song>.of(newQueue);
    if (playbackMode == PlaybackMode.shuffle) {
      _shuffleCycle.reset(
        queue.map(_songIdentity).where((identity) => identity.isNotEmpty),
        current: currentIdentity,
      );
    }
    await _audioHandler.setSongQueue(
      queueSongs: queue,
      queueIndex: currentIndex,
      currentSong: song,
    );
    _saveQueueState();
    notifyListeners();
    return true;
  }

  Future<void> setAudioQuality(
    AudioQuality quality, {
    bool reloadCurrent = false,
  }) async {
    final sameQuality = audioQuality == quality;
    if (sameQuality && !reloadCurrent) {
      return;
    }

    final requestSerial = _playRequestSerial;
    audioQuality = quality;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_audioQualitySettingKey, quality.apiValue);
    notifyListeners();

    if (reloadCurrent &&
        audioQuality == quality &&
        _playRequestSerial == requestSerial) {
      await _reloadCurrentSongForQuality(quality);
    }
  }

  /// 开关音质智能切换（播放失败时自动降级重试）。
  Future<void> setSmartQualityEnabled(bool enabled) async {
    if (smartQualityEnabled == enabled) return;
    smartQualityEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_smartQualitySettingKey, enabled);
    notifyListeners();
  }

  /// 开关自适应降档（移动网络/蓝牙下把无损降到 320K）。
  Future<void> setAdaptiveQualityEnabled(bool enabled) async {
    if (adaptiveQualityEnabled == enabled) return;
    adaptiveQualityEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_adaptiveQualitySettingKey, enabled);
    notifyListeners();
  }

  /// 蓝牙输出时是否仍按用户设置请求无损。
  Future<void> setAllowLosslessOnBluetooth(bool enabled) async {
    if (allowLosslessOnBluetooth == enabled) return;
    allowLosslessOnBluetooth = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_allowLosslessOnBluetoothSettingKey, enabled);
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

  /// 开关音量均衡功能。
  Future<void> setVolumeNormalizationEnabled(bool enabled) async {
    if (volumeNormalizationEnabled == enabled) return;
    volumeNormalizationEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_volumeNormalizationEnabledSettingKey, enabled);
    await _applyVolumeNormalization();
    notifyListeners();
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
          duration: currentSong!.duration ?? Duration.zero,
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
  Future<PlaybackStats> getPlaybackStats() => _statsService.getStats();

  /// 清空本地播放统计。
  Future<void> clearPlaybackStats() => _statsService.clear();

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

  Future<void> setBassBoostEnabled(bool enabled) async {
    if (bassBoostEnabled == enabled) {
      return;
    }
    bassBoostEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bassBoostEnabledSettingKey, enabled);
    await _applyBassBoost();
    notifyListeners();
  }

  Future<void> setBassBoostStrength(
    double strength, {
    bool persist = true,
  }) async {
    final nextStrength = strength.clamp(0.0, 1.0);
    if ((bassBoostStrength - nextStrength).abs() < 0.001) {
      return;
    }
    bassBoostStrength = nextStrength;
    if (bassBoostEnabled) {
      unawaited(_applyBassBoost());
    }
    notifyListeners();

    if (persist) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_bassBoostStrengthSettingKey, nextStrength);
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
    if (equalizerLevels[index] == clamped) {
      return;
    }
    equalizerLevels = List<int>.of(equalizerLevels)..[index] = clamped;
    equalizerPresetName = '自定义';
    if (equalizerEnabled) {
      unawaited(_applyEqualizer());
    }
    notifyListeners();

    if (persist) {
      await _persistEqualizer();
    }
  }

  Future<void> applyEqualizerPreset(AudioEffectPreset preset) async {
    equalizerPresetName = preset.name;
    equalizerLevels = _levelsForBandCount(
      preset.levels,
      equalizerLevels.length,
    );
    await _persistEqualizer();
    if (equalizerEnabled) {
      await _applyEqualizer();
    }
    notifyListeners();
  }

  Future<void> resetEqualizer() async {
    await applyEqualizerPreset(equalizerPresets.first);
  }

  Future<void> loadLyrics(Song song) async {
    final cache = cacheService;
    final cacheKey = 'cache_lyric_${song.hash}';

    if (song.source == SongSource.local) {
      final lines = await LocalLyricsService(
        api: _api,
        cache: cache,
        embeddedLyricsReader: localMusic?.getEmbeddedLyrics,
      ).load(song);
      if (currentSong?.hash == song.hash) {
        lyrics = lines;
        notifyListeners();
        _syncDesktopLyrics();
        _announceBluetoothLyrics();
      }
      return;
    }

    // 1. 先读缓存，命中则立即显示（无感）
    if (cache != null) {
      try {
        final cached = await cache.read<List<LyricLine>>(
          cacheKey,
          decode: (json) => (json['lines'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(LyricLine.fromCache)
              .toList(),
          ttl: const Duration(days: 30),
        );
        if (cached != null &&
            !listEquals(lyrics, cached.data) &&
            currentSong?.hash == song.hash) {
          lyrics = cached.data;
          notifyListeners();
          _syncDesktopLyrics();
          _announceBluetoothLyrics();
        }
      } catch (_) {}
    }

    // 2. 后台静默刷新
    try {
      final fresh = await _api.lyrics(song);
      if (currentSong?.hash != song.hash) return; // 已切歌，丢弃
      if (!listEquals(lyrics, fresh)) {
        lyrics = fresh;
        notifyListeners();
      }
      // 写缓存（空歌词也缓存，避免重复请求）
      if (cache != null) {
        unawaited(
          cache.write(cacheKey, {
            'lines': fresh.map((l) => l.toCache()).toList(),
          }),
        );
      }
    } catch (_) {
      if (currentSong?.hash == song.hash && lyrics.isEmpty) {
        lyrics = const [];
        notifyListeners();
      }
    }
    if (currentSong?.hash == song.hash) {
      _syncDesktopLyrics();
      _announceBluetoothLyrics();
    }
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
      final intentSerial = _playbackIntentSerial;
      if (audioPlayer.processingState == ProcessingState.completed) {
        await _audioHandler.seek(Duration.zero);
        _completedPlayRequest = null;
      }
      await _startPlayback(
        expectedIntent: intentSerial,
        origin: origin,
      );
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
    try {
      // 切歌时已经预取过就直接用，避免每次点击都多打一次接口
      final cached = climax;
      final data = cached != null && cached.isValid
          ? cached
          : await _api.songClimax(song.hash);
      if (data == null) return false;
      climax = data;
      _climaxEndTime = data.endTime;
      await seek(data.startTime);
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
    _guard.recordPause(PauseCause.completion, _currentRouteSnapshot());
    unawaited(pause());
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
      if (currentSong?.hash != song.hash) return;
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

  Future<void> pause() async {
    _cancelAutomaticResume();
    // 无条件记录用户暂停（即使引擎已停）：阻断此后一切自动恢复，
    // 包括通话结束后按打断前的在播状态误恢复。
    _guard.recordPause(PauseCause.user, _currentRouteSnapshot());
    if (audioPlayer.playing) {
      await togglePlay();
    }
  }

  void previewSeek(Duration position) {
    _isScrubbing = true;
    _isSeeking = true;
    _setPositionBase(position, playing: false);
    notifyListeners();
  }

  Future<void> seek(Duration position) async {
    final serial = ++_seekSerial;
    final target = _clampPosition(position);
    seekRevision++;
    _isScrubbing = false;
    _isSeeking = true;
    _setPositionBase(target, playing: isPlaying);
    notifyListeners();

    try {
      await _audioHandler.seek(target);
      if (serial != _seekSerial) {
        return;
      }
      _setPositionBase(target, playing: isPlaying);
      if (audioPlayer.processingState != ProcessingState.completed) {
        _completedPlayRequest = null;
      }
      notifyListeners();
    } finally {
      if (serial == _seekSerial) {
        _isSeeking = false;
        _isScrubbing = false;
      }
    }
  }

  /// 用户切换下一首（界面按钮/通知栏/耳机键）。
  Future<void> next() async {
    _handleManualPlay();
    if (_isPersonalFmActive && _isAtQueueEnd) {
      await _loadNextPersonalFmBatch(isOverplay: false);
      return;
    }
    final nextSong = _nextSong();
    if (nextSong == null) return;
    await playSong(
      nextSong,
      queue: queue,
      preservePersonalFmSession: _isPersonalFmActive,
      userInitiated: false,
      playOrigin: PlayOrigin.userTap,
    );
  }

  Future<void> previous() async {
    _handleManualPlay();
    final prevSong = _previousSong();
    if (prevSong != null) {
      await playSong(
        prevSong,
        queue: queue,
        preservePersonalFmSession: _isPersonalFmActive,
        userInitiated: false,
        playOrigin: PlayOrigin.userTap,
      );
    } else {
      await seek(Duration.zero);
    }
  }

  void _maybeHandleNativeCompletion() {
    if (audioPlayer.processingState == ProcessingState.completed) {
      unawaited(_handleCompleted());
    }
  }

  bool get _canHandleCompletion =>
      !_isChangingSource &&
      _handlingCompletionRequest != _playRequestSerial &&
      _completedPlayRequest != _playRequestSerial &&
      audioPlayer.playing &&
      // 自动切歌也要过闸门：断连/焦点占用期间不自动播下一首。
      _guard.decide(PlayOrigin.automatic, _currentRouteSnapshot()) ==
          PlayDecision.allow &&
      currentSong != null &&
      identical(_audioHandler.loadedSong, currentSong);

  Future<void> _handleCompleted() async {
    if (!_canHandleCompletion) return;
    final requestSerial = _playRequestSerial;
    final completedSong = currentSong;
    _handlingCompletionRequest = requestSerial;
    _completionFallbackTimer?.cancel();
    _completedPlayRequest = requestSerial;
    final intentSerial = _playbackIntentSerial;

    try {
      if (_sleepFinishCurrentSong) {
        _sleepFinishCurrentSong = false;
        _sleepFinishCurrentSongOption = false;
        sleepTimerRemaining = null;
        notifyListeners();
        unawaited(_enginePause());
        return;
      }

      // Windows 上 just_audio_windows 的 WinRT MediaPlayer 在触发 completed
      // 事件时，native 回调仍在后台线程执行。若立即调用 setUrl() 加载新音源，
      // 会与 COM 平台线程产生竞态，导致 "Lost connection to device" 进程崩溃。
      // 延迟 100ms 让 native 层完成 completed 状态的清理，再切换到下一首。
      if (Platform.isWindows) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // 延迟后重新检查状态，避免在延迟期间用户手动切歌
        if (requestSerial != _playRequestSerial ||
            !identical(completedSong, currentSong) ||
            _completedPlayRequest != requestSerial ||
            intentSerial != _playbackIntentSerial) {
          return;
        }
      }

      if (_isPersonalFmActive && _isAtQueueEnd) {
        await _loadNextPersonalFmBatch(isOverplay: true);
        return;
      }

      if (!_isPersonalFmActive && playbackMode == PlaybackMode.singleLoop) {
        await _audioHandler.seek(Duration.zero);
        if (requestSerial != _playRequestSerial ||
            intentSerial != _playbackIntentSerial) {
          return;
        }
        _completedPlayRequest = null;
        await _startPlayback(expectedIntent: intentSerial);
        return;
      }

      final nextSong = _nextSong();
      if (nextSong == null) {
        await _audioHandler.seek(Duration.zero);
        return;
      }
      await playSong(
        nextSong,
        queue: queue,
        preservePersonalFmSession: _isPersonalFmActive,
        userInitiated: false,
      );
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
    if (_isSeeking ||
        _isScrubbing ||
        !_canHandleCompletion ||
        duration <= Duration.zero) {
      return;
    }
    if (audioPlayer.processingState == ProcessingState.completed) {
      return;
    }

    final remaining = duration - value;
    if (remaining.inMilliseconds <= 750 &&
        (_completionFallbackTimer?.isActive != true)) {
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
  }

  Future<void> _reloadCurrentSongForQuality(AudioQuality quality) async {
    final song = currentSong;
    if (song == null) {
      return;
    }

    final intentSerial = _playbackIntentSerial;
    final resumePlayback =
        audioPlayer.playing || _pendingPlaybackIntent == intentSerial;
    final targetPosition =
        _resumePosition ??
        (identical(_audioHandler.loadedSong, song)
            ? smoothPosition
            : Duration.zero);
    // 先占用 requestSerial 再 await，避免探测期间用户点下一首被旧请求覆盖。
    final requestSerial = _beginSourceChange(
      playbackIntent: resumePlayback ? intentSerial : null,
    );
    errorMessage = null;
    notifyListeners();

    // 切音质同样走自适应策略：蓝牙/移动网络下不会真的去拉无损。
    final planned = (await _decideQuality(quality)).effective;
    if (requestSerial != _playRequestSerial) return;
    _lastResolvedQuality = planned;

    try {
      String url;
      String? networkUrl;
      final local = await downloadController?.localPathFor(song, planned);
      if (requestSerial != _playRequestSerial) return;
      if (local != null) {
        url = local;
        // 本地播放无服务端码率信息，重置避免沿用上一首的实际档位。
        _currentActualBr = null;
        _currentActualFormat = null;
      } else if (song.source == SongSource.local) {
        url = song.id;
        _currentActualBr = null;
        _currentActualFormat = null;
      } else {
        final PlayUrl playUrl;
        if (song.isCloudDrive) {
          playUrl = await _api.cloudSongUrl(song);
        } else if (song.source == SongSource.netease) {
          // 切音质同样走 wyy /song/url；不能回落旧 163 外链，否则正常
          // 起播后切音质会再次拿到 404 / 试听片段，绕过试听过滤。
          playUrl = await _resolveNeteasePlayUrl(song, planned);
        } else {
          playUrl = await _api.songUrl(
            song,
            quality: planned,
            hashOnly: _isPersonalFmActive,
          );
        }
        if (playUrl.url.isEmpty) {
          throw Exception('当前音质暂时没有可播放地址');
        }
        url = playUrl.url;
        networkUrl = playUrl.url;
        // 切音质同样刷新实际档位，避免副标题沿用切换前的状态。
        _currentActualBr = playUrl.actualBr;
        _currentActualFormat = playUrl.actualFormat;
      }
      await _serializeSourceChange(() async {
        if (requestSerial != _playRequestSerial) return;
        await _loadSongIntoHandler(
          song: song,
          url: url,
          queueSongs: queue,
          queueIndex: currentIndex,
        );
        if (requestSerial != _playRequestSerial) return;
        if (targetPosition > Duration.zero) {
          await _audioHandler.seek(_clampPosition(targetPosition));
          if (requestSerial != _playRequestSerial) return;
        }
        _resumePosition = null;
        await _setSwitchMuted(false);
        if (requestSerial != _playRequestSerial) return;
        if (resumePlayback) {
          await _startPlayback(
            expectedIntent: intentSerial,
            expectedRequest: requestSerial,
          );
          if (requestSerial != _playRequestSerial) return;
        }
        // 切音质稳定播放后再后台缓存
        final cacheUrl = networkUrl;
        if (cacheUrl != null) {
          _schedulePlayCache(song, planned, cacheUrl);
        }
      });
    } catch (error) {
      if (requestSerial == _playRequestSerial) {
        errorMessage = error.toString();
      }
    } finally {
      _finishSourceChange(requestSerial);
    }
  }

  Future<void> _setupAudioSessionListeners() async {
    try {
      final session = await _audioSessionProvider();
      await session.configure(_audioSessionConfiguration);
      // 路由快照源：桌面等不支持的平台保持 unknown（闸门不做路由拦截）。
      unawaited(_routeMonitor.start());
      _interruptionSub = session.interruptionEventStream.listen((event) {
        if (event.begin) {
          _autoResumeTimer?.cancel();
          _autoResumeSerial++;
          final wasPlaying =
              audioPlayer.playing ||
              _pendingPlaybackIntent == _playbackIntentSerial;
          final route = _currentRouteSnapshot();
          // just_audio 的自动打断已关闭，duck 的音量恢复也由这里接管。
          if (event.type == AudioInterruptionType.duck) {
            if (audioInterruptionEnabled) {
              if (!_isDucking) {
                _isDucking = true;
                unawaited(_updateAttenuatedVolume());
              }
              _guard.recordInterruptionBegin(
                InterruptionPhase.ducked,
                wasPlaying: wasPlaying,
                currentRoute: route,
              );
            }
            return;
          }
          // 音频焦点丢失可能没有单独的 duck 结束事件。
          _restoreDuckedVolume();
          if (audioInterruptionEnabled) {
            // pause 对应瞬时焦点丢失（来电等）；unknown 对应永久丢失。
            // 永久丢失没有 end 事件，直到重新申请焦点成功——这正是
            // 「点了播放没反应」死锁（B1）的来源，由 guard 的
            // userTap 永远放行 + recordUserPlay 清除焦点阶段来修复。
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
            _scheduleAutomaticResume(const Duration(milliseconds: 300));
          }
        } else {
          final wasPlayingAtBegin = _guard.resumeAfterInterruption;
          _guard.recordInterruptionEnd(
            permanentLossResolved: event.type == AudioInterruptionType.unknown,
          );
          _restoreDuckedVolume();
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
            _scheduleAutomaticResume(const Duration(milliseconds: 500));
          }
        }
      });
      _becomingNoisySub = session.becomingNoisyEventStream.listen((_) {
        _handleRouteAbandoned('becomingNoisy');
      });
      // 设备层由 AudioRouteMonitor 接管：becomingNoisy 快通道之外
      // 新增设备移除兜底（B2），新增输出设备防抖确认为 ready（B5）。
      // 原有 devicesStream 全量差集 + 不查 isOutput/含 SCO 的旧实现废弃。
      _routeChangeSub = _routeMonitor.changes.listen(_handleRouteChange);
    } catch (error) {
      // AudioSession 不可用（桌面平台等）：记录日志并保持 guard 的
      // unknown 路由策略，不再静默丢弃（B8）。
      debugPrint('[KA Music][audio] setup listeners failed: $error');
    }
  }

  /// 路由事件分发（AudioRouteMonitor 的唯一消费入口）。
  void _handleRouteChange(AudioRouteChange change) {
    switch (change.reason) {
      case AudioRouteChangeReason.abandoned:
        // becomingNoisy 缺席时的兜底通道（B2）：与快通道同一处理，幂等。
        _handleRouteAbandoned(change.context ?? 'device-removed');
      case AudioRouteChangeReason.ready:
        _handleRouteReady(change);
      case AudioRouteChangeReason.snapshot:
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
      _restoreDuckedVolume();
      _guard.recordPause(PauseCause.disconnect, route);
      // B6：跨进程持久化，重启后的自启动流程不得在扬声器上恢复。
      _persistDisconnectPause(true);
      return;
    }
    // B7 修复：断连后的行为不再与「阻止打断」开关耦合。
    // 原实现里「阻止打断 + 关闭断开暂停」会完全忽略拔耳机，
    // 音乐从扬声器继续放；现在无论焦点策略如何都走暂停，
    // 仅在开启 autoResumeAfterInterruption 时按兼容旧行为恢复。
    final wasPlaying =
        audioPlayer.playing ||
        _pendingPlaybackIntent == _playbackIntentSerial;
    unawaited(_enginePause(userInitiated: false));
    if (wasPlaying) {
      // 兼容旧行为：按打断语义记录，随后可恢复（含在扬声器上恢复，
      // 这是用户显式关闭「断开停止播放」后选择的行为）。
      _guard.recordPause(PauseCause.interruption, route);
      if (autoResumeAfterInterruption && currentSong != null) {
        _scheduleAutomaticResume(const Duration(milliseconds: 500));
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

    // 断连暂停后的自动续播（含 B4 的 deferred 唤醒）。
    if (disconnectResolved &&
        autoResumeAfterInterruption &&
        currentSong != null &&
        !audioPlayer.playing) {
      _scheduleAutomaticResume(const Duration(milliseconds: 300));
    }

    // 连接新设备自动播放（用户显式开启才生效）。
    if (autoPlayOnDeviceConnected &&
        currentSong != null &&
        !audioPlayer.playing &&
        _guard.focus == InterruptionPhase.none) {
      _scheduleAutomaticResume(const Duration(milliseconds: 300));
    }

    // 车机刚建立连接时接收端可能尚未注册完成：先主动刷新一次，
    // 再延迟补发一次，避免第二次连接后一直收不到歌词（#161）。
    _announceBluetoothLyrics();
    _scheduleBluetoothLyricsAnnouncement();
  }

  /// 统一的引擎暂停出口：打上「本应用主动暂停」时间戳，
  /// 供 [_detectUnexpectedEnginePause] 区分系统被动暂停。
  Future<void> _enginePause({bool userInitiated = true}) async {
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
    final snapshot = await _routeMonitor.refresh();
    // 异步查询期间可能已开始新播放/自然播完/已有归因：放弃本次判定。
    if (intentSerial != _playbackIntentSerial ||
        audioPlayer.playing ||
        audioPlayer.processingState == ProcessingState.completed ||
        _guard.lastPause != null) {
      debugPrint('[KA Music][gate] pause probe superseded; skip');
      return;
    }
    final lostExternal = routeBefore.known &&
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
    _autoResumeSerial++;
    _playbackIntentSerial++;
  }

  /// 通知栏/锁屏/耳机键的暂停（经 handler 转发）：等同用户暂停，
  /// 阻断此后所有自动恢复。
  void _handleExternalPause() {
    _cancelAutomaticResume();
    _guard.recordPause(PauseCause.user, _currentRouteSnapshot());
  }

  /// 用户显式播放入口的安全清理（I3/I4）。
  void _handleManualPlay() {
    _cancelAutomaticResume();
    // 清除断连/用户暂停挂起；焦点阶段若被永久抢占，由随后
    // handler.play 内的 setActive(true) 重新申请并恢复。
    _guard.recordUserPlay();
    _restoreDuckedVolume();
    _persistDisconnectPause(false);
  }

  /// 持久化/清除「因断连暂停」标记（B6）。
  void _persistDisconnectPause(bool paused) {
    unawaited(
      SharedPreferences.getInstance()
          .then((prefs) => prefs.setBool(_disconnectPauseKey, paused))
          .catchError((Object error) {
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

  /// 当前路由快照（C3 接入 AudioRouteMonitor 后返回实时值）。
  AudioRouteSnapshot _currentRouteSnapshot() {
    return _routeMonitor.current;
  }

  void _restoreDuckedVolume() {
    if (!_isDucking) return;
    _isDucking = false;
    unawaited(_updateAttenuatedVolume());
  }

  Future<void> _setSwitchMuted(bool muted) async {
    if (_isSwitchMuted == muted) return;
    _isSwitchMuted = muted;
    await _updateAttenuatedVolume();
  }

  Future<void> _updateAttenuatedVolume() async {
    final current = audioPlayer.volume;
    // 切歌静音和系统压低音量共用一个原值，避免把临时音量当作原值。
    // 若外部已经修改音量，则采用新值。
    final base = current == _appliedAttenuation
        ? _volumeBeforeAttenuation!
        : current;
    final attenuation = _isSwitchMuted || _isDucking;
    final target = _isSwitchMuted
        ? 0.0
        : _isDucking
        ? base / 2
        : base;
    _volumeBeforeAttenuation = attenuation ? base : null;
    _appliedAttenuation = attenuation ? target : null;
    if (target == current) return;
    try {
      await audioPlayer.setVolume(target);
    } catch (error) {
      debugPrint('[KA Music][playback] set volume failed: $error');
    }
  }

  void _scheduleAutomaticResume(
    Duration delay, {
    PlayOrigin origin = PlayOrigin.automatic,
  }) {
    _autoResumeTimer?.cancel();
    final serial = ++_autoResumeSerial;
    final intentSerial = _playbackIntentSerial;
    _autoResumeTimer = Timer(delay, () async {
      await _audioSessionReady;
      if (serial != _autoResumeSerial ||
          audioPlayer.playing ||
          isPreparing ||
          _isChangingSource ||
          currentSong == null) {
        return;
      }
      await _startPlayback(
        expectedIntent: intentSerial,
        origin: origin,
      );
    });
  }

  /// 根据打断设置生成 AudioSessionConfiguration。
  ///
  /// 阻止打断时使用 [AndroidAudioFocusGainType.gain] 并禁用 androidWillPauseWhenDucked，
  /// 向系统声明不希望被其他 App 打断。同时配合 interruptionEventStream 中的
  /// 主动恢复播放作为双保险。
  AudioSessionConfiguration get _audioSessionConfiguration {
    if (audioInterruptionEnabled) {
      return const AudioSessionConfiguration.music();
    }
    // 阻止打断模式：声明需要独占音频焦点，不因降音暂停
    return const AudioSessionConfiguration(
      androidAudioAttributes: AndroidAudioAttributes(
        contentType: AndroidAudioContentType.music,
        usage: AndroidAudioUsage.media,
      ),
      androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
      // 不因其他 App 降音而暂停
      androidWillPauseWhenDucked: false,
    );
  }

  Future<void> setAudioInterruptionEnabled(bool enabled) async {
    if (audioInterruptionEnabled == enabled) return;
    audioInterruptionEnabled = enabled;
    if (!enabled) _restoreDuckedVolume();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_audioInterruptionEnabledSettingKey, enabled);
    // 设置变更后立即重新配置 AudioSession，使新策略生效
    unawaited(_reconfigureAudioSession());
    notifyListeners();
  }

  /// 重新配置 AudioSession 以应用最新的打断策略。
  Future<void> _reconfigureAudioSession() async {
    try {
      final session = await _audioSessionProvider();
      await session.configure(_audioSessionConfiguration);
    } catch (_) {
      // AudioSession not available on this platform
    }
  }

  Future<void> setAutoResumeAfterInterruption(bool enabled) async {
    if (autoResumeAfterInterruption == enabled) return;
    autoResumeAfterInterruption = enabled;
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
      final song = currentSong;
      if (song != null) {
        await _syncDesktopLyricsVisibility();
      }
    } else {
      await _desktopLyrics.hide();
    }
  }

  bool get _shouldShowDesktopLyrics {
    return desktopLyricsEnabled &&
        (_desktopLyricsPreviewVisible ||
            (!_desktopLyricsUserDismissed &&
                currentSong != null &&
                !_isAppForeground));
  }

  Future<void> _syncDesktopLyricsVisibility() async {
    if (!_shouldShowDesktopLyrics) {
      await _desktopLyrics.hide();
      return;
    }

    final song = currentSong;
    if (song == null) return;
    final shown = await _desktopLyrics.show(
      title: song.title,
      artist: song.artist,
    );
    if (shown) {
      _syncDesktopLyrics();
      _syncDesktopPlayState();
      _syncDesktopKaraokeProgress();
    }
  }

  void _syncDesktopLyrics() {
    if (!_shouldShowDesktopLyrics) return;
    final index = activeLyricIndex;
    if (lyrics.isEmpty) {
      _desktopLyrics.updateLyrics(current: '', next: '');
      return;
    }
    final current = lyrics[index.clamp(0, lyrics.length - 1)].text;
    final nextIndex = index + 1;
    final next = nextIndex < lyrics.length ? lyrics[nextIndex].text : '';
    _desktopLyrics.updateLyrics(current: current, next: next);
  }

  void _syncDesktopPlayState() {
    if (!_shouldShowDesktopLyrics) return;
    _desktopLyrics.updatePlayState(isPlaying: isPlaying);
  }

  int _lastDesktopLyricIndex = -1;
  int _lastSuperLyricIndex = -1;
  // 初始为 false：App 启动时通常处于暂停态，若初始为 true，
  // 首个 position tick 就会向系统发送一次无意义的 stop/playstate 广播。
  bool _lastSuperLyricPlaying = false;
  int _lastBluetoothLyricIndex = -1;
  bool _lastBluetoothPlaying = false;

  void _maybeSyncDesktopLyricFromPosition() {
    if (!_shouldShowDesktopLyrics || lyrics.isEmpty) return;
    final index = activeLyricIndex;
    if (index != _lastDesktopLyricIndex) {
      _lastDesktopLyricIndex = index;
      _syncDesktopLyrics();
    }
    // Karaoke progress for current line
    _syncDesktopKaraokeProgress();
  }

  void _syncSuperLyricFromPosition() {
    if (currentSong == null) return;
    if (lyrics.isEmpty) {
      // 无歌词时仅处理播放状态变化
      if (!isPlaying && _lastSuperLyricPlaying) {
        _lastSuperLyricPlaying = false;
        _lastSuperLyricIndex = -1;
        unawaited(_superLyric.sendStop());
      } else if (isPlaying && !_lastSuperLyricPlaying) {
        _lastSuperLyricPlaying = true;
      }
      return;
    }
    final index = activeLyricIndex;
    // 行变化且正在播放 → 发歌词
    final lineChanged = isPlaying && (index != _lastSuperLyricIndex);
    // 从暂停切到播放 → 重新发送当前行
    final resumed = isPlaying && !_lastSuperLyricPlaying;
    if (lineChanged || resumed) {
      _lastSuperLyricIndex = index;
      _lastSuperLyricPlaying = true;
      final clampedIndex = index.clamp(0, lyrics.length - 1);
      final line = lyrics[clampedIndex];
      final lineEndTime =
          line.time +
          (line.duration ??
              _estimatedLineDuration(clampedIndex) ??
              Duration.zero);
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
  void _syncBluetoothLyricsFromPosition() {
    if (!bluetoothLyricsEnabled) return;
    if (currentSong == null) return;
    final index = lyrics.isEmpty ? -1 : activeLyricIndex;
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
  void _announceBluetoothLyrics() {
    if (!bluetoothLyricsEnabled || currentSong == null) return;
    _lastBluetoothLyricIndex = -1;
    _pushBluetoothLyricForCurrentLine(force: true, forcePlayState: true);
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
    final resolvedIndex = index ?? (lyrics.isEmpty ? -1 : activeLyricIndex);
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
    final lineChanged = force || prevIndex != _lastBluetoothLyricIndex;
    if (lineChanged) {
      unawaited(
        _bluetoothLyrics.broadcastMetaChanged(
          title: song.title,
          artist: song.artist,
          album: song.albumName,
          lyric: lyricText,
          position: position,
          duration: song.duration ?? Duration.zero,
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
          duration: song.duration ?? Duration.zero,
          playing: isPlaying,
        ),
      );
    }
  }

  void _syncDesktopKaraokeProgress() {
    if (!_shouldShowDesktopLyrics || lyrics.isEmpty) return;
    final index = activeLyricIndex;
    final line = lyrics[index.clamp(0, lyrics.length - 1)];
    final position = lyricPosition;
    final lineDuration = line.duration ?? _estimatedLineDuration(index);

    if (line.words.isEmpty) {
      // No word-level data: estimate progress from line duration
      final lineStart = line.time.inMilliseconds;
      final lineDurationMs = lineDuration?.inMilliseconds ?? 0;
      if (lineDurationMs > 0) {
        final elapsed = position.inMilliseconds - lineStart;
        final progress = (elapsed / lineDurationMs).clamp(0.0, 1.0);
        _desktopLyrics.updateKaraokeProgress(
          progress: progress,
          lineDuration: lineDuration,
          isPlaying: isPlaying,
        );
      } else {
        _desktopLyrics.updateKaraokeProgress(
          progress: 1.0,
          lineDuration: null,
          isPlaying: isPlaying,
        );
      }
    } else {
      // Word-level: find active word and compute progress
      final lineStart = line.time.inMilliseconds;
      final lineDurationMs = lineDuration?.inMilliseconds ?? 0;
      if (lineDurationMs > 0) {
        final elapsed = position.inMilliseconds - lineStart;
        final progress = (elapsed / lineDurationMs).clamp(0.0, 1.0);
        _desktopLyrics.updateKaraokeProgress(
          progress: progress,
          lineDuration: lineDuration,
          isPlaying: isPlaying,
        );
      }
    }
  }

  Duration? _estimatedLineDuration(int index) {
    if (index < 0 || index >= lyrics.length) {
      return null;
    }
    final explicit = lyrics[index].duration;
    if (explicit != null && explicit > Duration.zero) {
      return explicit;
    }
    if (index + 1 < lyrics.length) {
      final nextDuration = lyrics[index + 1].time - lyrics[index].time;
      if (nextDuration > Duration.zero) {
        return nextDuration;
      }
    }
    if (duration > lyrics[index].time) {
      final tailDuration = duration - lyrics[index].time;
      if (tailDuration > Duration.zero) {
        return tailDuration;
      }
    }
    return null;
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

  void setAppForeground(bool isForeground) {
    if (isForeground) {
      // 点开软件或切回前台时，重置用户本次临时关闭悬浮窗的标记，恢复自启动
      _desktopLyricsUserDismissed = false;
    } else {
      // 退到后台时立刻落盘一次完整队列。系统可能在任意时刻回收进程，
      // 只依赖 500ms 防抖 + dispose 会导致「歌曲存了、队列丢了」，
      // 重启后队列退化成单曲，无法在歌单内切歌。
      _queueSaveTimer?.cancel();
      unawaited(_persistQueueState());
    }
    if (_isAppForeground == isForeground) return;
    _isAppForeground = isForeground;
    if (isForeground) {
      // 用户重新打开应用时，车机可能早已连接，不会再有 devicesStream 事件。
      _scheduleBluetoothLyricsAnnouncement(
        delay: const Duration(milliseconds: 300),
      );
    }
    if (desktopLyricsEnabled) {
      _desktopLyrics.setAppForeground(isForeground: isForeground);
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
      return;
    }
    // 用户在桌面歌词悬浮窗点击“关闭”按钮：仅临时隐藏本次后台悬浮窗，
    // 不修改持久化设置开关 desktopLyricsEnabled，保证下次“点开软件自启动”。
    _desktopLyricsUserDismissed = true;
    _desktopLyricsPreviewVisible = false;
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
    _sleepTimerEnd = DateTime.now().add(duration);
    sleepTimerRemaining = duration;
    notifyListeners();

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final end = _sleepTimerEnd;
      if (end == null) return;
      final remaining = end.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        if (_sleepFinishCurrentSongOption) {
          _sleepTimer?.cancel();
          _sleepTimer = null;
          _sleepTimerEnd = null;
          _sleepFinishCurrentSong = true;
          notifyListeners();
        } else {
          _executeSleepTimer();
        }
      } else {
        sleepTimerRemaining = remaining;
        notifyListeners();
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
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepFinishCurrentSong = false;
    _sleepFinishCurrentSongOption = false;
    sleepTimerRemaining = null;
    notifyListeners();
    // 睡眠定时到点：按完成语义记录，阻断其后一切自动恢复。
    _guard.recordPause(PauseCause.completion, _currentRouteSnapshot());
    unawaited(_enginePause());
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
    allowLosslessOnBluetooth =
        prefs.getBool(_allowLosslessOnBluetoothSettingKey) ??
        allowLosslessOnBluetooth;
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
    final savedPendingMs = prefs.getInt(_pendingListenTimeKey) ?? 0;
    if (savedPendingMs > 0) {
      _pendingListenTime = Duration(milliseconds: savedPendingMs);
      // 这部分时长在上次运行中已经计入本地统计，水位对齐避免重复累加。
      _lastStatsFlush = _pendingListenTime;
    }
    bluetoothLyricsTitleSyncEnabled =
        prefs.getBool(_bluetoothLyricsTitleSyncSettingKey) ?? true;
    // 跨重启恢复断连挂起：磁盘标记必须进入内存闸门，否则「开机自启播放」
    // 与系统媒体入口会在扬声器上放行（B6 的跨重启语义）。
    if (prefs.getBool(_disconnectPauseKey) ?? false) {
      _guard.recordPause(PauseCause.disconnect, _currentRouteSnapshot());
      debugPrint('[KA Music][gate] restored disconnect hold from disk');
    }
    _audioHandler.setBluetoothLyricsTitleSync(
      bluetoothLyricsEnabled && bluetoothLyricsTitleSyncEnabled,
    );
    playbackSpeed = prefs.getDouble(_playbackSpeedSettingKey) ?? playbackSpeed;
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
    if (equalizerLevels.length != config.bands.length) {
      equalizerLevels = _levelsForBandCount(
        equalizerLevels,
        config.bands.length,
      );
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

  Future<void> _applyVolumeNormalization() async {
    if (!isAudioEffectsSupported) {
      return;
    }

    await _audioEffects.configureVolumeNormalization(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
      enabled: volumeNormalizationEnabled,
    );
  }

  void _syncListeningTimeTracker() {
    final shouldTrack =
        addListeningTimeEnabled && isPlaying && currentSong != null;
    if (shouldTrack) {
      _listenTimeStartedAt ??= DateTime.now();
      _listenTimeTimer ??= Timer.periodic(
        _listenTimeCheckInterval,
        (_) => unawaited(_onListenTimeTick()),
      );
      return;
    }

    _pauseListeningTimeTracker();
  }

  /// 每 15 秒一次：独立累计本地统计，并按 5 分钟周期向服务端上报。
  Future<void> _onListenTimeTick() async {
    // 本地统计与本地上报互不影响：先落盘，再尝试上报。
    await _flushListenStats();
    await _maybeReportListeningTime();
  }

  void _pauseListeningTimeTracker() {
    final startedAt = _listenTimeStartedAt;
    if (startedAt != null) {
      _pendingListenTime += DateTime.now().difference(startedAt);
      _listenTimeStartedAt = null;
      SharedPreferences.getInstance()
          .then((prefs) {
            prefs.setInt(
              _pendingListenTimeKey,
              _pendingListenTime.inMilliseconds,
            );
          })
          .catchError((_) {});
      // 暂停/切歌时立刻把已听时长结进本地统计，避免只听了十几秒就退出
      // 导致这段时间完全没有被记录。
      unawaited(_flushListenStats());
    }
    _listenTimeTimer?.cancel();
    _listenTimeTimer = null;
  }

  /// 把尚未计入本地统计的听歌时长增量写入统计。
  ///
  /// 与服务端上报完全解耦：接口失败、未登录、离线播放都不影响本地统计。
  Future<void> _flushListenStats() async {
    final tracked = _trackedListeningTime();
    final delta = tracked - _lastStatsFlush;
    if (delta < const Duration(seconds: 1)) return;
    _lastStatsFlush = tracked;
    try {
      await _statsService.addListenTime(delta);
    } catch (_) {
      // 写盘失败时回退基准，下次继续尝试
      _lastStatsFlush -= delta;
    }
  }

  void _resetListeningTimeTracker() {
    _listenTimeStartedAt = null;
    _pendingListenTime = Duration.zero;
    _lastStatsFlush = Duration.zero;
    _gradeLedgerSeconds = 0;
    _gradeLedgerSession = null;
    _listenTimeTimer?.cancel();
    _listenTimeTimer = null;
    SharedPreferences.getInstance()
        .then((prefs) {
          prefs.remove(_pendingListenTimeKey);
        })
        .catchError((_) {});
  }

  Duration _trackedListeningTime() {
    final startedAt = _listenTimeStartedAt;
    if (startedAt == null) {
      return _pendingListenTime;
    }
    return _pendingListenTime + DateTime.now().difference(startedAt);
  }

  Future<void> _maybeReportListeningTime() async {
    if (_isReportingListenTime || !addListeningTimeEnabled) {
      return;
    }
    if (_trackedListeningTime() < _listenTimeReportInterval) {
      return;
    }

    _isReportingListenTime = true;
    try {
      // 先把服务端上报前已累积的本地时长结清，避免上报成功后水位跳变
      // 让后续增量算成负数而丢失。
      await _flushListenStats();
      // 上报模式需要同时传 d_sec（服务端基线累计秒数）与 diff_sec（新增秒数），
      // 否则接口只会查询听歌等级而不会累加时长。先查询基线再上报。
      final deltaSeconds = _listenTimeReportInterval.inSeconds;
      final sessionKey = _api.clientSessionId;
      if (_gradeLedgerSession != sessionKey) {
        _gradeLedgerSeconds = 0;
        _gradeLedgerSession = sessionKey;
      }
      final serverSeconds = await _api.listeningGradeSeconds();
      if (serverSeconds == null) {
        throw StateError('听歌等级基线无效');
      }
      final baseline = serverSeconds > _gradeLedgerSeconds
          ? serverSeconds
          : _gradeLedgerSeconds;
      final accepted = await _api.reportListeningTime(
        baselineSeconds: baseline,
        deltaSeconds: deltaSeconds,
      );
      if (!accepted) {
        throw StateError(
          '听歌等级时长上报被服务端拒绝 (d_sec=$baseline, diff_sec=$deltaSeconds)',
        );
      }
      _gradeLedgerSeconds = baseline + deltaSeconds;
      // 本地统计已由 _flushListenStats 独立累计，这里只清算上报水位。
      final stillPlaying = isPlaying && currentSong != null;
      final remainder = _trackedListeningTime() - _listenTimeReportInterval;
      _pendingListenTime = remainder > Duration.zero
          ? remainder
          : Duration.zero;
      _listenTimeStartedAt = stillPlaying ? DateTime.now() : null;
      // 上报水位与本地统计水位一起归零对齐
      _lastStatsFlush = _pendingListenTime;
      if (!stillPlaying) {
        _listenTimeTimer?.cancel();
        _listenTimeTimer = null;
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_pendingListenTimeKey);
    } catch (error) {
      // 服务端失败不影响本地统计，只记录日志
      debugPrint('[KA Music][listen-time] report failed: $error');
    } finally {
      _isReportingListenTime = false;
    }
  }

  void _schedulePlayCache(Song song, AudioQuality quality, String networkUrl) {
    _playCacheTimer?.cancel();
    _playCacheTimer = Timer(const Duration(seconds: 15), () {
      if (currentSong?.hash != song.hash || !isPlaying) {
        return;
      }
      unawaited(
        downloadController?.cacheForPlayback(song, quality, networkUrl),
      );
    });
  }

  Song? _previousSong() {
    if (queue.isEmpty) {
      return null;
    }

    final index = currentIndex;
    if (_isPersonalFmActive) {
      if (index > 0) {
        return queue[index - 1];
      }
      return null;
    }
    if (playbackMode == PlaybackMode.shuffle) {
      final currentIdentity = currentSong == null
          ? null
          : _songIdentity(currentSong!);
      final prevIdentity = _shuffleCycle.previous(
        queue.map(_songIdentity).where((identity) => identity.isNotEmpty),
        current: currentIdentity,
      );
      if (prevIdentity == null) return null;
      return queue.firstWhere(
        (song) => _songIdentity(song) == prevIdentity,
        orElse: () => currentSong ?? queue.first,
      );
    }

    if (index > 0) {
      return queue[index - 1];
    }

    if (queue.length > 1) {
      return queue.last;
    }
    return null;
  }

  Song? _nextSong() {
    if (queue.isEmpty) {
      return currentSong;
    }

    final index = currentIndex;
    if (_isPersonalFmActive) {
      if (index >= 0 && index < queue.length - 1) {
        return queue[index + 1];
      }
      return null;
    }
    if (playbackMode == PlaybackMode.shuffle) {
      final currentIdentity = currentSong == null
          ? null
          : _songIdentity(currentSong!);
      final nextIdentity = _shuffleCycle.next(
        queue.map(_songIdentity).where((identity) => identity.isNotEmpty),
        current: currentIdentity,
      );
      if (nextIdentity == null) return currentSong;
      return queue.firstWhere(
        (song) => _songIdentity(song) == nextIdentity,
        orElse: () => currentSong ?? queue.first,
      );
    }

    if (index >= 0 && index < queue.length - 1) {
      return queue[index + 1];
    }

    // index == -1 说明当前歌曲不在队列里（重启后快照残缺、外部入口切歌等）。
    // 此时不能直接返回 queue.first：若它正好就是当前歌曲，「下一首」会永远
    // 原地重播同一首，表现为完全无法切歌。改为挑一首不同的歌。
    if (index < 0 && queue.length > 1) {
      final currentIdentity = currentSong == null
          ? ''
          : _songIdentity(currentSong!);
      final different = queue.firstWhere(
        (song) => _songIdentity(song) != currentIdentity,
        orElse: () => queue.first,
      );
      return different;
    }

    return queue.first;
  }

  bool get _isAtQueueEnd {
    final index = currentIndex;
    return index >= 0 && index == queue.length - 1;
  }

  Future<void> _loadNextPersonalFmBatch({required bool isOverplay}) async {
    final song = currentSong;
    if (!_isPersonalFmActive || song == null || !_isAtQueueEnd) {
      return;
    }
    if (_isLoadingPersonalFm) {
      return;
    }

    _isLoadingPersonalFm = true;
    final requestSerial = ++_personalFmRequestSerial;
    final intentSerial = _playbackIntentSerial;
    errorMessage = null;
    notifyListeners();
    try {
      var incoming = await _api.personalFm(
        hash: song.hash.isEmpty ? null : song.hash,
        songId: song.id.isEmpty ? null : song.id,
        playtime: smoothPosition.inSeconds,
        isOverplay: isOverplay,
      );
      if (requestSerial != _personalFmRequestSerial ||
          intentSerial != _playbackIntentSerial) {
        return;
      }
      if (!_isPersonalFmActive || currentSong != song || !_isAtQueueEnd) {
        return;
      }

      var additions = _personalFmAdditions(incoming, song);
      if (additions.isEmpty) {
        incoming = await _api.personalFm();
        if (requestSerial != _personalFmRequestSerial ||
            intentSerial != _playbackIntentSerial ||
            !_isPersonalFmActive ||
            currentSong != song ||
            !_isAtQueueEnd) {
          return;
        }
        additions = _personalFmAdditions(incoming, song);
      }
      if (additions.isEmpty) {
        errorMessage = '私人 FM 暂时没有新的推荐歌曲';
        return;
      }

      queue = [...queue, ...additions];
      await playSong(
        additions.first,
        queue: queue,
        preservePersonalFmSession: true,
        userInitiated: false,
      );
    } catch (error) {
      if (requestSerial == _personalFmRequestSerial) {
        errorMessage = error.toString();
      }
    } finally {
      if (requestSerial == _personalFmRequestSerial) {
        _isLoadingPersonalFm = false;
        notifyListeners();
      }
    }
  }

  String _songIdentity(Song song) {
    if (song.hash.isNotEmpty) {
      return 'hash:${song.hash}';
    }
    if (song.albumAudioId?.isNotEmpty == true) {
      return 'audio:${song.albumAudioId}';
    }
    return song.id.isEmpty ? '' : 'id:${song.id}';
  }

  bool _isSameQueue(List<Song> a, List<Song> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (_songIdentity(a[i]) != _songIdentity(b[i])) return false;
    }
    return true;
  }

  List<Song> _personalFmAdditions(List<Song> incoming, Song current) {
    final currentIdentity = _songIdentity(current);
    return incoming
        .where((song) {
          final identity = _songIdentity(song);
          return identity.isNotEmpty && identity != currentIdentity;
        })
        .take(5)
        .toList();
  }

  @override
  void dispose() {
    // 让仍在解析播放地址或等待切换音源的请求立即失效，避免销毁后继续更新状态。
    _playRequestSerial++;
    _cancelAutomaticResume();
    _pauseListeningTimeTracker();
    _stopPositionSaving();
    _queueSaveTimer?.cancel();
    _playCacheTimer?.cancel();
    _bluetoothAnnounceTimer?.cancel();
    _autoResumeTimer?.cancel();
    _sleepTimer?.cancel();
    _positionSub.cancel();
    _durationSub.cancel();
    _stateSub.cancel();
    _processingStateSub.cancel();
    _androidAudioSessionSub.cancel();
    _interruptionSub?.cancel();
    _becomingNoisySub?.cancel();
    _routeChangeSub?.cancel();
    _routeMonitor.dispose();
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
    unawaited(_audioHandler.close());
    unawaited(_desktopLyrics.hide());
    positionNotifier.dispose();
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

  /// 保存播放队列状态到本地存储（防抖 500ms）。
  void _saveQueueState() {
    _queueSaveTimer?.cancel();
    _queueSaveTimer = Timer(
      const Duration(milliseconds: _queueSaveDebounceMs),
      () => _persistQueueState(),
    );
  }

  /// 立即持久化播放队列、当前歌曲和播放模式。
  ///
  /// 队列、当前歌曲、播放模式必须作为**同一个 JSON 快照**写入：
  /// SharedPreferences 的多次写入不是原子的，一旦进程在中间被杀，
  /// 重启后就会出现「当前歌曲存在但队列丢了」的残缺状态，表现为
  /// 无法在歌单内切歌（下一首永远是它自己），必须重新进歌单点播。
  /// 队列快照的落盘载体。
  ///
  /// 曾经存在 SharedPreferences 里，但 Windows 版 `shared_preferences`
  /// 每次写入都会全量 `json.encode` + `writeAsStringSync` 重写整个首选项文件。
  /// 队列动辄 1664 首（约 600~800 KB），叠加歌词等缓存后首选项文件达到 2.9 MB，
  /// 于是每次切歌保存快照会同步阻塞 UI 约 140 ms（实测：队列序列化 40 ms +
  /// 全量编码 85 ms + 同步写盘 22 ms），表现为切歌瞬间卡顿。
  ///
  /// 改为独立文件异步写入：只写这一个快照，不再触碰其它数据。
  ///
  /// **必须使用独立命名空间**：`CacheService` 的 `clearAllCache()` 会清空
  /// 数据缓存目录；如果播放状态与它共用，用户在设置页点「清除缓存」就会把
  /// 队列快照和播放进度一起删掉。
  late final FileCacheStore _stateStore = FileCacheStore(
    namespace: 'playback_state',
  );

  /// 队列快照在 [FileCacheStore] 中的键。
  static const String _stateStoreKey = 'playback.state_snapshot';

  /// 播放进度在 [FileCacheStore] 中的键。
  static const String _positionStoreKey = 'playback.current_position';

  /// 历史上存放在 SharedPreferences 里的播放状态 key。
  ///
  /// 新实现迁到文件后必须把它们删掉：首选项文件里留着 600~800 KB 的队列副本，
  /// 其它任意一次 `setString` 仍会继续全量重写这份大文件，本 PR 的性能目标
  /// 就无法兑现。
  static const List<String> _legacyPlaybackPrefKeys = <String>[
    _stateKey,
    _queueKey,
    _currentSongKey,
    _currentPositionKey,
  ];

  /// 迁移完成后删除 SharedPreferences 里的旧播放状态。
  ///
  /// 只在新文件**已成功写入或读取**之后调用：删除失败或删除过早都会丢状态。
  /// 已确认迁移完成的标记放在首选项里，避免每次保存都重复尝试。
  static const String _legacyCleanupDoneKey = 'playback.legacy_cleanup_done';

  Future<void> _cleanupLegacyPlaybackPrefs(SharedPreferences prefs) async {
    if (prefs.getBool(_legacyCleanupDoneKey) == true) return;
    var allRemoved = true;
    for (final key in _legacyPlaybackPrefKeys) {
      if (!prefs.containsKey(key)) continue;
      try {
        await prefs.remove(key);
      } catch (_) {
        allRemoved = false;
      }
    }
    // 有任意一条没删掉就不写完成标记：下次启动还会再试，避免几百 KB 的
    // 旧快照永久留在首选项里。
    if (!allRemoved) return;
    try {
      await prefs.setBool(_legacyCleanupDoneKey, true);
    } catch (_) {}
  }

  /// 立即持久化播放队列、当前歌曲和播放模式。
  ///
  /// 队列、当前歌曲、播放模式必须作为**同一个 JSON 快照**写入：
  /// 分多次写不是原子的，一旦进程在中间被杀，重启后就会出现
  /// 「当前歌曲存在但队列丢了」的残缺状态，表现为无法在歌单内切歌
  /// （下一首永远是它自己），必须重新进歌单点播。
  Future<void> _persistQueueState() async {
    final song = currentSong;
    final snapshot = jsonEncode({
      'mode': playbackMode.name,
      'currentSong': song?.toCache(),
      'queue': queue.map((s) => s.toCache()).toList(),
      if (_queueOrigin != null) 'origin': _queueOrigin!.toJson(),
    });
    // 单条原子写（文件侧先写临时文件再 rename），不阻塞其它首选项。
    final wrote = await _stateStore.writeString(_stateStoreKey, snapshot);
    if (!wrote) {
      // 文件写失败时退回首选项，保证至少能恢复队列。
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_stateKey, snapshot);
      } catch (error) {
        debugPrint('[KA Music][playback] queue snapshot save failed: $error');
      }
      // 未能迁到文件：保留 legacy key，等下次成功写入再清理。
      return;
    }

    // 进度单独保存：高频更新时无需重写整个队列。
    // 恢复音源尚未加载时不能用播放器的 0 位置覆盖磁盘里待恢复的进度。
    //
    // 同样写文件而非 SharedPreferences：Windows 版每次 setString 都会全量
    // 重编码并同步写盘（首选项文件 3 MB 时单次约 140 ms），而进度每 5 秒
    // 就要写一次，放在首选项里等于周期性地卡 UI。
    final record = _buildPositionRecord();
    if (record != null) {
      await _stateStore.writeString(_positionStoreKey, record);
    } else if (song == null && _audioHandler.loadedSong == null) {
      // 确实没有任何歌曲时才清除记录；有当前歌曲但音源未加载时保持原值，
      // 否则退到后台会把磁盘上待恢复的进度（如 120 秒）抹成 0。
      await _stateStore.remove(_positionStoreKey);
    }

    // 快照已落到文件，现在可以安全清理首选项里的旧副本。
    try {
      final prefs = await SharedPreferences.getInstance();
      await _cleanupLegacyPlaybackPrefs(prefs);
    } catch (_) {}
    // 旧版本的分散字段不再写入：歌单动辄上千首，写多份副本会显著拖慢
    // 主线程外的序列化，也更容易在写入中途被杀导致状态残缺。
  }

  /// 启动定时保存播放进度（每 5 秒）。
  void _startPositionSaving() {
    _positionSaveTimer?.cancel();
    _positionSaveTimer = Timer.periodic(_positionSaveInterval, (_) {
      _saveCurrentPosition();
    });
  }

  /// 保存当前播放进度。
  ///
  /// 进度必须与歌曲绑定（hash + 毫秒）一起存：只存毫秒的话，切歌与写盘
  /// 交错时会把这个位置错配到下一首歌上，重进软件就跳到错误位置。
  void _saveCurrentPosition() {
    final payload = _buildPositionRecord();
    if (payload == null) return;
    // 写独立文件：进度每 5 秒写一次，若走 SharedPreferences 会周期性
    // 触发整个首选项文件（数 MB）的全量重编码与同步写盘。
    // 文件存储不可用时退回首选项，与 _readSavedPosition 的 prefs 回退配套，
    // 避免进度静默丢失。
    unawaited(() async {
      final wrote = await _stateStore.writeString(
        _positionStoreKey,
        payload,
      );
      if (wrote) return;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_currentPositionKey, payload);
      } catch (_) {}
    }());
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

  /// 读取磁盘上保存的播放进度，返回 null 表示没有可用进度。
  ///
  /// 新版存在独立文件里；旧版在首选项中，读不到时回退，保证升级后
  /// 仍能恢复上次的播放位置。
  Future<Duration?> _readSavedPosition(
    SharedPreferences prefs,
    String? songHash,
  ) async {
    final stored = await _stateStore.readString(_positionStoreKey);
    final raw = stored ?? prefs.get(_currentPositionKey);
    return parseSavedPosition(raw, songHash);
  }

  /// 停止定时保存播放进度。
  void _stopPositionSaving() {
    _positionSaveTimer?.cancel();
    _positionSaveTimer = null;
  }

  /// 同步保存当前播放状态（用于 dispose 时紧急保存）。
  void persistCurrentStateSync() {
    _persistQueueState();
    _saveCurrentPosition();
  }

  /// 用服务端「继续播放」列表填充队列并定位到第一首（不自动播放）。
  void restoreFromServerQueue(List<Song> songs) {
    if (songs.isEmpty || currentSong != null) return;
    queue = List<Song>.of(songs);
    currentSong = songs.first;
    position = Duration.zero;
    positionNotifier.value = Duration.zero;
    // 服务端「继续播放」不提供精确到毫秒的进度，清掉本地待恢复值，
    // 避免把上一次本地记录的进度套到这首歌上。
    _resumePosition = null;
    notifyListeners();
  }

  /// 从本地存储恢复播放队列、当前歌曲和播放进度。
  Future<bool> restoreQueueState() async {
    final requestSerial = _playRequestSerial;
    final prefs = await SharedPreferences.getInstance();
    if (requestSerial != _playRequestSerial) return false;

    String? modeName;
    List<Song> restoredQueue = const [];
    Song? restoredSong;
    QueueOrigin? restoredOrigin;

    // 优先读快照：队列/当前歌曲/模式是同一次写入，不会出现残缺组合。
    // 新版快照存在独立文件里；旧版在首选项中，读不到时回退，保证升级不丢队列。
    final fromFile = await _stateStore.readString(_stateStoreKey);
    String? snapshotJson = fromFile;
    snapshotJson ??= prefs.getString(_stateKey);
    if (snapshotJson != null && snapshotJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(snapshotJson);
        if (decoded is Map<String, dynamic>) {
          modeName = asString(decoded['mode']);
          restoredQueue = asList(decoded['queue'])
              .whereType<Map<String, dynamic>>()
              .map(Song.fromCache)
              .where((s) => s.hash.isNotEmpty)
              .toList();
          restoredOrigin = QueueOrigin.fromJson(decoded['origin']);
          final songJson = decoded['currentSong'];
          if (songJson is Map<String, dynamic>) {
            restoredSong = Song.fromCache(songJson);
          }
        }
      } catch (_) {}
    }

    // 兼容旧版本的分散字段（升级后首次启动）。
    if (modeName == null) {
      modeName = prefs.getString(_playbackModeKey);
    }
    if (restoredQueue.isEmpty) {
      final queueJson = prefs.getString(_queueKey);
      if (queueJson != null && queueJson.isNotEmpty) {
        try {
          final decoded = jsonDecode(queueJson);
          if (decoded is List) {
            restoredQueue = decoded
                .whereType<Map<String, dynamic>>()
                .map(Song.fromCache)
                .where((s) => s.hash.isNotEmpty)
                .toList();
          }
        } catch (_) {}
      }
    }
    if (restoredSong == null) {
      final songJson = prefs.getString(_currentSongKey);
      if (songJson != null && songJson.isNotEmpty) {
        try {
          final decoded = jsonDecode(songJson);
          if (decoded is Map<String, dynamic>) {
            restoredSong = Song.fromCache(decoded);
          }
        } catch (_) {}
      }
    }

    // 恢复播放模式
    if (modeName != null) {
      for (final mode in PlaybackMode.values) {
        if (mode.name == modeName) {
          playbackMode = mode;
          break;
        }
      }
    }

    // 恢复当前歌曲：队列里找不到时补进去，否则 currentIndex 为 -1，
    // 「下一首」会一直返回同一首，看起来就是无法切歌。
    if (restoredSong != null && restoredSong.hash.isNotEmpty) {
      final identity = _songIdentity(restoredSong);
      if (restoredQueue.isNotEmpty &&
          !restoredQueue.any((item) => _songIdentity(item) == identity)) {
        restoredQueue = List<Song>.of(restoredQueue)..add(restoredSong);
      }
      queue = restoredQueue.isEmpty
          ? [restoredSong]
          : List<Song>.of(restoredQueue);
      currentSong = restoredSong;
    } else if (restoredQueue.isNotEmpty) {
      queue = List<Song>.of(restoredQueue);
      currentSong = restoredQueue.first;
    }

    // 恢复播放进度：只接受与当前歌曲 hash 匹配的记录。
    // 旧版本只存毫秒值（int），升级后仍兼容读取。
    final savedPosition = await _readSavedPosition(prefs, currentSong?.hash);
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
    notifyListeners();

    // 新文件里已有快照：legacy 首选项副本不再需要，删掉以免它继续撑大首选项
    // 文件（否则其它任意一次 setString 仍会全量重写这份大文件）。
    // 仅在确认文件侧有数据时清理；从首选项恢复的首次启动不清理，
    // 交给下一次 _persistQueueState 写入成功后处理，避免升级途中丢状态。
    if (fromFile != null) {
      await _cleanupLegacyPlaybackPrefs(prefs);
    }

    // 队列残缺（只剩一首或为空）时按来源补全，保证能继续切歌。
    // 放在 notifyListeners 之后：界面先用已恢复内容渲染，补全后台完成。
    if (restoredOrigin != null && queue.length <= 1) {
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
    final song = currentSong;
    if (origin == null || song == null) return;
    final rebuildSerial = ++_queueRebuildSerial;
    // 记录发起重建时的队列快照：网络返回期间用户可能用「下一首播放」
    // 插入了新歌，不能直接用来源歌单把它们覆盖掉。
    final originalQueue = List<Song>.of(queue);
    try {
      final songs = await _fetchOriginSongs(origin);
      // 重建只跟「队列来源/当前歌曲」有关，与播放请求序号无关：
      // 恢复预加载会自增 _playRequestSerial，不能因此丢弃补全结果。
      if (rebuildSerial != _queueRebuildSerial ||
          _queueOrigin != origin ||
          currentSong != song ||
          songs.isEmpty) {
        return;
      }
      final identity = _songIdentity(song);
      final rebuilt = List<Song>.of(songs);
      if (!rebuilt.any((item) => _songIdentity(item) == identity)) {
        rebuilt.add(song);
      }
      queue = mergeRebuiltQueue(
        originalQueue: originalQueue,
        currentQueue: queue,
        rebuilt: rebuilt,
        currentSong: song,
      );
      if (playbackMode == PlaybackMode.shuffle) {
        _shuffleCycle.reset(
          queue.map(_songIdentity).where((identity) => identity.isNotEmpty),
          current: identity,
        );
      }
      await _audioHandler.setSongQueue(
        queueSongs: queue,
        queueIndex: currentIndex,
        currentSong: song,
      );
      _saveQueueState();
      notifyListeners();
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
    await _settingsRestored.future;
    final song = expectedSong ?? currentSong;
    if (song == null ||
        (expectedSong != null && !identical(currentSong, expectedSong))) {
      return;
    }
    final intentSerial = _playbackIntentSerial;
    final requestSerial = _beginSourceChange(
      playbackIntent: autoPlay ? intentSerial : null,
    );
    debugPrint(
      '[KA Music][playback] restore-request=$requestSerial begin '
      'autoPlay=$autoPlay',
    );
    climax = null;
    unawaited(_loadClimax(song));
    _lastResolvedQuality = null;

    // 在加载前保存恢复的进度（loadSong 会重置 position 为 0）。
    // 优先用磁盘上待应用的进度，其次才是内存中的 position。
    final restoredPosition = _resumePosition ?? position;
    notifyListeners();

    try {
      String url;
      final local = await downloadController?.localPathFor(song, audioQuality);
      if (requestSerial != _playRequestSerial) return;
      if (local != null) {
        url = local;
        _currentActualBr = null;
        _currentActualFormat = null;
      } else if (song.source == SongSource.local) {
        url = song.id;
        _currentActualBr = null;
        _currentActualFormat = null;
      } else {
        final playUrl = await _resolvePlayUrl(song);
        if (requestSerial != _playRequestSerial) return;
        if (playUrl.url.isEmpty) return;
        url = playUrl.url;
        _currentActualBr = playUrl.actualBr;
        _currentActualFormat = playUrl.actualFormat;
      }

      // 恢复音源与用户主动点歌共用同一串行队列。覆盖安装后，
      // 此预加载可能与“播放全部”同时发生；旧恢复请求一旦失效，
      // 不得再覆盖用户新选择的音源或播放状态。
      await _serializeSourceChange(() async {
        if (requestSerial != _playRequestSerial) return;
        await _loadSongIntoHandler(
          song: song,
          url: url,
          queueSongs: queue,
          queueIndex: currentIndex,
        );
        if (requestSerial != _playRequestSerial) return;

        // 跳转到保存的进度
        if (restoredPosition > Duration.zero) {
          await _audioHandler.seek(_clampPosition(restoredPosition));
          if (requestSerial != _playRequestSerial) return;
          _setPositionBase(_clampPosition(restoredPosition), playing: false);
        }
        // 进度已应用到音频引擎，清掉待恢复标记，避免后续再次跳转
        _resumePosition = null;

        unawaited(loadLyrics(song));
        _startPositionSaving();
        await _setSwitchMuted(false);
        if (requestSerial != _playRequestSerial) return;
        if (autoPlay) {
          await _startPlayback(
            expectedIntent: intentSerial,
            expectedRequest: requestSerial,
          );
          if (requestSerial != _playRequestSerial) return;
          // 记录播放历史与本地播放统计（后台执行，不阻塞播放）
          unawaited(_historyService.record(song));
          unawaited(_statsService.recordPlay(song));
        }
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
