import '../models/music_models.dart';
import 'next_track_prebuffer_types.dart';
import 'playback_capture.dart';
import 'quality_policy.dart';

/// Web 等不支持本地回环代理的平台空实现：保持原有直接起播链路不变。
class NextTrackPrebuffer {
  NextTrackPrebuffer({
    bool? enabledOverride,
    Duration connectTimeout = const Duration(seconds: 6),
    Duration stallTimeout = const Duration(seconds: 5),
    Duration totalTimeout = const Duration(seconds: 12),
    DateTime Function()? clock,
  });

  bool get isSupported => false;

  bool get hasPrepared => false;

  bool get isPreparing => false;

  NextTrackPrebufferStats get stats => const NextTrackPrebufferStats();

  bool matchesPreparedTrack(String trackKey) => false;

  bool hasPreparedForIdentity(String identityKey) => false;

  void start(
    NextTrackPrebufferTarget target, {
    required QualityNetworkKind network,
    void Function(NextTrackPrebufferTarget target)? onUrlInvalidated,
  }) {}

  Future<NextTrackPrebufferClaim?> claim({
    required String trackKey,
    required AudioQuality requestedQuality,
    required AudioQuality plannedQuality,
    required AudioQuality effectiveQuality,
    required bool smartQualityEnabled,
  }) async => null;

  PlaybackCapture? capturePlayback(
    int sessionId,
    PlaybackCapture? Function(int length) create,
  ) => null;

  void cancelPrepared() {}

  void releaseActive({int? onlySessionId}) {}

  Future<void> dispose() async {}
}
