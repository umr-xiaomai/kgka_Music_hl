import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/music_models.dart';

/// SuperLyric 逐字数据，用于卡拉OK风格。
class SuperLyricWordData {
  const SuperLyricWordData({
    required this.word,
    required this.startTime,
    required this.endTime,
  });

  final String word;
  final Duration startTime;
  final Duration endTime;

  Map<String, dynamic> toMap() => {
    'word': word,
    'startTime': startTime.inMilliseconds,
    'endTime': endTime.inMilliseconds,
  };
}

/// SuperLyric 系统级歌词发布服务。
///
/// 通过 Android SuperLyricApi（基于 Binder/AIDL）将实时歌词数据
/// 发布到系统级服务，供 Xposed 模块等接收方使用。
///
/// 仅在 Android 平台生效，非 Android 平台的所有操作均为安全的 no-op。
class SuperLyricService {
  static const _channel = MethodChannel('kgka_music_hl/super_lyric');
  static const List<Duration> _retryDelays = <Duration>[
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 60),
    Duration(minutes: 5),
    Duration(minutes: 15),
  ];

  bool _registered = false;
  bool _pluginMissing = false;
  int _failedRegisterAttempts = 0;
  DateTime? _nextRegisterAttemptAt;
  Future<bool>? _registering;
  // 等待注册时可能已换句、切歌或暂停，注册完成只发送仍有效的最新一句。
  int _outputSerial = 0;

  /// 是否为支持的平台（仅 Android）。
  static bool get isSupportedPlatform {
    return !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  }

  /// 重置注册失败退避（如应用重新回到前台时），允许模块后来启用后自愈。
  void resetRetryBackoff() {
    if (_registered || _pluginMissing) return;
    _failedRegisterAttempts = 0;
    _nextRegisterAttemptAt = null;
  }

  bool _canAttemptRegister() {
    if (_pluginMissing) return false;
    final next = _nextRegisterAttemptAt;
    return next == null || !DateTime.now().isBefore(next);
  }

  void _recordRegisterFailure() {
    final index = _failedRegisterAttempts.clamp(0, _retryDelays.length - 1);
    _nextRegisterAttemptAt = DateTime.now().add(_retryDelays[index]);
    if (_failedRegisterAttempts < _retryDelays.length) {
      _failedRegisterAttempts++;
    }
  }

  /// 检查 SuperLyric 系统服务是否可用（即 SuperLyric Xposed 模块是否安装并激活）。
  Future<bool> isAvailable() async {
    if (!isSupportedPlatform || _pluginMissing) return false;
    try {
      final result = await _channel.invokeMethod<bool>('isAvailable');
      return result ?? false;
    } on MissingPluginException {
      _pluginMissing = true;
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 注册为 SuperLyric 发布者（应用启动时调用一次即可）。
  ///
  /// 返回是否注册成功。未安装 SuperLyric 模块时返回 false，不会抛错。
  /// 失败后按指数退避冷却，避免普通设备每句歌词高频发无效通道调用，
  /// 同时仍保留启动阶段服务晚就绪或回前台后的自愈能力。
  Future<bool> registerPublisher() {
    if (!isSupportedPlatform || _pluginMissing) return Future.value(false);
    if (_registered) return Future.value(true);
    final inflight = _registering;
    if (inflight != null) return inflight;
    final future = _doRegisterPublisher();
    _registering = future;
    future.whenComplete(() {
      if (identical(_registering, future)) _registering = null;
    });
    return future;
  }

  Future<bool> _doRegisterPublisher() async {
    try {
      final result = await _channel.invokeMethod<bool>('registerPublisher');
      final ok = result ?? false;
      _registered = ok;
      if (ok) {
        _failedRegisterAttempts = 0;
        _nextRegisterAttemptAt = null;
      } else {
        _recordRegisterFailure();
      }
      debugPrint('[SuperLyric] registerPublisher -> $ok');
      return ok;
    } on MissingPluginException {
      _pluginMissing = true;
      debugPrint('[SuperLyric] registerPublisher: MissingPluginException');
      return false;
    } catch (e) {
      _recordRegisterFailure();
      debugPrint('[SuperLyric] registerPublisher failed: $e');
      return false;
    }
  }

  /// 主动取消注册（应用销毁时通常由系统自动清理）。
  Future<void> unregisterPublisher() async {
    if (!isSupportedPlatform || !_registered) return;
    try {
      await _channel.invokeMethod<void>('unregisterPublisher');
      _registered = false;
    } on MissingPluginException {
      _pluginMissing = true;
    } catch (_) {
      // ignore
    }
  }

  /// 发送当前歌词行到系统服务。
  ///
  /// - [song] 当前歌曲信息（标题、艺人、专辑等）
  /// - [line] 当前歌词行（含时间、文本、翻译、罗马音、逐字数据）
  /// - [lineEndTime] 当前行的预计结束时间，用于计算 SuperLyricLine 的 endTime；
  ///   不传时使用行内 duration 或退化为行开始时间
  Future<void> sendLyric({
    required Song song,
    required LyricLine line,
    Duration? lineEndTime,
  }) async {
    if (!isSupportedPlatform) return;
    final serial = ++_outputSerial;
    if (!_registered) {
      // 冷却期内直接短路，避免未安装 SuperLyric 的设备每句歌词都构造逐字表并发起 IPC。
      if (!_canAttemptRegister()) return;
      // 自愈：启动时注册可能因系统服务未就绪而失败，冷却到期后补注册一次。
      final ok = await registerPublisher();
      if (serial != _outputSerial) return;
      if (!ok) {
        debugPrint('[SuperLyric] sendLyric skipped: not registered');
        return;
      }
    }
    final int endMs;
    if (lineEndTime != null) {
      endMs = lineEndTime.inMilliseconds;
    } else if (line.duration != null) {
      endMs = line.time.inMilliseconds + line.duration!.inMilliseconds;
    } else {
      endMs = line.time.inMilliseconds;
    }

    final List<Map<String, dynamic>> words;
    if (line.words.isNotEmpty) {
      // ⚠️ w.time 已是歌曲时间轴上的绝对时间（解析器已加上行起点+全局偏移，
      // 见 music_api.dart 的 yrc 解析与 LyricLine.activeWordIndex 的用法），
      // 不能再叠加 line.time，否则逐字时间约翻倍，接收端整句演唱期间
      // 判定无激活字（全灰），直到行结束才兜底高亮。
      words = line.words
          .map((w) {
            final start = w.time.inMilliseconds;
            return SuperLyricWordData(
              word: w.text,
              startTime: Duration(milliseconds: start),
              endTime: Duration(
                milliseconds: start + w.duration.inMilliseconds,
              ),
            ).toMap();
          })
          .toList(growable: false);
    } else {
      words = const [];
    }

    try {
      await _channel.invokeMethod<void>('sendLyric', {
        'title': song.title,
        'artist': song.artist,
        'album': song.albumName ?? '',
        'lyricText': line.text,
        'lyricStartTime': line.time.inMilliseconds,
        'lyricEndTime': endMs,
        'secondaryText': line.romanization,
        'translationText': line.translation,
        'words': words,
      });
    } on MissingPluginException {
      _pluginMissing = true;
      debugPrint('[SuperLyric] sendLyric: MissingPluginException');
    } catch (e) {
      // 失败不影响正常播放，但打印日志方便排查
      debugPrint('[SuperLyric] sendLyric failed: $e');
    }
  }

  /// 发送播放停止/暂停事件。
  Future<void> sendStop() async {
    _outputSerial++;
    // 从未成功注册为发布者时没有需要清除的状态栏歌词，不触发补注册 IPC。
    if (!isSupportedPlatform || !_registered) return;
    try {
      await _channel.invokeMethod<void>('sendStop');
    } on MissingPluginException {
      _pluginMissing = true;
      debugPrint('[SuperLyric] sendStop: MissingPluginException');
    } catch (e) {
      debugPrint('[SuperLyric] sendStop failed: $e');
    }
  }

  /// 诊断信息：系统服务可用性、本地注册标志、系统服务中的真实注册状态。
  ///
  /// 用于排查"接收端列表里有本应用但收不到歌词"这类问题。
  Future<Map<String, dynamic>?> debugState() async {
    if (!isSupportedPlatform) return null;
    try {
      final result = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'debugState',
      );
      return result?.cast<String, dynamic>();
    } catch (e) {
      debugPrint('[SuperLyric] debugState failed: $e');
      return null;
    }
  }
}
