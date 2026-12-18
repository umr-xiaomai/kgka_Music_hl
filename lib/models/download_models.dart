import '../services/download_ownership.dart';
import 'music_models.dart';

/// 下载状态枚举。
enum DownloadStatus { notDownloaded, downloading, downloaded, failed }

/// 批量下载结果统计。
class BatchDownloadResult {
  const BatchDownloadResult({
    required this.enqueued,
    required this.skipped,
    required this.failed,
    this.cancelled = 0,
  });

  /// 成功加入下载队列的歌曲数。
  final int enqueued;

  /// 跳过的歌曲数（已下载或已在下载中）。
  final int skipped;

  /// 加入队列失败（无播放地址/网络错误）的歌曲数。
  final int failed;

  /// 已开始解析，但在提交传输前被取消的歌曲数。
  final int cancelled;

  int get total => enqueued + skipped + failed + cancelled;
}

/// 下载条目。
class DownloadEntry {
  const DownloadEntry({
    required this.song,
    required this.quality,
    required this.status,
    this.progress = 0,
    this.filePath,
    this.error,
    this.downloadedAt,
    this.discovered = false,
    this.ownership,
    this.playbackSha256,
  });

  final Song song;
  final AudioQuality quality;
  final DownloadStatus status;
  final double progress;
  final String? filePath;
  final String? error;
  final DateTime? downloadedAt;
  final bool discovered;
  final DownloadOwnership? ownership;

  /// 用户确认恢复时的播放校验值，不能用于删除文件。
  final String? playbackSha256;

  DownloadEntry copyWith({
    DownloadStatus? status,
    double? progress,
    String? filePath,
    String? error,
    DateTime? downloadedAt,
    String? playbackSha256,
  }) {
    return DownloadEntry(
      song: song,
      quality: quality,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      filePath: filePath ?? this.filePath,
      error: error,
      downloadedAt: downloadedAt ?? this.downloadedAt,
      discovered: discovered,
      ownership: ownership,
      playbackSha256: playbackSha256 ?? this.playbackSha256,
    );
  }
}

/// 播放缓存条目。
class PlayCacheEntry {
  const PlayCacheEntry({
    required this.cacheKey,
    required this.song,
    required this.quality,
    required this.filePath,
    required this.size,
    required this.cachedAt,
  });

  final String cacheKey;
  final Song song;
  final AudioQuality quality;
  final String filePath;
  final int size;
  final DateTime cachedAt;
}
