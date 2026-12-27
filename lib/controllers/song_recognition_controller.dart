import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../services/song_recognition_service.dart';

enum SongRecognitionPhase {
  idle,
  requestingPermission,
  listening,
  matching,
  matched,
  noMatch,
  permissionDenied,
  unsupported,
  error,
}

class SongRecognitionController extends ChangeNotifier {
  SongRecognitionController({
    required SongRecognitionPlayback player,
    required AudioCaptureSource captureSource,
    required SongRecognitionProvider provider,
    SongMatchResolver? resolver,
    DateTime Function()? now,
  }) : _player = player,
       _captureSource = captureSource,
       _provider = provider,
       _resolver = resolver,
       _now = now ?? DateTime.now;

  static const int firstRoundBytes = 80 * 1000;
  static const int maximumPcmBytes = 160 * 1000;
  static const double _silentRmsThreshold = 0.005;
  static const double _lowVolumeRmsThreshold = 0.08;
  static const Duration _captureWatchdogDuration = Duration(seconds: 3);

  final SongRecognitionPlayback _player;
  final AudioCaptureSource _captureSource;
  final SongRecognitionProvider _provider;
  final SongMatchResolver? _resolver;
  final DateTime Function() _now;

  SongRecognitionPhase _phase = SongRecognitionPhase.idle;
  double _amplitude = 0.0;
  Duration _elapsed = Duration.zero;
  bool _lowVolumeHint = false;
  List<SongRecognitionCandidate> _candidates = const [];
  String? _errorMessage;
  bool _permissionPermanentlyDenied = false;
  bool _permissionRestricted = false;

  int _generation = 0;
  DateTime? _startedAt;
  Timer? _elapsedTimer;
  Timer? _captureWatchdog;
  StreamSubscription<AudioCaptureChunk>? _chunkSubscription;
  Uint8List? _pcmBuffer;
  int _pcmLength = 0;
  DateTime? _lowVolumeSince;
  bool _sawAudibleChunk = false;
  bool _firstRoundStarted = false;
  bool _firstRoundMatched = false;
  bool _secondRoundStarted = false;
  bool _limitReached = false;
  bool _limitFinalizing = false;
  Future<void>? _firstRoundFuture;
  _RecognitionEpoch? _epoch;
  bool _debugCanNotify = true;

  SongRecognitionPhase get phase => _phase;

  double get amplitude => _amplitude;

  Duration get elapsed => _elapsed;

  bool get isLowVolumeHint => _lowVolumeHint;

  List<SongRecognitionCandidate> get candidates => _candidates;

  SongRecognitionCandidate? get topCandidate =>
      _candidates.isEmpty ? null : _candidates.first;

  String? get errorMessage => _errorMessage;

  bool get isPermissionPermanentlyDenied => _permissionPermanentlyDenied;

  bool get isPermissionRestricted => _permissionRestricted;

  bool get isActive => switch (_phase) {
    SongRecognitionPhase.requestingPermission ||
    SongRecognitionPhase.listening ||
    SongRecognitionPhase.matching => true,
    _ => false,
  };

  /// Decodes signed little-endian PCM16 exactly once.
  ///
  /// The high byte must be masked before it is shifted. This keeps `0xFFFF`
  /// at `-1` instead of subtracting 65536 twice.
  static double calculatePcmRms(Uint8List pcm) {
    final sampleCount = pcm.length ~/ 2;
    if (sampleCount == 0) return 0.0;
    var sumSquares = 0.0;
    for (var offset = 0; offset < sampleCount * 2; offset += 2) {
      final sample = (pcm[offset] & 0xFF) | ((pcm[offset + 1] & 0xFF) << 8);
      final signedSample = sample >= 0x8000 ? sample - 0x10000 : sample;
      final normalized = signedSample / 32768.0;
      sumSquares += normalized * normalized;
    }
    return math.sqrt(sumSquares / sampleCount);
  }

  @override
  void dispose() {
    if (!_debugCanNotify) return;
    _debugCanNotify = false;
    final epoch = _epoch;
    _epoch = null;
    _generation++;
    _completeCancelToken(epoch);
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _captureWatchdog?.cancel();
    _captureWatchdog = null;
    unawaited(_chunkSubscription?.cancel());
    _chunkSubscription = null;
    _clearPcmBuffer();
    unawaited(_disposeEpoch(epoch));
    super.dispose();
  }

