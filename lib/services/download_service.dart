import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'download_index.dart';
import 'download_metadata_writer.dart';
import 'download_recovery.dart';
import 'audio_file_format.dart';
import 'playback_capture.dart';
import 'device_info_service.dart';

import '../config/app_config.dart';
import '../models/music_models.dart';

/// 下载任务类型。
enum DownloadTaskKind { download, playCache }

/// 内部待执行任务。
class _PendingTask {
  _PendingTask({
    required this.kind,
    required this.song,
    required this.quality,
    required this.url,
    required this.completer,
    this.onProgress,
    this.capture,
  });

  final PlaybackCapture? capture;
  final cancelToken = CancelToken();
  final DownloadTaskKind kind;
  final Song song;
  final AudioQuality quality;
  final String url;
  final Completer<String> completer;
  final void Function(int received, int total)? onProgress;
}

class _ResumeDiscardException extends FormatException {
  const _ResumeDiscardException(super.message);
}

class _ResumeStateChangedException extends StateError {
  _ResumeStateChangedException(super.message);
}

typedef _ResumePathState = ({
  FileSystemEntityType type,
  int size,
  int modified,
  int changed,
});

/// 歌曲下载服务（IO 层 + dio 下载 + 并发管理）。
///
/// 下载到持久目录（用户主动下载），播放缓存到临时目录（系统可清理）。
/// 两者共享并发上限，用户主动下载优先。
class DownloadService {
  DownloadService({
    Future<int?> Function()? androidSdkIntProvider,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting
    Future<bool> Function()? hasManageExternalStorageOverride,
    @visibleForTesting
    Future<bool> Function()? requestManageExternalStorageOverride,
  }) : _androidSdkIntProvider =
           androidSdkIntProvider ?? const DeviceInfoService().androidSdkInt,
       _isAndroidOverride = isAndroidOverride,
       _hasManageExternalStorageOverride = hasManageExternalStorageOverride,
       _requestManageExternalStorageOverride =
           requestManageExternalStorageOverride;

  final Future<int?> Function() _androidSdkIntProvider;
  final bool? _isAndroidOverride;
  final Future<bool> Function()? _hasManageExternalStorageOverride;
  final Future<bool> Function()? _requestManageExternalStorageOverride;

