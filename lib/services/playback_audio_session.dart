import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import 'audio_route_monitor.dart';

/// 负责系统会话、路由订阅和临时音量。是否暂停或继续由播放器根据播放意图决定。
class PlaybackAudioSession {
  PlaybackAudioSession(this._player, this._provider);

  final AudioPlayer _player;
  final Future<AudioSession> Function() _provider;
  late final _routes = AudioRouteMonitor(sessionProvider: _provider);
  StreamSubscription<AudioInterruptionEvent>? _interruptions;
  StreamSubscription<AudioRouteChange>? _changes;
  bool _disposed = false;
  bool _isSwitchMuted = false;
  bool _isDucking = false;
  double? _volumeBeforeAttenuation;
  double? _appliedAttenuation;

  AudioRouteSnapshot get currentRoute => _routes.current;
  Future<AudioRouteSnapshot> refreshRoute() => _routes.refresh();

  Future<void> start({
    required bool interruptionsEnabled,
    required void Function(AudioInterruptionEvent) onInterruption,
    required void Function(AudioRouteChange) onRouteChange,
  }) async {
    if (_disposed) return;
    try {
      final session = await _provider();
      if (_disposed) return;
      await session.configure(_configuration(interruptionsEnabled));
      if (_disposed) return;
      _changes = _routes.changes.listen(onRouteChange);
      _routes.listenForDisconnect(session);
      unawaited(_routes.start());
      _interruptions = session.interruptionEventStream.listen(onInterruption);
    } catch (error) {
      debugPrint('[KA Music][audio] setup listeners failed: $error');
    }
  }

  Future<void> configure(bool enabled) async {
    try {
      final session = await _provider();
      if (!_disposed) await session.configure(_configuration(enabled));
    } catch (error) {
      debugPrint('[KA Music][audio] configure failed: $error');
    }
  }

  /// 根据打断设置生成 AudioSessionConfiguration。
  ///
  /// 阻止打断时使用 [AndroidAudioFocusGainType.gain] 并禁用 androidWillPauseWhenDucked，
  /// 向系统声明不希望被其他 App 打断。同时配合 interruptionEventStream 中的
  /// 主动恢复播放作为双保险。
  static AudioSessionConfiguration _configuration(bool enabled) {
    if (enabled) {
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

  void setDucking(bool ducking) {
    if (_isDucking == ducking) return;
    _isDucking = ducking;
    unawaited(_updateAttenuatedVolume());
  }

  Future<void> setSwitchMuted(bool muted) async {
    if (_isSwitchMuted == muted) return;
    _isSwitchMuted = muted;
    await _updateAttenuatedVolume();
  }

  /// 更新用户主动设置的播放音量（0.0~1.0），在切歌静音或系统压低音量期间
  /// 同步刷新恢复基准值，避免临时衰减结束后覆盖用户音量。
  Future<void> setUserVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    double? current;
    try {
      current = _player.volume;
    } catch (_) {
      current = null;
    }
    if (_isSwitchMuted || _isDucking) {
      _volumeBeforeAttenuation = clamped;
      final target = _isSwitchMuted ? 0.0 : clamped / 2;
      _appliedAttenuation = target;
      if (current != null && (current - target).abs() < 0.0001) return;
      try {
        await _player.setVolume(target);
      } catch (error) {
        debugPrint('[KA Music][playback] set volume failed: $error');
      }
      return;
    }
    _volumeBeforeAttenuation = null;
    _appliedAttenuation = null;
    if (current != null && (current - clamped).abs() < 0.0001) return;
    try {
      await _player.setVolume(clamped);
    } catch (error) {
      debugPrint('[KA Music][playback] set volume failed: $error');
    }
  }

  Future<void> _updateAttenuatedVolume() async {
    final current = _player.volume;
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
      await _player.setVolume(target);
    } catch (error) {
      debugPrint('[KA Music][playback] set volume failed: $error');
    }
  }

  void dispose() {
    _disposed = true;
    _interruptions?.cancel();
    _changes?.cancel();
    _routes.dispose();
  }
}
