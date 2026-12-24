import '../models/music_models.dart';
import 'quality_policy.dart';

/// 下一首音频预缓冲目标描述。
///
/// 绑定曲目标识、请求音质、规划音质、实际生效音质、智能音质开关和已解析直链，
/// 任何一项失配时正式切歌都不会误复用旧预缓冲结果。
class NextTrackPrebufferTarget {
  const NextTrackPrebufferTarget({
    required this.trackKey,
    required this.requestedQuality,
    required this.plannedQuality,
    required this.effectiveQuality,
    required this.smartQualityEnabled,
    required this.playUrl,
    required this.expiresAt,
  });

  final String trackKey;
  final AudioQuality requestedQuality;
  final AudioQuality plannedQuality;
  final AudioQuality effectiveQuality;
  final bool smartQualityEnabled;
  final PlayUrl playUrl;
  final DateTime expiresAt;

  /// 用于幂等去重的稳定签名（同一曲目、音质策略与直链不重复预缓冲）。
  String get identityKey =>
      '$trackKey|${requestedQuality.apiValue}|${plannedQuality.apiValue}|'
      '${effectiveQuality.apiValue}|${smartQualityEnabled ? 1 : 0}|'
      '${playUrl.url}';

  bool matchesCriteria({
    required String trackKey,
    required AudioQuality requestedQuality,
    required AudioQuality plannedQuality,
    required AudioQuality effectiveQuality,
    required bool smartQualityEnabled,
  }) =>
      this.trackKey == trackKey &&
      this.requestedQuality == requestedQuality &&
      this.plannedQuality == plannedQuality &&
      this.effectiveQuality == effectiveQuality &&
      this.smartQualityEnabled == smartQualityEnabled;
}

/// 正式切歌成功认领预缓冲结果后的返回句柄。
class NextTrackPrebufferClaim {
  const NextTrackPrebufferClaim({
    required this.sessionId,
    required this.proxyUrl,
    required this.playUrl,
    required this.quality,
    required this.prebufferedBytes,
    required this.wasInFlight,
  });

  final int sessionId;

  /// 供播放器加载的本地回环代理地址（优先输出已预缓冲前缀，再无缝 Range 续传）。
  final String proxyUrl;

  /// 原始上游播放直链（供后台播放缓存和音质记录使用，不污染为本地回环地址）。
  final PlayUrl playUrl;

  /// 实际对应的生效音质。
  final AudioQuality quality;

  /// 认领时刻已进入内存的前缀字节数。
  final int prebufferedBytes;

  /// 是否在预缓冲尚未全部完成时即无缝提升为正式播放流。
  final bool wasInFlight;
}

/// 预缓冲运行态统计（只读，供诊断、测试与性能实测核对复用率）。
class NextTrackPrebufferStats {
  const NextTrackPrebufferStats({
    this.attempts = 0,
    this.readyCount = 0,
    this.hits = 0,
    this.inFlightHits = 0,
    this.cancellations = 0,
    this.timeouts = 0,
    this.nonRangeSkips = 0,
    this.failures = 0,
    this.totalBytesPrebuffered = 0,
    this.totalBytesServedFromBuffer = 0,
    this.totalBytesProxiedUpstream = 0,
    this.activeBufferedBytes = 0,
    this.preparedBufferedBytes = 0,
    this.openUpstreamRequests = 0,
    this.isServerRunning = false,
  });

  final int attempts;
  final int readyCount;
  final int hits;
  final int inFlightHits;
  final int cancellations;
  final int timeouts;
  final int nonRangeSkips;
  final int failures;
  final int totalBytesPrebuffered;
  final int totalBytesServedFromBuffer;
  final int totalBytesProxiedUpstream;
  final int activeBufferedBytes;
  final int preparedBufferedBytes;
  final int openUpstreamRequests;
  final bool isServerRunning;

  Map<String, Object> toMap() => {
    'attempts': attempts,
    'readyCount': readyCount,
    'hits': hits,
    'inFlightHits': inFlightHits,
    'cancellations': cancellations,
    'timeouts': timeouts,
    'nonRangeSkips': nonRangeSkips,
    'failures': failures,
    'totalBytesPrebuffered': totalBytesPrebuffered,
    'totalBytesServedFromBuffer': totalBytesServedFromBuffer,
    'totalBytesProxiedUpstream': totalBytesProxiedUpstream,
    'activeBufferedBytes': activeBufferedBytes,
    'preparedBufferedBytes': preparedBufferedBytes,
    'openUpstreamRequests': openUpstreamRequests,
    'isServerRunning': isServerRunning,
  };
}

/// 根据音质、网络类型与实际码率计算下一首首段预缓冲字节上限（约 3~5 秒音频 + 容器头）。
///
/// 无网络时返回 0 表示跳过；蜂窝网络采用更保守的 3 秒预算与更低硬上限，
/// Wi-Fi / 有线采用约 4.5 秒预算并留出 ID3v2 / FLAC 元数据头余量，
/// 避免仅缓冲容器头导致播放器仍需等待二次网络往返才能进入 ready。
int computePrebufferTargetBytes({
  required AudioQuality quality,
  required QualityNetworkKind network,
  int? actualBitrate,
}) {
  if (network == QualityNetworkKind.none) return 0;

  final double kbps;
  if (actualBitrate != null && actualBitrate > 0) {
    final normalized = actualBitrate >= 10000
        ? actualBitrate / 1000.0
        : actualBitrate.toDouble();
    kbps = normalized.clamp(64.0, 2000.0);
  } else {
    kbps = switch (quality) {
      AudioQuality.standard => 128.0,
      AudioQuality.high => 320.0,
      AudioQuality.lossless => 950.0,
    };
  }

  final isMobile = network == QualityNetworkKind.mobile;
  final targetSeconds = isMobile ? 3.0 : 4.5;
  final headerAllowance = switch (quality) {
    AudioQuality.standard => 64 * 1024,
    AudioQuality.high => 96 * 1024,
    AudioQuality.lossless => 128 * 1024,
  };
  final rawBytes = ((kbps * 1000.0 / 8.0) * targetSeconds).round() +
      headerAllowance;

  final (int minBytes, int maxBytes) = switch ((quality, isMobile)) {
    (AudioQuality.standard, true) => (128 * 1024, 224 * 1024),
    (AudioQuality.standard, false) => (192 * 1024, 320 * 1024),
    (AudioQuality.high, true) => (192 * 1024, 320 * 1024),
    (AudioQuality.high, false) => (256 * 1024, 512 * 1024),
    (AudioQuality.lossless, true) => (384 * 1024, 640 * 1024),
    (AudioQuality.lossless, false) => (512 * 1024, 1024 * 1024),
  };

  return rawBytes.clamp(minBytes, maxBytes);
}