  Future<void> startRecognition() async {
    if (isActive || !_debugCanNotify) return;

    final generation = ++_generation;
    final epoch = _RecognitionEpoch(
      generation: generation,
      sessionId: 'song-recognition-${identityHashCode(this)}-$generation',
    );
    _epoch = epoch;
    _resetForStart();
    _pcmBuffer = Uint8List(maximumPcmBytes);
    _setPhase(SongRecognitionPhase.requestingPermission);

    try {
      if (!await _captureSource.isSupported()) {
        if (!_isCurrent(epoch)) return;
        _finishSimple(epoch, SongRecognitionPhase.unsupported);
        return;
      }
      var permission = await _captureSource.checkPermission();
      if (!_isCurrent(epoch)) return;
      if (permission != RecognitionPermissionStatus.granted) {
        permission = await _captureSource.requestPermission();
      }
      if (!_isCurrent(epoch)) return;
      if (permission != RecognitionPermissionStatus.granted) {
        _permissionPermanentlyDenied =
            permission == RecognitionPermissionStatus.permanentlyDenied;
        _permissionRestricted =
            permission == RecognitionPermissionStatus.restricted;
        _errorMessage = _permissionMessage(permission);
        _finishSimple(epoch, SongRecognitionPhase.permissionDenied);
        return;
      }

      final suspendFuture = _player.suspendForRecognition();
      epoch.suspendFuture = suspendFuture;
      final suspended = await suspendFuture;
      if (!_isCurrent(epoch)) return;
      epoch.playbackSuspended = suspended;

      _chunkSubscription = _captureSource.chunks.listen(
        (chunk) => _onChunk(epoch, chunk),
        onError: (Object error, StackTrace stack) {
          if (_isCaptureCancellation(error)) {
            unawaited(_cancelFromCapture(epoch));
          } else {
            unawaited(_fail(epoch, _captureErrorMessage(error)));
          }
        },
      );
      final started = await _captureSource.start(
        sampleRate: 8000,
        channels: 1,
        sessionId: epoch.sessionId,
      );
      if (!_isCurrent(epoch)) {
        await _captureSource.stop(sessionId: epoch.sessionId);
        return;
      }
      if (!started) {
        await _fail(epoch, '无法启动麦克风采集');
        return;
      }
      _startedAt = _now();
      _armCaptureWatchdog(epoch);
      _setPhase(SongRecognitionPhase.listening);
      _elapsedTimer = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => _tick(epoch),
      );
    } catch (error) {
      if (_isCurrent(epoch)) {
        await _fail(epoch, _captureErrorMessage(error));
      }
    }
  }

  Future<void> cancelRecognition() async {
    final epoch = _epoch;
    if (epoch == null && !isActive) return;
    _invalidateCurrentEpoch(epoch);
    await _stopCaptureOnly(epoch);
    _clearPcmBuffer();
    _setPhaseIfCurrent(epoch, SongRecognitionPhase.idle);
    await _resumeEpoch(epoch, resumeIfSuspended: true);
  }

  Future<void> playCandidate(SongRecognitionCandidate candidate) async {
    if (!candidate.hasPlayableHash) return;
    final epoch = _epoch;
    _invalidateCurrentEpoch(epoch);
    await _stopCaptureOnly(epoch);
    _clearPcmBuffer();
    if (epoch == null) {
      await _player.resumeAfterRecognition(shouldResume: false);
    } else {
      await _resumeEpoch(epoch, resumeIfSuspended: false);
    }
    await _player.playSong(candidate.song);
  }

  Future<bool> queueCandidateNext(SongRecognitionCandidate candidate) {
    if (!candidate.hasPlayableHash) return Future.value(false);
    return _player.addToQueue(candidate.song);
  }

  bool get isDisposed => !_debugCanNotify;

  void _resetForStart() {
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _captureWatchdog?.cancel();
    _captureWatchdog = null;
    _chunkSubscription?.cancel();
    _chunkSubscription = null;
    _phase = SongRecognitionPhase.idle;
    _amplitude = 0.0;
    _elapsed = Duration.zero;
    _lowVolumeHint = false;
    _candidates = const [];
    _errorMessage = null;
    _permissionPermanentlyDenied = false;
    _permissionRestricted = false;
    _startedAt = null;
    _clearPcmBuffer();
    _lowVolumeSince = null;
    _sawAudibleChunk = false;
    _firstRoundStarted = false;
    _firstRoundMatched = false;
    _secondRoundStarted = false;
    _limitReached = false;
    _limitFinalizing = false;
    _firstRoundFuture = null;
  }

  void _setPhase(SongRecognitionPhase phase) {
    _phase = phase;
    if (_debugCanNotify) notifyListeners();
  }

  void _setPhaseIfCurrent(
    _RecognitionEpoch? epoch,
    SongRecognitionPhase phase,
  ) {
    if (epoch == null || _epoch == null || identical(_epoch, epoch)) {
      _setPhase(phase);
    }
  }

  bool _isCurrent(_RecognitionEpoch epoch) =>
      _debugCanNotify &&
      identical(_epoch, epoch) &&
      epoch.generation == _generation;

  void _tick(_RecognitionEpoch epoch) {
    if (!_isCurrent(epoch) || !isActive || _startedAt == null) return;
    _elapsed = _now().difference(_startedAt!);
    _lowVolumeHint =
        _lowVolumeSince != null &&
        _elapsed >= const Duration(milliseconds: 2500);
    notifyListeners();
  }

  void _armCaptureWatchdog(_RecognitionEpoch epoch) {
    _captureWatchdog?.cancel();
    _captureWatchdog = Timer(_captureWatchdogDuration, () {
      if (_isCurrent(epoch) && _phase == SongRecognitionPhase.listening) {
        unawaited(_fail(epoch, '麦克风未返回有效音频帧，请检查输入设备后重试'));
      }
    });
  }

  void _onChunk(_RecognitionEpoch epoch, AudioCaptureChunk chunk) {
    if (!_isCurrent(epoch) || _phase != SongRecognitionPhase.listening) return;
    if (chunk.pcm.isNotEmpty) _armCaptureWatchdog(epoch);
    final reportedRms = chunk.rms;
    final pcmRms = calculatePcmRms(chunk.pcm);
    final rms = !reportedRms.isFinite
        ? 0.0
        : reportedRms <= _lowVolumeRmsThreshold
        ? reportedRms.clamp(0.0, 1.0).toDouble()
        : chunk.pcm.length >= 2
        ? (pcmRms * 4.0).clamp(0.0, 1.0).toDouble()
        : reportedRms.clamp(0.0, 1.0).toDouble();
    _amplitude = (_amplitude * 0.7 + rms * 0.3).clamp(0.0, 1.0).toDouble();
    if (rms <= _lowVolumeRmsThreshold) {
      _lowVolumeSince ??= _now();
    } else {
      _lowVolumeSince = null;
    }
    if (rms > _silentRmsThreshold) _sawAudibleChunk = true;

    final buffer = _pcmBuffer;
    if (buffer != null &&
        _pcmLength < maximumPcmBytes &&
        chunk.pcm.isNotEmpty) {
      final count = math.min(chunk.pcm.length, maximumPcmBytes - _pcmLength);
      buffer.setRange(_pcmLength, _pcmLength + count, chunk.pcm);
      _pcmLength += count;
    }
    _tick(epoch);
    if (_pcmLength >= firstRoundBytes && !_firstRoundStarted) {
      if (!_sawAudibleChunk) {
        unawaited(_finishSilent(epoch));
      } else {
        _startFirstRound(epoch);
      }
    }
    if (_pcmLength >= maximumPcmBytes && !_limitReached) {
      _limitReached = true;
      unawaited(_finishAtLimit(epoch));
    }
  }

  void _startFirstRound(_RecognitionEpoch epoch) {
    if (_firstRoundStarted || !_isCurrent(epoch)) return;
    _firstRoundStarted = true;
    final buffer = _pcmBuffer;
    if (buffer == null) return;
    final bytes = Uint8List.fromList(buffer.sublist(0, firstRoundBytes));
    _firstRoundFuture = _runFirstRound(epoch, bytes);
  }

  Future<void> _runFirstRound(_RecognitionEpoch epoch, Uint8List bytes) async {
    try {
      final raw = await _provider.recognize(
        bytes,
        cancelToken: epoch.cancelToken.future,
      );
      if (!_isCurrent(epoch)) return;
      if (raw.candidates.isEmpty) return;

      // A first-round hit ends capture before any detail request starts.
      await _stopCaptureOnly(epoch);
      if (!_isCurrent(epoch)) return;
      _firstRoundMatched = true;
      _setPhase(SongRecognitionPhase.matching);
      final result =
          await (_resolver?.resolve(
                raw,
                cancelToken: epoch.cancelToken.future,
              ) ??
              Future.value(raw));
      if (!_isCurrent(epoch)) return;
      _candidates = result.candidates;
      await _finishMatched(epoch);
    } catch (error) {
      if (_isCurrent(epoch) && !_isRecognitionCancelled(error)) {
        await _fail(epoch, _captureErrorMessage(error));
      }
    }
  }

  Future<void> _finishAtLimit(_RecognitionEpoch epoch) async {
    if (_limitFinalizing || !_isCurrent(epoch)) return;
    _limitFinalizing = true;
    await _stopCaptureOnly(epoch);
    if (!_isCurrent(epoch)) return;
    _setPhase(SongRecognitionPhase.matching);
    final first = _firstRoundFuture;
    if (first != null) await first;
    if (!_isCurrent(epoch) ||
        _firstRoundMatched ||
        _phase == SongRecognitionPhase.error) {
      return;
    }
    await _runSecondRound(epoch);
  }

  Future<void> _runSecondRound(_RecognitionEpoch epoch) async {
    if (_secondRoundStarted || !_isCurrent(epoch)) return;
    _secondRoundStarted = true;
    try {
      final buffer = _pcmBuffer;
      if (buffer == null) return;
      final raw = await _provider.recognize(
        Uint8List.fromList(buffer.sublist(0, _pcmLength)),
        cancelToken: epoch.cancelToken.future,
      );
      final result =
          await (_resolver?.resolve(
                raw,
                cancelToken: epoch.cancelToken.future,
              ) ??
              Future.value(raw));
      if (!_isCurrent(epoch)) return;
      if (result.candidates.isEmpty) {
        await _finishNoMatch(epoch);
      } else {
        _candidates = result.candidates;
        await _finishMatched(epoch);
      }
    } catch (error) {
      if (_isCurrent(epoch) && !_isRecognitionCancelled(error)) {
        await _fail(epoch, _captureErrorMessage(error));
      }
    }
  }

  Future<void> _finishSilent(_RecognitionEpoch epoch) async {
    if (!_isCurrent(epoch)) return;
    _errorMessage = '未检测到声音，请靠近音源后重试';
    await _stopCaptureOnly(epoch);
    if (!_isCurrent(epoch)) return;
    await _finishEpoch(
      epoch,
      phase: SongRecognitionPhase.noMatch,
      shouldResume: true,
    );
  }

  Future<void> _finishMatched(_RecognitionEpoch epoch) async {
    await _stopCaptureOnly(epoch);
    if (!_isCurrent(epoch)) return;
    await _finishEpoch(
      epoch,
      phase: SongRecognitionPhase.matched,
      shouldResume: false,
    );
  }

  Future<void> _finishNoMatch(_RecognitionEpoch epoch) async {
    _errorMessage = '未识别到歌曲，请靠近音源后重试';
    await _stopCaptureOnly(epoch);
    if (!_isCurrent(epoch)) return;
    await _finishEpoch(
      epoch,
      phase: SongRecognitionPhase.noMatch,
      shouldResume: true,
    );
  }

  Future<void> _fail(_RecognitionEpoch epoch, String message) async {
    if (!_isCurrent(epoch)) return;
    // Revoke this epoch before awaiting stop/resume so late recognition cannot
    // replace the error state.
    _invalidateCurrentEpoch(epoch);
    await _stopCaptureOnly(epoch);
    _errorMessage = message;
    _clearPcmBuffer();
    await _resumeEpoch(epoch, resumeIfSuspended: true);
    if (_debugCanNotify && _epoch == null) {
      _setPhase(SongRecognitionPhase.error);
    }
  }

  Future<void> _finishEpoch(
    _RecognitionEpoch epoch, {
    required SongRecognitionPhase phase,
    required bool shouldResume,
  }) async {
    if (!_isCurrent(epoch)) return;
    _invalidateCurrentEpoch(epoch);
    _clearPcmBuffer();
    await _resumeEpoch(epoch, resumeIfSuspended: shouldResume);
    if (_debugCanNotify && _epoch == null) _setPhase(phase);
  }

  void _invalidateCurrentEpoch(_RecognitionEpoch? epoch) {
    if (epoch == null || !identical(_epoch, epoch)) return;
    _generation++;
    _epoch = null;
    _completeCancelToken(epoch);
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _captureWatchdog?.cancel();
    _captureWatchdog = null;
    unawaited(_chunkSubscription?.cancel());
    _chunkSubscription = null;
  }

  Future<void> _stopCaptureOnly(_RecognitionEpoch? epoch) async {
    if (epoch == null || epoch.captureStopped) return;
    epoch.captureStopped = true;
    if (identical(_epoch, epoch)) {
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
      _captureWatchdog?.cancel();
      _captureWatchdog = null;
      await _chunkSubscription?.cancel();
      _chunkSubscription = null;
    }
    try {
      await _captureSource.stop(sessionId: epoch.sessionId);
    } catch (_) {}
  }

  Future<void> _resumeEpoch(
    _RecognitionEpoch? epoch, {
    required bool resumeIfSuspended,
  }) async {
    if (epoch == null || epoch.resumeStarted) return;
    epoch.resumeStarted = true;
    final suspendFuture = epoch.suspendFuture;
    if (suspendFuture != null && !epoch.suspendResolved) {
      try {
        epoch.playbackSuspended = await suspendFuture;
      } catch (_) {
        epoch.playbackSuspended = false;
      }
      epoch.suspendResolved = true;
    }
    try {
      await _player.resumeAfterRecognition(
        shouldResume: resumeIfSuspended && epoch.playbackSuspended,
      );
    } catch (_) {
      // The owning player may already be disposed while a page teardown is
      // still awaiting microphone shutdown.
    }
  }

  Future<void> _cancelFromCapture(_RecognitionEpoch epoch) async {
    if (!_isCurrent(epoch)) return;
    _invalidateCurrentEpoch(epoch);
    await _stopCaptureOnly(epoch);
    _clearPcmBuffer();
    await _resumeEpoch(epoch, resumeIfSuspended: true);
    if (_debugCanNotify && _epoch == null) _setPhase(SongRecognitionPhase.idle);
  }

  Future<void> _disposeEpoch(_RecognitionEpoch? epoch) async {
    if (epoch == null) return;
    await _stopCaptureOnly(epoch);
    await _resumeEpoch(epoch, resumeIfSuspended: true);
  }

  void _finishSimple(_RecognitionEpoch epoch, SongRecognitionPhase phase) {
    _invalidateCurrentEpoch(epoch);
    _clearPcmBuffer();
    _setPhase(phase);
  }

  void _completeCancelToken(_RecognitionEpoch? epoch) {
    if (epoch != null && !epoch.cancelToken.isCompleted) {
      epoch.cancelToken.complete();
    }
  }

  void _clearPcmBuffer() {
    _pcmBuffer = null;
    _pcmLength = 0;
  }

  bool _isCaptureCancellation(Object error) =>
      error is PlatformException && error.code == 'CAPTURE_CANCELLED';

  bool _isRecognitionCancelled(Object error) =>
      error is SongRecognitionCancelled || _isCaptureCancellation(error);

  String _permissionMessage(RecognitionPermissionStatus status) {
    return switch (status) {
      RecognitionPermissionStatus.permanentlyDenied => '麦克风权限已永久拒绝，请在系统设置中开启',
      RecognitionPermissionStatus.restricted => '当前设备或系统策略限制使用麦克风',
      _ => '需要麦克风权限才能识别歌曲',
    };
  }

  String _captureErrorMessage(Object error) {
    if (error is PlatformException) {
      return error.message?.trim().isNotEmpty == true
          ? error.message!
          : '麦克风采集失败';
    }
    return error.toString().replaceFirst('Exception: ', '');
  }
}

class _RecognitionEpoch {
  _RecognitionEpoch({required this.generation, required this.sessionId});

  final int generation;
  final String sessionId;
  final Completer<void> cancelToken = Completer<void>();
  Future<bool>? suspendFuture;
  bool playbackSuspended = false;
  bool suspendResolved = false;
  bool resumeStarted = false;
  bool captureStopped = false;
}