  bool get _isAndroid => _isAndroidOverride ?? Platform.isAndroid;

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(minutes: 10),
    ),
  );
  final _active = <_PendingTask>{};
  final _writing = <String>{};
  final _activeDownloadPaths = <String, int>{};
  final _activeCachePaths = <String, int>{};
  final int _maxConcurrent = AppConfig.maxConcurrentDownloads;
  int _running = 0;
  final List<_PendingTask> _queue = [];

  static bool get _caseInsensitivePaths =>
      Platform.isWindows || Platform.isMacOS || Platform.isAndroid;

  static String _pathKey(String path) =>
      _caseInsensitivePaths ? path.toLowerCase() : path;

  static Future<FileSystemEntityType> _typeWithoutFollowingLinks(String path) {
    return FileSystemEntity.type(path, followLinks: false);
  }

  static Future<bool> _isRegularFilePath(String path) async {
    return await _typeWithoutFollowingLinks(path) == FileSystemEntityType.file;
  }

  static Future<bool> _isRegularOrMissingPath(String path) async {
    final type = await _typeWithoutFollowingLinks(path);
    return type == FileSystemEntityType.file ||
        type == FileSystemEntityType.notFound;
  }

  Future<_ResumePathState> _resumePathState(String path) async {
    final type = await _typeWithoutFollowingLinks(path);
    if (type != FileSystemEntityType.file) {
      return (type: type, size: 0, modified: 0, changed: 0);
    }
    final stat = await File(path).stat();
    return (
      type: type,
      size: stat.size,
      modified: stat.modified.microsecondsSinceEpoch,
      changed: stat.changed.microsecondsSinceEpoch,
    );
  }

  Future<bool> _sameResumePathState(
    String path,
    _ResumePathState expected,
  ) async {
    final actual = await _resumePathState(path);
    return actual == expected;
  }

  Future<void> _deleteSafeFile(String path) async {
    if (!await _isRegularFilePath(path)) return;
    try {
      await File(path).delete();
    } on PathNotFoundException {
      // The file was removed concurrently.
    }
  }

  Future<void> _clearResumeFiles(File part, File validator) async {
    await _deleteSafeFile(part.path);
    await _deleteSafeFile(validator.path);
  }

  static bool _looksLikeErrorPayload(List<int> bytes) {
    var start = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      start = 3;
    }
    while (start < bytes.length &&
        (bytes[start] == 0x20 ||
            bytes[start] == 0x09 ||
            bytes[start] == 0x0a ||
            bytes[start] == 0x0d)) {
      start++;
    }
    if (start >= bytes.length) return false;
    final probe = utf8
        .decode(bytes.sublist(start), allowMalformed: true)
        .toLowerCase();
    if (probe.startsWith('{') || probe.startsWith('[')) return true;
    if (!probe.startsWith('<')) return false;
    return RegExp(
      r'^<(?:!doctype\s+html(?:\s|>)|html(?:\s|>)|head(?:\s|>)|body(?:\s|>)|title(?:\s|>)|script(?:\s|>))',
    ).hasMatch(probe);
  }

  static bool _looksLikeKnownAudioPayload(List<int> bytes) {
    if (bytes.length >= 4) {
      if (bytes[0] == 0x4f &&
          bytes[1] == 0x67 &&
          bytes[2] == 0x67 &&
          bytes[3] == 0x53) {
        return true;
      }
      if (bytes[0] == 0x66 &&
          bytes[1] == 0x4c &&
          bytes[2] == 0x61 &&
          bytes[3] == 0x43) {
        return true;
      }
      if (bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46) {
        return true;
      }
    }
    return bytes.length >= 3 &&
        bytes[0] == 0x49 &&
        bytes[1] == 0x44 &&
        bytes[2] == 0x33;
  }

  bool _hasActivePath(Map<String, int> targets, String path) {
    if (targets.containsKey(path)) return true;
    if (!_caseInsensitivePaths || targets.isEmpty) return false;
    final key = _pathKey(path);
    return targets.keys.any((active) => _pathKey(active) == key);
  }

  /// 当前正在落盘或刚交付的手动下载路径，防止缓存清理误删。
  Set<String> get activeDownloadPaths => _activeDownloadPaths.isEmpty
      ? const {}
      : Set.unmodifiable(_activeDownloadPaths.keys);

  /// 当前正在落盘或刚交付的播放缓存路径，防止迟到旧任务误删新任务文件。
  Set<String> get activeCachePaths => _activeCachePaths.isEmpty
      ? const {}
      : Set.unmodifiable(_activeCachePaths.keys);

  void _retainActivePath(Map<String, int> targets, String path) {
    targets[path] = (targets[path] ?? 0) + 1;
  }

  void _releaseActivePath(Map<String, int> targets, String path) {
    final count = targets[path];
    if (count == null || count <= 1) {
      targets.remove(path);
    } else {
      targets[path] = count - 1;
    }
  }

  static const _customDownloadDirKey = 'settings.custom_download_dir';

  /// 获取用户自定义下载目录（若未设置返回 null）。
  Future<String?> getCustomDownloadDir() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_customDownloadDirKey);
    } catch (_) {
      return null;
    }
  }

  /// 设置自定义下载目录（传 null 或空重置为系统默认）。
  Future<void> setCustomDownloadDir(String? path) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = path == null || path.trim().isEmpty
        ? await prefs.remove(_customDownloadDirKey)
        : await prefs.setString(_customDownloadDirKey, path.trim());
    if (!saved) throw StateError('无法保存下载目录');
  }

  static const _publicRoot =
      '/storage/emulated/0/Download/${AppConfig.downloadDirName}';

  /// 统一使用平台分隔符拼接路径，避免 Windows 上同一文件出现两种写法。
  static String _joinPath(String dir, String name) {
    final trimmed = dir.replaceFirst(RegExp(r'[/\\]+$'), '');
    return '$trimmed${Platform.pathSeparator}$name';
  }

  static String _stripTrailingSeparators(String path) {
    var result = path;
    while (result.length > 1 &&
        (result.endsWith('/') || result.endsWith('\\'))) {
      // 保留 Windows 盘符根目录如 `C:\`。
      if (result.length == 3 && result[1] == ':') break;
      result = result.substring(0, result.length - 1);
    }
    return result;
  }

  Future<Set<String>> _downloadRoots() async {
    final custom = (await getCustomDownloadDir())?.trim();
    final roots = <String>{
      if (custom != null && custom.isNotEmpty)
        _stripTrailingSeparators(
          Directory(custom).absolute.uri.normalizePath().toFilePath(),
        ),
      if (_isAndroid) _stripTrailingSeparators(_publicRoot),
    };
    if (Platform.isMacOS) {
      try {
        final downloads = await getDownloadsDirectory();
        if (downloads != null) {
          roots.add(
            _stripTrailingSeparators(
              _joinPath(downloads.path, AppConfig.downloadDirName),
            ),
          );
        }
      } on Exception catch (error) {
        debugPrint('[Download] 无法读取系统下载目录: $error');
      }
    }
    try {
      final docs = await getApplicationDocumentsDirectory();
      roots.add(
        _stripTrailingSeparators(
          _joinPath(docs.path, AppConfig.downloadDirName),
        ),
      );
    } on Exception catch (error) {
      debugPrint('[Download] 无法读取应用目录: $error');
    }
    return roots;
  }

  /// 只读扫描不走 downloadDir()，避免在启动时弹出写入授权或创建目录。
  Future<DownloadScan> discover(Set<String> known) async {
    final custom = (await getCustomDownloadDir())?.trim();
    final roots = await _downloadRoots();
    if (roots.isEmpty) return (songs: <Song>[], partial: true);
    final result = await scanDownloadFiles(
      roots,
      known,
      recursive: Platform.isMacOS,
    );
    if (custom != null &&
        custom.isNotEmpty &&
        !await Directory(custom).exists()) {
      return (songs: result.songs, partial: true);
    }
    return result;
  }

  /// 设置页只显示当前可用的路径，只有实际下载才申请写权限。
  Future<String> configuredDownloadPath() async {
    final custom = (await getCustomDownloadDir())?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    if (Platform.isAndroid && await _hasPublicStoragePermission()) {
      return _publicRoot;
    }
    if (Platform.isMacOS) {
      try {
        final downloads = await getDownloadsDirectory();
        if (downloads != null) {
          return _joinPath(downloads.path, AppConfig.downloadDirName);
        }
      } catch (_) {}
    }
    final docs = await getApplicationDocumentsDirectory();
    return _joinPath(docs.path, AppConfig.downloadDirName);
  }

  /// 持久下载目录。
  ///
  /// Android 优先使用系统公共下载目录（/storage/emulated/0/Download/KA Music），
  /// 需要存储权限；其他平台或获取失败时回退到应用文档目录。
  Future<Directory> downloadDir() async {
    try {
      final customPath = await getCustomDownloadDir();
      if (customPath != null && customPath.trim().isNotEmpty) {
        final customDir = Directory(customPath.trim());
        if (!await customDir.exists()) {
          await customDir.create(recursive: true);
        }
        return customDir;
      }
    } catch (e) {
      debugPrint('[KA Music] Custom download dir error: $e');
    }

    if (Platform.isAndroid) {
      try {
        // Android 11+ 需要 MANAGE_EXTERNAL_STORAGE 权限才能写入公共目录
        // Android 10 及以下需要 WRITE_EXTERNAL_STORAGE
        final hasPermission = await _requestStoragePermission();
        if (hasPermission) {
          final dir = Directory(_publicRoot);
          if (!await dir.exists()) {
            await dir.create(recursive: true);
          }
          return dir;
        }
      } catch (e) {
        debugPrint('[KA Music] Failed to access public Download dir: $e');
      }
    }
    if (Platform.isMacOS) {
      try {
        final downloads = await getDownloadsDirectory();
        if (downloads != null) {
          final dir = Directory(
            _joinPath(downloads.path, AppConfig.downloadDirName),
          );
          if (!await dir.exists()) {
            await dir.create(recursive: true);
          }
          return dir;
        }
      } catch (e) {
        debugPrint('[KA Music] Failed to access macOS Downloads dir: $e');
      }
    }
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory(_joinPath(base.path, AppConfig.downloadDirName));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 判断路径是否位于 Android 公共外部存储目录（不含应用私有 Android/data、Android/obb）。
  static bool isAndroidPublicStoragePath(String path) {
    final normalized = path.trim().replaceAll('\\', '/').toLowerCase();
    if (normalized.isEmpty) return false;
    if (normalized.contains('/android/data/') ||
        normalized.contains('/android/obb/')) {
      return false;
    }
    return normalized == '/storage/emulated/0' ||
        normalized.startsWith('/storage/emulated/') ||
        normalized == '/sdcard' ||
        normalized.startsWith('/sdcard/') ||
        normalized.startsWith('/storage/');
  }

  Future<bool> _requiresManageExternalStorage() async {
    final sdk = await _androidSdkIntProvider();
    // Android 11 (API 30) 及以上写入公共 Download 子目录必须持有 MANAGE_EXTERNAL_STORAGE；
    // 旧 READ/WRITE_EXTERNAL_STORAGE 在 API 30-32 上会误判为有权限却实际 EACCES。
    return sdk == null || sdk >= 30;
  }

  Future<bool> _hasManageExternalStorage() async {
    final override = _hasManageExternalStorageOverride;
    if (override != null) return override();
    return Permission.manageExternalStorage.isGranted;
  }

  Future<bool> _requestManageExternalStorage() async {
    final override = _requestManageExternalStorageOverride;
    if (override != null) return override();
    final status = await Permission.manageExternalStorage.request();
    return status.isGranted;
  }

  Future<bool> _hasPublicStoragePermission() async {
    if (!_isAndroid) return true;
    if (await _requiresManageExternalStorage()) {
      return _hasManageExternalStorage();
    }
    return Permission.storage.isGranted;
  }

  /// 检查重新扫描下载目录时是否需要申请 Android 11+ 的「所有文件访问权限」。
  Future<bool> needsAllFilesAccessForRescan() async {
    if (!_isAndroid) return false;
    if (!await _requiresManageExternalStorage()) return false;
    final roots = await _downloadRoots();
    if (!roots.any(isAndroidPublicStoragePath)) return false;
    return !await _hasManageExternalStorage();
  }

  /// 请求公共存储访问权限（Android 11+ 申请所有文件访问权限，Android 10 及以下申请存储权限）。
  Future<bool> requestPublicStoragePermission() => _requestStoragePermission();

  /// 请求存储写入权限。
  Future<bool> _requestStoragePermission() async {
    if (_isAndroid) {
      if (await _requiresManageExternalStorage()) {
        if (await _hasManageExternalStorage()) {
          return true;
        }
        return _requestManageExternalStorage();
      }
      if (await Permission.storage.isGranted) {
        return true;
      }
      final storageStatus = await Permission.storage.request();
      return storageStatus.isGranted;
    }
    return true;
  }

  /// 临时播放缓存目录。
  Future<Directory> playCacheDir() async {
    final base = await getTemporaryDirectory();
    final dir = Directory(_joinPath(base.path, AppConfig.playCacheDirName));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 文件名顺序：false =「歌手-歌曲名」（默认），true =「歌曲名-歌手」（issue #195）。
  bool titleFirst = false;

  /// 文件命名：{歌手}-{歌曲名}{音源}[{音质}]-{歌曲标识}.{ext}
  ///
  /// [titleFirst] 为 true 时改为「{歌曲名}-{歌手}」。
  ///
  /// 不能只用「歌手-歌名」：同一音源下同名不同 ID 的两首歌，以及同一首歌
  /// 的不同音质（无损被服务降级为 MP3 后与标准音质同扩展名）都会指向同一
  /// 目标文件与 `.part`，造成互相覆盖或删除误伤。
  String fileNameFor(Song song, AudioQuality quality) {
    final ext = quality == AudioQuality.lossless ? 'flac' : 'mp3';
    final safeArtist = _sanitizeFileName(song.artist);
    final safeTitle = _sanitizeFileName(song.title);
    final base = (safeArtist.isNotEmpty && safeTitle.isNotEmpty)
        ? (titleFirst ? '$safeTitle-$safeArtist' : '$safeArtist-$safeTitle')
        : song.hash.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    // 酷狗是默认音源，不加来源标签；其它音源加标签区分。
    final sourceTag = switch (song.source) {
      SongSource.netease => '[网易云]',
      SongSource.local => '[本地]',
      SongSource.kugou => '',
    };
    final qualityTag = switch (quality) {
      AudioQuality.lossless => '无损',
      AudioQuality.high => '高品',
      AudioQuality.standard => '标准',
    };
    // 稳定歌曲标识：hash 唯一（网易云为 ne_<id>）；缺 hash 时使用组合键避免碰撞；截取尾部避免文件名过长。
    final rawIdentity = song.hash.trim().isNotEmpty
        ? song.hash
        : (song.id.trim().isNotEmpty ? song.id : DownloadIndex.keyFor(song));
    final identity = rawIdentity.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final shortId = identity.length > 10
        ? identity.substring(identity.length - 10)
        : identity;
    final idTag = shortId.isEmpty ? '' : '-$shortId';
    return '$base$sourceTag[$qualityTag]$idTag.$ext';
  }

  /// 移除文件名中不合法的字符。
  String _sanitizeFileName(String name) {
    // 替换文件系统不允许的字符：\ / : * ? " < > |
    return name
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceFirst(RegExp(r'^_+'), '')
        .replaceFirst(RegExp(r'_+$'), '')
        .trim();
  }

  /// 缓存 key：{hash}_{quality.apiValue}（hash 统一小写，缺 hash 时回退组合键）。
  String cacheKeyFor(Song song, AudioQuality quality) {
    final hashPart = song.hash.trim().toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9_-]'),
      '',
    );
    if (hashPart.isNotEmpty) return '${hashPart}_${quality.apiValue}';
    final fallback = DownloadIndex.keyFor(
      song,
    ).replaceAll(RegExp(r'[^a-z0-9_-]'), '_');
    return '${fallback}_${quality.apiValue}';
  }

  /// 下载到持久目录（用户下载）。支持断点续传。
  ///
  /// [onProgress] 回调 (received, total)。返回最终文件路径。
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    final completer = Completer<String>();
    final task = _PendingTask(
      kind: DownloadTaskKind.download,
      song: song,
      quality: quality,
      url: url,
      completer: completer,
      onProgress: onProgress,
    );
    _enqueue(task);
    return completer.future;
  }

  /// 下载到临时缓存目录（播放缓存）。无进度上报（静默）。
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) async {
    final completer = Completer<String>();
    final task = _PendingTask(
      kind: DownloadTaskKind.playCache,
      song: song,
      quality: quality,
      url: url,
      completer: completer,
    );
    _enqueue(task);
    return completer.future;
  }

  /// 已收齐的播放副本也要排在手动下载之后，共用格式检查和独占发布。
  Future<String> publishCapture(PlaybackCapture capture) {
    final task = _PendingTask(
      kind: DownloadTaskKind.playCache,
      song: capture.song,
      quality: capture.quality,
      url: '',
      capture: capture,
      completer: Completer<String>(),
    );
    _enqueue(task);
    return task.completer.future;
  }

  void _enqueue(_PendingTask task) {
    // 用户下载优先：插入队列头部之后（在其它下载任务之后、播放缓存之前）
    if (task.kind == DownloadTaskKind.download) {
      // 插入到第一个 playCache 任务之前
      final firstPlayCache = _queue.indexWhere(
        (t) => t.kind == DownloadTaskKind.playCache,
      );
      if (firstPlayCache >= 0) {
        _queue.insert(firstPlayCache, task);
      } else {
        _queue.add(task);
      }
    } else {
      _queue.add(task);
    }
    _processQueue();
  }

  Future<void> _processQueue() async {
    if (_running >= _maxConcurrent) return;
    if (_queue.isEmpty) return;

    final task = _queue.removeAt(0);
    _running++;
    _active.add(task);

    try {
      final path = await _executeTask(task);
      final targets = task.kind == DownloadTaskKind.download
          ? _activeDownloadPaths
          : _activeCachePaths;
      try {
        task.completer.complete(path);
      } finally {
        // completer.complete 会先调度调用方续体接管路径，下一个微任务再释放保护。
        scheduleMicrotask(() => _releaseActivePath(targets, path));
      }
    } catch (error) {
      task.completer.completeError(error);
    } finally {
      _active.remove(task);
      _running--;
      _processQueue();
    }
  }

  Future<String> _executeTask(_PendingTask task) async {
    final dir = task.kind == DownloadTaskKind.download
        ? await downloadDir()
        : await playCacheDir();
    final dirType = await _typeWithoutFollowingLinks(dir.path);
    if (dirType != FileSystemEntityType.directory) {
      throw StateError('下载目录不能是符号链接或非目录');
    }
    if (task.cancelToken.isCancelled) throw task.cancelToken.cancelError!;
    final target = _joinPath(dir.path, fileNameFor(task.song, task.quality));
    final capture = task.capture;
    final part = capture == null
        ? File('$target.part')
        : await capture.completed;
    if (part == null) throw StateError('顺播未完整接收');
    if (!await _isRegularOrMissingPath(part.path)) {
      throw StateError('临时下载路径不能是符号链接或目录');
    }
    final writingKey = _pathKey(part.path);
    if (!_writing.add(writingKey)) throw StateError('同名文件正在下载');
    final validator = File('${part.path}.etag');
    if (!await _isRegularOrMissingPath(validator.path)) {
      _writing.remove(writingKey);
      throw StateError('断点标识路径不能是符号链接或目录');
    }
    try {
      if (capture == null) {
        await _receive(task, part, validator);
      } else if (!await _isRegularFilePath(part.path) ||
          await part.length() != capture.length) {
        throw const FormatException('播放副本长度不符');
      }
      if (!await _isRegularFilePath(part.path)) {
        throw StateError('临时下载路径已变为符号链接或非普通文件');
      }
      final ext = await audioExtension(part);
      if (ext == null) {
        await _deleteSafeFile(part.path);
        throw const FormatException('下载内容不是可识别的音频');
      }
      if (task.kind == DownloadTaskKind.playCache &&
          task.quality == AudioQuality.lossless &&
          !const {'flac', 'ape', 'wav'}.contains(ext)) {
        await _deleteSafeFile(part.path);
        throw const FormatException('返回的文件未确认无损，请选择其他音质重试');
      }
      final stem = target.substring(0, target.lastIndexOf('.'));
      final activeTargets = task.kind == DownloadTaskKind.download
          ? _activeDownloadPaths
          : _activeCachePaths;
      // 独占创建占位文件，只替换本次创建的路径。旧包下载和同名 LRC 均保留。
      for (var i = 0; ; i++) {
        final name = i == 0 ? stem : '$stem ($i)';
        final file = File('$name.$ext');
        final fileType = await _typeWithoutFollowingLinks(file.path);
        if (fileType == FileSystemEntityType.link) {
          throw StateError('成品路径不能是符号链接');
        }
        if (fileType == FileSystemEntityType.directory) {
          throw StateError('成品路径已被目录占用');
        }
        final lyricPath = '$name.lrc';
        if (await File(lyricPath).exists()) continue;
        _retainActivePath(activeTargets, file.path);
        try {
          await file.create(exclusive: true);
        } on PathExistsException {
          _releaseActivePath(activeTargets, file.path);
          continue;
        } catch (_) {
          _releaseActivePath(activeTargets, file.path);
          rethrow;
        }
        try {
          if (task.cancelToken.isCancelled) throw task.cancelToken.cancelError!;
          if (!await _isRegularFilePath(part.path) ||
              !await _isRegularFilePath(file.path)) {
            throw StateError('发布路径已变为符号链接或非普通文件');
          }
          await part.rename(file.path);
          return file.path;
        } catch (_) {
          await _deleteSafeFile(file.path);
          _releaseActivePath(activeTargets, file.path);
          rethrow;
        }
      }
    } finally {
      try {
        if (task.cancelToken.isCancelled) {
          await _clearResumeFiles(part, validator);
        } else if (!await _isRegularFilePath(part.path)) {
          await _deleteSafeFile(validator.path);
        }
      } on FileSystemException catch (error) {
        debugPrint('[Download] 无法清理临时文件: $error');
      } finally {
        _writing.remove(writingKey);
      }
    }
  }

  // 只接受强 ETag。断点必须属于同一首歌、音质和请求资源，不在磁盘保存签名 URL。
  static final _strongTag = RegExp(r'^"[!#-~]*"$');

  Future<void> _receive(_PendingTask task, File part, File validator) async {
    final identity = jsonEncode([
      task.song.source.name,
      DownloadIndex.keyFor(task.song),
      task.quality.apiValue,
      task.url,
    ]);
    final resource = sha256.convert(utf8.encode(identity)).toString();

    var partState = await _resumePathState(part.path);
    var validatorState = await _resumePathState(validator.path);
    if (partState.type == FileSystemEntityType.link ||
        validatorState.type == FileSystemEntityType.link) {
      throw StateError('断点路径不能是符号链接');
    }
    if (partState.type != FileSystemEntityType.file &&
        partState.type != FileSystemEntityType.notFound) {
      throw StateError('临时下载路径不是普通文件');
    }
    if (validatorState.type != FileSystemEntityType.file &&
        validatorState.type != FileSystemEntityType.notFound) {
      throw StateError('断点标识路径不是普通文件');
    }

    String? tag;
    int? knownTotal;
    var offset = 0;
    if (partState.type == FileSystemEntityType.file &&
        validatorState.type == FileSystemEntityType.file) {
      try {
        if (validatorState.size > 4096) {
          await _clearResumeFiles(part, validator);
          partState = await _resumePathState(part.path);
          validatorState = await _resumePathState(validator.path);
        } else {
          final lines = await validator.readAsLines();
          final parsedTotal = lines.length == 3 ? int.tryParse(lines[2]) : null;
          if (lines.length == 3 &&
              lines[0] == resource &&
              _strongTag.hasMatch(lines[1]) &&
              parsedTotal != null &&
              parsedTotal >= -1) {
            tag = lines[1];
            knownTotal = parsedTotal == -1 ? null : parsedTotal;
            offset = partState.size;
            if (offset <= 0 || (knownTotal != null && offset >= knownTotal)) {
              await _clearResumeFiles(part, validator);
              partState = await _resumePathState(part.path);
              validatorState = await _resumePathState(validator.path);
            }
          } else {
            await _clearResumeFiles(part, validator);
            partState = await _resumePathState(part.path);
            validatorState = await _resumePathState(validator.path);
          }
        }
      } on FormatException {
        await _clearResumeFiles(part, validator);
        partState = await _resumePathState(part.path);
        validatorState = await _resumePathState(validator.path);
      } on FileSystemException {
        // 暂存文件或标识暂时不可读时保留现场，恢复权限后仍可重试。
        rethrow;
      }
    } else if (partState.type == FileSystemEntityType.file ||
        validatorState.type == FileSystemEntityType.file) {
      // 只有一半断点元数据时，不能把残件当作新文件的前缀。
      await _clearResumeFiles(part, validator);
      partState = await _resumePathState(part.path);
      validatorState = await _resumePathState(validator.path);
    }

    Future<void> assertResumeState() async {
      if (!await _sameResumePathState(part.path, partState) ||
          !await _sameResumePathState(validator.path, validatorState)) {
        throw _ResumeStateChangedException('断点文件已被其他任务替换');
      }
    }

    Future<void> discardResumeIfOwned() async {
      try {
        await assertResumeState();
      } on _ResumeStateChangedException {
        return;
      }
      await _clearResumeFiles(part, validator);
    }

    Future<void> writeMarker(String value) async {
      await assertResumeState();
      await validator.writeAsString(value, flush: true);
      validatorState = await _resumePathState(validator.path);
    }

    Future<Response<ResponseBody>> request() => _dio.get<ResponseBody>(
      task.url,
      cancelToken: task.cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        headers: {
          HttpHeaders.acceptEncodingHeader: 'identity',
          if (offset > 0) HttpHeaders.rangeHeader: 'bytes=$offset-',
          if (offset > 0) HttpHeaders.ifRangeHeader: tag,
        },
      ),
    );

    Future<void> cancelResponse(Response<ResponseBody> response) async {
      try {
        await response.data?.stream.listen(null).cancel();
      } catch (_) {
        // The response is being abandoned anyway.
      }
    }

    late Response<ResponseBody> response;
    try {
      response = await request();
    } on DioException catch (error) {
      if (offset == 0 || error.response?.statusCode != 416) rethrow;
      // 已过期的断点只重试一次整文件下载，旧断点不再参与后续写入。
      await discardResumeIfOwned();
      offset = 0;
      tag = null;
      knownTotal = null;
      partState = await _resumePathState(part.path);
      validatorState = await _resumePathState(validator.path);
      response = await request();
    }

    var responseTag = response.headers.value(HttpHeaders.etagHeader);
    if (offset > 0 &&
        response.statusCode == HttpStatus.partialContent &&
        responseTag != tag) {
      await cancelResponse(response);
      await discardResumeIfOwned();
      offset = 0;
      tag = null;
      knownTotal = null;
      partState = await _resumePathState(part.path);
      validatorState = await _resumePathState(validator.path);
      response = await request();
      responseTag = response.headers.value(HttpHeaders.etagHeader);
    }

    final stream = response.data!.stream;
    final type =
        response.headers.value(HttpHeaders.contentTypeHeader)?.toLowerCase() ??
        '';
    if (type.startsWith('application/json') || type.startsWith('text/html')) {
      await cancelResponse(response);
      // 尚未写入响应正文，原断点仍可用于重试。
      throw const FormatException('服务器返回错误页面');
    }

    final requestOffset = offset;
    final sameStrongTag = requestOffset > 0 && responseTag == tag;
    final expectedTotal = sameStrongTag ? knownTotal : null;
    var total = response.data!.contentLength;
    if (response.statusCode == HttpStatus.partialContent) {
      final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(
        response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
      );
      final rangeStart = range == null ? null : int.tryParse(range[1]!);
      final rangeEnd = range == null ? null : int.tryParse(range[2]!);
      final rangeTotal = range == null ? null : int.tryParse(range[3]!);
      if (rangeStart == null ||
          rangeEnd == null ||
          rangeTotal == null ||
          rangeStart != requestOffset ||
          rangeEnd + 1 != rangeTotal ||
          rangeTotal <= requestOffset ||
          (total >= 0 && requestOffset + total != rangeTotal) ||
          (expectedTotal != null && rangeTotal != expectedTotal)) {
        await cancelResponse(response);
        await discardResumeIfOwned();
        throw const _ResumeDiscardException('续传区间或总长与本地断点不一致');
      }
      total = rangeTotal;
      if (knownTotal == null) {
        await writeMarker('$resource\n${responseTag ?? tag}\n$total');
        knownTotal = total;
      }
    } else if (response.statusCode == HttpStatus.ok) {
      if (response.headers.value(HttpHeaders.contentRangeHeader) != null ||
          (expectedTotal != null && total >= 0 && total != expectedTotal)) {
        await cancelResponse(response);
        await discardResumeIfOwned();
        throw const _ResumeDiscardException('完整响应总长与本地断点不一致');
      }
      offset = 0;
      total = total >= 0 ? total : (expectedTotal ?? -1);
    } else {
      await cancelResponse(response);
      throw const FormatException('下载响应异常');
    }

    await assertResumeState();
    if (offset == 0) {
      if (responseTag != null && _strongTag.hasMatch(responseTag)) {
        await writeMarker(
          '$resource\n$responseTag\n${total >= 0 ? total : -1}',
        );
      } else {
        await _deleteSafeFile(validator.path);
        validatorState = await _resumePathState(validator.path);
      }
    }

    await assertResumeState();
    final output = await part.open(
      mode: offset > 0 ? FileMode.append : FileMode.write,
    );
    if (!await _isRegularFilePath(part.path)) {
      await output.close();
      throw StateError('临时下载路径已变为符号链接或非普通文件');
    }
    partState = await _resumePathState(part.path);
    var received = offset;
    var discardOnError = false;
    try {
      const writeBufferSize = 256 * 1024;
      final writeBuffer = Uint8List(writeBufferSize);
      var buffered = 0;
      Future<void> flushWriteBuffer() async {
        final count = buffered;
        if (count == 0) return;
        await assertResumeState();
        await output.writeFrom(writeBuffer, 0, count);
        buffered = 0;
        partState = await _resumePathState(part.path);
      }

      Future<void> writeChunk(List<int> chunk) async {
        if (chunk.length >= writeBufferSize) {
          await flushWriteBuffer();
          await assertResumeState();
          await output.writeFrom(chunk);
          received += chunk.length;
          partState = await _resumePathState(part.path);
        } else {
          if (buffered + chunk.length > writeBufferSize) {
            await flushWriteBuffer();
          }
          writeBuffer.setRange(buffered, buffered + chunk.length, chunk);
          buffered += chunk.length;
          received += chunk.length;
        }
        task.onProgress?.call(received, total);
      }

      final iterator = StreamIterator<Uint8List>(stream);
      final pending = <Uint8List>[];
      final sample = <int>[];
      try {
        Future<bool> readSampleChunk() async {
          if (!await iterator.moveNext()) return false;
          final chunk = iterator.current;
          pending.add(chunk);
          final remaining = 4096 - sample.length;
          sample.addAll(
            chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
          );
          if (_looksLikeErrorPayload(sample)) {
            await iterator.cancel();
            throw const _ResumeDiscardException('服务器返回错误页面');
          }
          return true;
        }

        await readSampleChunk();
        while (sample.length < 4096 &&
            requestOffset == 0 &&
            !_looksLikeKnownAudioPayload(sample) &&
            await readSampleChunk()) {}
        while (pending.isNotEmpty) {
          await writeChunk(pending.removeAt(0));
        }
        while (await iterator.moveNext()) {
          await writeChunk(iterator.current);
        }
      } catch (error) {
        if (error is! FormatException &&
            error is! _ResumeStateChangedException &&
            !task.cancelToken.isCancelled) {
          try {
            for (final chunk in pending) {
              await writeChunk(chunk);
            }
            await flushWriteBuffer();
          } catch (_) {
            // Preserve the original transfer error.
          }
        }
        rethrow;
      } finally {
        await iterator.cancel();
      }
      await flushWriteBuffer();
      if (received == requestOffset && response.statusCode == 206) {
        throw const _ResumeDiscardException('续传响应没有正文');
      }
      if (total >= 0 && received > total) {
        throw const _ResumeDiscardException('下载内容超过声明总长');
      }
      if (total >= 0 && received != total) {
        throw const FormatException('下载长度不完整');
      }
    } catch (error) {
      discardOnError = error is _ResumeDiscardException;
      rethrow;
    } finally {
      await output.close();
      if (discardOnError) {
        await discardResumeIfOwned();
      }
    }
  }

  /// User downloads await this step before becoming visible as completed.
  /// Playback cache files remain untouched and do not fetch metadata or lyrics.
  Future<DownloadMetadataResult> writeDownloadMetadata({
    required String filePath,
    String? sourcePath,
    required Song song,
    String? lyricsText,
    bool saveLyricsFile = false,
    Uint8List? coverBytes,
  }) => DownloadMetadataWriter.write(
    filePath: filePath,
    sourcePath: sourcePath,
    song: song,
    lyricsText: lyricsText,
    saveLyricsFile: saveLyricsFile,
    coverBytes: coverBytes,
  );

  Future<void> cancel(String cacheKey) async =>
      _cancel(cacheKey, DownloadTaskKind.download);

  void cancelCache(String cacheKey) =>
      _cancel(cacheKey, DownloadTaskKind.playCache);

  void _cancel(String key, DownloadTaskKind kind) {
    bool matches(_PendingTask task) =>
        task.kind == kind && cacheKeyFor(task.song, task.quality) == key;
    for (final task in _queue.where(matches).toList()) {
      _queue.remove(task);
      task.completer.completeError(StateError('下载已取消'));
    }
    for (final task in _active.where(matches)) {
      task.cancelToken.cancel();
    }
  }

  /// 删除文件（若存在）。
  Future<void> deleteFile(String path) async {
    await _deleteSafeFile(path);
  }

  /// 只删除索引记录对应的下载目录直属普通文件。
  /// 根目录、目录、符号链接和目录外路径都会被拒绝。
  Future<bool> deleteManagedDownloadFile(
    String path, {
    FutureOr<bool> Function(String path)? isProtected,
  }) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return true;
    if (type != FileSystemEntityType.file) return false;
    final root = (await downloadDir()).path;
    final parent = File(path).parent.path;
    if (parent != root && !await FileSystemEntity.identical(root, parent)) {
      return false;
    }
    final normalized = File(path).absolute.uri.normalizePath().toFilePath();
    final normalizedRoot = Directory(
      root,
    ).absolute.uri.normalizePath().toFilePath();
    if (normalized == normalizedRoot || normalized == root) return false;
    final protected = isProtected?.call(path);
    if (protected is Future<bool> ? await protected : (protected ?? false)) {
      return false;
    }
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    try {
      await File(path).delete();
      return true;
    } on PathNotFoundException {
      return true;
    }
  }

  /// 原子替换受管下载目录中的旧文件（主动重新下载/切换音质时避免遗留 `(1)` 孤立文件）。
  /// 要求 [stagedPath] 与 [targetPath] 均位于当前下载根目录且为普通文件，非符号链接且未被保护。
  Future<bool> replaceManagedDownloadFile({
    required String stagedPath,
    required String targetPath,
    FutureOr<bool> Function(String path)? isProtected,
  }) async {
    if (_pathKey(stagedPath) == _pathKey(targetPath)) return true;
    final stagedType = await FileSystemEntity.type(
      stagedPath,
      followLinks: false,
    );
    if (stagedType != FileSystemEntityType.file) return false;
    final targetType = await FileSystemEntity.type(
      targetPath,
      followLinks: false,
    );
    if (targetType != FileSystemEntityType.file &&
        targetType != FileSystemEntityType.notFound) {
      return false;
    }
    final root = (await downloadDir()).path;
    final stagedParent = File(stagedPath).parent.path;
    final targetParent = File(targetPath).parent.path;
    if (stagedParent != root &&
        !await FileSystemEntity.identical(root, stagedParent)) {
      return false;
    }
    if (targetParent != root &&
        !await FileSystemEntity.identical(root, targetParent)) {
      return false;
    }
    final normalizedRoot = Directory(
      root,
    ).absolute.uri.normalizePath().toFilePath();
    final normalizedTarget = File(
      targetPath,
    ).absolute.uri.normalizePath().toFilePath();
    if (normalizedTarget == normalizedRoot || normalizedTarget == root) {
      return false;
    }
    final protected = isProtected?.call(targetPath);
    if (protected is Future<bool> ? await protected : (protected ?? false)) {
      return false;
    }
    try {
      await File(stagedPath).rename(targetPath);
      return true;
    } on FileSystemException {
      if (!Platform.isWindows || targetType != FileSystemEntityType.file) {
        return false;
      }
      final backup = File('$targetPath.replace.bak');
      try {
        await File(targetPath).rename(backup.path);
        await File(stagedPath).rename(targetPath);
        await _deleteSafeFile(backup.path);
        return true;
      } catch (_) {
        if (await _isRegularFilePath(backup.path) &&
            !await _isRegularFilePath(targetPath)) {
          try {
            await backup.rename(targetPath);
          } catch (_) {}
        }
        return false;
      }
    }
  }

  /// 只用作变更线索，不证明文件归属。不纳入 ctime，避免 Android 媒体扫描或备份误触发变更。
  Future<String?> downloadStamp(String path) async {
    if (!await _isRegularFilePath(path)) return null;
    final stat = await File(path).stat();
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) return null;
    return '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
  }

  /// 获取文件大小（字节），不存在返回 0。
  Future<int> fileSize(String path) async {
    if (!await _isRegularFilePath(path)) return 0;
    final stat = await FileStat.stat(path);
    return stat.type == FileSystemEntityType.file ? stat.size : 0;
  }

  static const _cacheIoConcurrency = 8;

  Future<void> _forEachCacheIo<T>(
    List<T> items,
    Future<void> Function(T item) action,
  ) async {
    if (items.isEmpty) return;
    final workers = items.length < _cacheIoConcurrency
        ? items.length
        : _cacheIoConcurrency;
    var cursor = 0;
    Future<void> run() async {
      while (cursor < items.length) {
        await action(items[cursor++]);
      }
    }

    await Future.wait([for (var i = 0; i < workers; i++) run()]);
  }

  /// 只接受播放缓存根目录下的直属普通文件。
  Future<bool> isCacheFile(String path, {String? root}) async {
    final dir = root ?? (await playCacheDir()).path;
    if (File(path).parent.path != dir &&
        !await FileSystemEntity.identical(dir, File(path).parent.path)) {
      return false;
    }
    return await FileSystemEntity.type(path, followLinks: false) ==
        FileSystemEntityType.file;
  }

  /// 只删除缓存索引指定的直属文件，不遍历同目录的下载和用户文件。
  /// 返回 true 表示文件已实际删除或本就不存在；返回 false 表示因保护/符号链接/目录不匹配跳过删盘。
  Future<bool> deleteCacheFile(
    String path, {
    FutureOr<bool> Function(String path)? isProtected,
    Future<String> Function()? resolveCacheDirPath,
    void Function(int bytes)? onDeleted,
  }) async {
    if (_hasActivePath(_activeDownloadPaths, path)) return false;
    final before = isProtected?.call(path);
    if (before is Future<bool> ? await before : (before ?? false)) return false;
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return true;
    if (type != FileSystemEntityType.file) {
      return false;
    }
    final dirPath = resolveCacheDirPath != null
        ? await resolveCacheDirPath()
        : (await playCacheDir()).path;
    final parent = File(path).parent.path;
    if (parent != dirPath &&
        !await FileSystemEntity.identical(dirPath, parent)) {
      return false;
    }
    if (_hasActivePath(_activeDownloadPaths, path)) return false;
    final after = isProtected?.call(path);
    if (after is Future<bool> ? await after : (after ?? false)) return false;
    if (_hasActivePath(_activeDownloadPaths, path)) return false;
    final size = await fileSize(path);
    await deleteFile(path);
    onDeleted?.call(size);
    return true;
  }

  /// LRU 清理播放缓存至 [maxBytes]（默认 [AppConfig.playCacheMaxBytes]）以下。
  ///
  /// [entries] 为当前缓存索引（按 cachedAt 升序排列）。
  /// [excludePaths] 中的文件跳过清理（如正在播放的文件）。
  /// 返回清理后每个被检查路径的已知字节数（已删/不存在记为 0），供上层复用免二次 stat。
  Future<Map<String, int>> prunePlayCache(
    List<({String cacheKey, String filePath, DateTime cachedAt})> entries, {
    int? maxBytes,
    Set<String> excludePaths = const {},
    FutureOr<bool> Function(String path)? isProtected,
  }) async {
    int totalSize = 0;
    final fileSizes = <String, int>{};
    await _forEachCacheIo(entries, (entry) async {
      if (_hasActivePath(_activeDownloadPaths, entry.filePath)) return;
      final before = isProtected?.call(entry.filePath);
      if (before is Future<bool> ? await before : (before ?? false)) return;
      final size = await fileSize(entry.filePath);
      if (_hasActivePath(_activeDownloadPaths, entry.filePath)) return;
      final after = isProtected?.call(entry.filePath);
      if (after is Future<bool> ? await after : (after ?? false)) return;
      fileSizes[entry.filePath] = size;
      totalSize += size;
    });

    final limit = maxBytes ?? AppConfig.playCacheMaxBytes;
    if (limit < 0) return fileSizes; // 小于 0 代表无限制
    if (totalSize <= limit) return fileSizes;

    // 按 cachedAt 升序删除最旧条目
    final sorted = List.of(entries)
      ..sort((a, b) => a.cachedAt.compareTo(b.cachedAt));

    Future<String>? cacheDirFuture;
    Future<String> resolveCacheDir() =>
        cacheDirFuture ??= playCacheDir().then((d) => d.path);

    for (final entry in sorted) {
      if (totalSize <= limit) break;
      if (excludePaths.contains(entry.filePath)) continue;
      final size = fileSizes[entry.filePath];
      if (size == null) continue;
      if (_hasActivePath(_activeDownloadPaths, entry.filePath)) {
        totalSize -= size;
        fileSizes.remove(entry.filePath);
        continue;
      }
      final protected = isProtected?.call(entry.filePath);
      if (protected is Future<bool> ? await protected : (protected ?? false)) {
        totalSize -= size;
        fileSizes.remove(entry.filePath);
        continue;
      }
      try {
        final deleted = await deleteCacheFile(
          entry.filePath,
          isProtected: isProtected,
          resolveCacheDirPath: resolveCacheDir,
        );
        if (deleted) {
          totalSize -= size;
          fileSizes[entry.filePath] = 0;
        } else {
          // 跳过删盘（受保护/非缓存目录/符号链接）时不标 0，交由上层按真实磁盘状态校验。
          fileSizes.remove(entry.filePath);
        }
      } catch (error) {
        debugPrint('[Download] LRU 清理跳过异常文件 (${entry.filePath}): $error');
      }
    }
    return fileSizes;
  }

  /// 关闭 Dio（应用退出时调用）。
  void dispose() {
    _dio.close();
  }
}
