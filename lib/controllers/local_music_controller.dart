import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/folder_filter.dart';
import '../models/music_models.dart';
import '../services/desktop_cover_cache_io.dart'
    if (dart.library.js_interop) '../services/desktop_cover_cache_web.dart';
import '../services/local_lyrics_service.dart';
import 'download_controller.dart';

/// 桌面本地音乐扫描结果（含不可访问目录与错误标记，供上层反馈）。
class DesktopLocalScanResult {
  const DesktopLocalScanResult({
    required this.songs,
    this.unavailableFolders = const [],
    this.hadErrors = false,
  });

  final List<Song> songs;
  final List<String> unavailableFolders;
  final bool hadErrors;

  bool get isPartial => unavailableFolders.isNotEmpty || hadErrors;
}

class LocalMusicController extends ChangeNotifier {
  LocalMusicController({
    DownloadController? downloads,
    List<String>? desktopDefaultRootsOverride,
    String? coverCacheDirOverride,
    Future<DesktopLocalScanResult> Function(
      List<String> roots,
      String? coverCacheDir,
    )?
    desktopScannerOverride,
    bool autoInit = true,
  }) : _downloads = downloads,
       _desktopDefaultRootsOverride = desktopDefaultRootsOverride,
       _coverCacheDirOverride = coverCacheDirOverride,
       _desktopScannerOverride = desktopScannerOverride {
    initialized = autoInit ? _init() : Future.value();
    _downloads?.addListener(_syncDownloads);
    _syncDownloads();
  }

  final DownloadController? _downloads;

  /// 已读取手选目录和排除规则。下载目录的扫描独立完成。
  late final Future<void> initialized;
  int _filesRevision = -1;
  bool _syncingDownloads = false;
  bool _downloadScanIncomplete = false;
  List<Song> _folderSongs = const [];
  List<Song> _downloadSongs = const [];

  bool get followsDownloads => _downloads != null;
  bool get downloadScanIncomplete => _downloadScanIncomplete;

  // 复用已下载页的文件快照。使用路径作为本地身份，不把歌曲的远端
  // 标识或移除下载的权限带进本地音乐，也不把自动来源写入手选目录。
  void _syncDownloads() {
    final downloads = _downloads;
    if (downloads == null) return;
    if (downloads.scanning) {
      if (!_syncingDownloads) {
        _syncingDownloads = true;
        notifyListeners();
      }
      return;
    }
    if (!_syncingDownloads && _filesRevision == downloads.filesRevision) return;
    _syncingDownloads = false;
    _downloadScanIncomplete = downloads.partialScan;
    _filesRevision = downloads.filesRevision;
    _downloadSongs = [
      for (final entry in downloads.downloadEntries)
        if (entry.status == DownloadStatus.downloaded && entry.filePath != null)
          entry.discovered
              ? entry.song
              : Song(
                  id: entry.filePath!,
                  hash: entry.filePath!,
                  source: SongSource.local,
                  title: entry.song.title,
                  artist: entry.song.artist,
                  albumName: entry.song.albumName,
                  coverUrl: entry.song.coverUrl,
                  duration: entry.song.duration,
                ),
    ];
    _mergeDesktopSongs();
    notifyListeners();
  }

  static final _pathSepRegExp = RegExp(r'[/\\]');

  String _canonicalDesktopPathKey(
    String path, [
    Map<String, String>? resolvedParents,
  ]) {
    final normalized = path.trim();
    if (normalized.isEmpty) return normalized;
    final fold = Platform.isWindows || Platform.isMacOS;
    try {
      final sep = normalized.lastIndexOf(_pathSepRegExp);
      final name = sep >= 0 ? normalized.substring(sep + 1) : normalized;
      final parentPath = File(normalized).parent.path;
      final parentResolved = resolvedParents != null
          ? resolvedParents.putIfAbsent(
              parentPath,
              () => Directory(parentPath).resolveSymbolicLinksSync(),
            )
          : Directory(parentPath).resolveSymbolicLinksSync();
      final joined = '$parentResolved${Platform.pathSeparator}$name';
      return fold ? joined.toLowerCase() : joined;
    } catch (_) {
      return fold ? normalized.toLowerCase() : normalized;
    }
  }

  void _mergeDesktopSongs() {
    if (_downloads == null) {
      _rawSongs = _folderSongs;
    } else {
      final resolvedParents = <String, String>{};
      final byPath = <String, Song>{
        for (final song in _downloadSongs)
          _canonicalDesktopPathKey(song.id, resolvedParents): song,
        for (final song in _folderSongs)
          _canonicalDesktopPathKey(song.id, resolvedParents): song,
      };
      _rawSongs = byPath.values.toList()
        ..sort((a, b) => a.title.compareTo(b.title));
    }
    _folderDisplayNames.clear();
    for (final song in _rawSongs) {
      _recordFolderDisplayName(song.id);
    }
    _applyFolderFilter();
  }

  @override
  void dispose() {
    _downloads?.removeListener(_syncDownloads);
    super.dispose();
  }

  static const _channel = MethodChannel('kgka_music_hl/local_music');

  static Future<bool> openAndroidFolder(String path) async {
    try {
      return await _channel.invokeMethod<bool>('openFolder', {'path': path}) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static const _excludedFoldersKey = 'settings.local_music_excluded_folders';
  static const _customFoldersKey = 'settings.local_music_custom_folders';
  static const _desktopInitializedKey =
      'settings.local_music_desktop_initialized';

  static const Set<String> _supportedExtensions = {
    '.mp3',
    '.flac',
    '.m4a',
    '.wav',
    '.ogg',
    '.aac',
    '.opus',
  };

  final List<String>? _desktopDefaultRootsOverride;
  final String? _coverCacheDirOverride;
  final Future<DesktopLocalScanResult> Function(
    List<String> roots,
    String? coverCacheDir,
  )?
  _desktopScannerOverride;

  bool _hasPermission = false;
  List<Song> _songs = [];
  List<Song> _rawSongs = [];
  final Set<String> _excludedFolders = {};
  final List<String> _customFolders = [];
  List<String> _unavailableFolders = const [];
  bool _partialScan = false;
  bool _isScanning = false;

  /// 桌面端扫描请求序号与串行循环：目录在扫描途中连续增删时，
  /// 过期扫描结果会被丢弃，循环自动以最新目录配置重新扫描。
  int _scanSerial = 0;
  Future<DesktopLocalScanResult?>? _desktopScanLoop;

  /// 专辑封面缓存（albumId -> bytes，Android MediaStore 使用）
  final Map<String, Uint8List> _albumArtCache = {};

  /// 规范化文件夹路径 -> 原始大小写路径（仅用于界面展示）。
  final Map<String, String> _folderDisplayNames = {};

  bool get isDesktopMode =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  bool get usesMediaStore => !kIsWeb && Platform.isAndroid;

  bool get isSupportedPlatform => usesMediaStore || isDesktopMode;

  bool get hasPermission => _hasPermission;
  List<Song> get songs => _songs;
  bool get isScanning => _isScanning || (_syncingDownloads && _songs.isEmpty);

  /// 桌面端已配置的扫描根目录列表。
  List<String> get customFolders => List.unmodifiable(_customFolders);

  /// 最近一次扫描中不存在或无法读取的目录列表。
  List<String> get unavailableFolders => List.unmodifiable(_unavailableFolders);

  /// 最近一次扫描是否存在失联/不可读目录或读取异常。
  bool get isPartialScan => _partialScan;

  /// 已排除的文件夹列表（规范化后的绝对路径）。
  Set<String> get excludedFolders => Set.unmodifiable(_excludedFolders);

  /// 扫描到的全部音频所在文件夹及歌曲数量（未应用排除规则），
  /// 供「扫描目录设置」界面展示与勾选。
  List<({String folder, int count})> get availableFolders {
    return [
      for (final entry in FolderFilter.folderCounts(_rawSongs))
        (
          folder: _folderDisplayNames[entry.folder] ?? entry.folder,
          count: entry.count,
        ),
    ];
  }

  /// 该目录是否被直接加入排除列表（不含继承自上级目录的排除）。
  bool isFolderExcludedDirectly(String folder) {
    final normalized = FolderFilter.normalizeFolderPath(folder);
    return normalized != null && _excludedFolders.contains(normalized);
  }

  /// 若该目录因某个上级目录被排除而继承排除，返回对应上级目录路径（用于展示提示）。
  String? excludedAncestorOf(String folder) {
    final normalized = FolderFilter.normalizeFolderPath(folder);
    if (normalized == null) return null;
    for (final excluded in _excludedFolders) {
      if (normalized.startsWith('$excluded/')) {
        return _folderDisplayNames[excluded] ?? excluded;
      }
    }
    return null;
  }

  bool isFolderExcluded(String folder) {
    return isFolderExcludedDirectly(folder) ||
        excludedAncestorOf(folder) != null;
  }

  Future<void> _init() async {
    await _loadExcludedFolders();
    if (isDesktopMode) {
      await _initDesktopFolders();
      return;
    }
    await refreshPermission();
  }

  Future<void> _initDesktopFolders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final initialized = prefs.getBool(_desktopInitializedKey) ?? false;
      final stored = prefs.getStringList(_customFoldersKey);
      _customFolders.clear();
      if (stored != null) {
        for (final path in stored) {
          final trimmed = path.trim();
          if (trimmed.isNotEmpty && !_customFolders.contains(trimmed)) {
            _customFolders.add(trimmed);
          }
        }
      } else if (!initialized) {
        final defaults =
            _desktopDefaultRootsOverride ?? _defaultDesktopMusicFolders();
        for (final dirPath in defaults) {
          if (Directory(dirPath).existsSync() &&
              !_customFolders.contains(dirPath)) {
            _customFolders.add(dirPath);
          }
        }
        await prefs.setBool(_desktopInitializedKey, true);
        await prefs.setStringList(_customFoldersKey, _customFolders);
      }
      _hasPermission = true;
      _applyFolderFilter();
      notifyListeners();
      if (_customFolders.isNotEmpty) {
        await _scanDesktopFolders();
      }
    } catch (e) {
      debugPrint('Error initializing desktop local music: $e');
    }
  }

  static List<String> _defaultDesktopMusicFolders() {
    final home = Platform.isWindows
        ? Platform.environment['USERPROFILE']
        : Platform.environment['HOME'];
    if (home == null || home.trim().isEmpty) return const [];
    return ['${home.trim()}${Platform.pathSeparator}Music'];
  }

  /// 返回本次所选根目录是否可读。其他目录失联仍由 isPartialScan 报告。
  Future<bool> addFolder(String folderPath) async {
    if (!isDesktopMode) return false;
    final trimmed = folderPath.trim();
    if (trimmed.isEmpty) return false;
    final dir = Directory(trimmed);
    if (!await dir.exists()) return false;
    final canonical = dir.absolute.path;
    final normalized = FolderFilter.normalizeFolderPath(canonical);
    bool matches(String root) =>
        root == canonical ||
        (normalized != null &&
            FolderFilter.normalizeFolderPath(root) == normalized);
    if (!_customFolders.any(matches)) {
      _customFolders.add(canonical);
      await _persistCustomFolders();
    }
    _hasPermission = true;
    notifyListeners();
    final result = await _scanDesktopFolders();
    return result != null &&
        _customFolders.any(matches) &&
        !result.unavailableFolders.any(matches);
  }

  /// 桌面端移除自定义本地音乐目录并立即重扫。
  Future<void> removeFolder(String folderPath) async {
    if (!isDesktopMode) return;
    final targetNorm = FolderFilter.normalizeFolderPath(folderPath);
    final before = _customFolders.length;
    _customFolders.removeWhere(
      (existing) =>
          existing == folderPath ||
          (targetNorm != null &&
              FolderFilter.normalizeFolderPath(existing) == targetNorm),
    );
    if (_customFolders.length == before) return;
    await _persistCustomFolders();
    notifyListeners();
    await scanLocalMusic();
  }

  Future<void> _persistCustomFolders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_desktopInitializedKey, true);
      await prefs.setStringList(_customFoldersKey, _customFolders);
    } catch (e) {
      debugPrint('Error persisting custom local folders: $e');
    }
  }

  Future<void> _loadExcludedFolders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getStringList(_excludedFoldersKey) ?? const [];
      _excludedFolders
        ..clear()
        ..addAll(
          stored.map(FolderFilter.normalizeFolderPath).whereType<String>(),
        );
    } catch (e) {
      debugPrint('Error loading excluded folders: $e');
    }
  }

  Future<void> _persistExcludedFolders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_excludedFoldersKey, _excludedFolders.toList());
    } catch (e) {
      debugPrint('Error persisting excluded folders: $e');
    }
  }

  /// 设置某个文件夹是否被排除。返回后本地音乐列表会即时更新。
  Future<void> setFolderExcluded(String folder, bool excluded) async {
    final normalized = FolderFilter.normalizeFolderPath(folder);
    if (normalized == null) return;
    final changed = excluded
        ? _excludedFolders.add(normalized)
        : _excludedFolders.remove(normalized);
    if (!changed) return;
    _applyFolderFilter();
    notifyListeners();
    await _persistExcludedFolders();
  }

  /// 清空全部排除规则，恢复扫描所有目录。
  Future<void> clearExcludedFolders() async {
    if (_excludedFolders.isEmpty) return;
    _excludedFolders.clear();
    _applyFolderFilter();
    notifyListeners();
    await _persistExcludedFolders();
  }

  /// 应用排除规则：从原始扫描结果生成展示列表。
  void _applyFolderFilter() {
    _songs = FolderFilter.filterSongs(_rawSongs, _excludedFolders);
  }

  int _permissionGeneration = 0;
  bool _requesting = false;

  void _setAudioPermission(bool granted) {
    if (_hasPermission == granted) return;
    _hasPermission = granted;
    _permissionGeneration++;
    if (!granted) {
      _isScanning = false;
      _rawSongs = [];
      _songs = [];
      _folderDisplayNames.clear();
      _albumArtCache.clear();
      _scanFailed = false;
    }
    notifyListeners();
  }

  bool _scanFailed = false;
  bool get scanFailed => _scanFailed;

  /// 从系统设置返回时只处理权限变化，避免每次切回前台都扫描媒体库。
  Future<bool> refreshPermission() async {
    if (!usesMediaStore || _requesting) return false;
    try {
      final granted =
          await _channel.invokeMethod<bool>('hasPermission') ?? false;
      if (_requesting || granted == _hasPermission) return false;
      _setAudioPermission(granted);
      if (granted) await scanLocalMusic();
      return true;
    } catch (e) {
      debugPrint('Error checking audio permission: $e');
      return false;
    }
  }

  Future<bool> requestPermission() async {
    if (isDesktopMode) {
      _hasPermission = true;
      notifyListeners();
      return true;
    }
    if (!usesMediaStore || _requesting) return false;
    _requesting = true;
    try {
      final granted = await _channel.invokeMethod<bool>('requestPermission') ?? false;
      _setAudioPermission(granted);
    } catch (e) {
      debugPrint('Error requesting audio permission: $e');
      return false;
    } finally {
      _requesting = false;
    }
    if (_hasPermission) await scanLocalMusic();
    return _hasPermission;
  }

  Future<bool> scanLocalMusic() async {
    if (kIsWeb) return false;
    if (isDesktopMode) {
      final refresh = _downloads?.rescanDownloads();
      final result = await _scanDesktopFolders();
      await refresh;
      return result != null && !result.isPartial && !downloadScanIncomplete;
    }
    if (_isScanning || !usesMediaStore || !_hasPermission) return false;
    final generation = _permissionGeneration;
    _isScanning = true;
    notifyListeners();

    try {
      final List<dynamic> result = await _channel.invokeMethod('getLocalSongs');
      if (generation != _permissionGeneration) return false;
      final List<Song> list = [];

      for (final item in result) {
        if (item is Map) {
          final filePath = item['filePath'] as String? ?? '';
          final title = item['title'] as String? ?? '未知歌曲';
          final artist = item['artist'] as String? ?? '未知艺人';
          final rawAlbum = (item['album'] as String?)?.trim();
          final albumName =
              (rawAlbum != null && rawAlbum.isNotEmpty) ? rawAlbum : null;
          final durationMs = item['duration'] as int?;

          if (filePath.isNotEmpty) {
            list.add(
              Song(
                id: filePath,
                title: title,
                artist: artist,
                albumName: albumName,
                hash: filePath,
                coverUrl: item['albumArtUri'] as String?,
                duration: durationMs != null
                    ? Duration(milliseconds: durationMs)
                    : null,
                source: SongSource.local,
              ),
            );
            _recordFolderDisplayName(filePath);
          }
        }
      }

      _rawSongs = list;
      _unavailableFolders = const [];
      _partialScan = false;
      _applyFolderFilter();
      _scanFailed = false;
      return true;
    } catch (e) {
      if (generation != _permissionGeneration) return false;
      _scanFailed = true;
      debugPrint('Error scanning local music: $e');
      return false;
    } finally {
      if (generation == _permissionGeneration) {
        _isScanning = false;
        notifyListeners();
      }
    }
  }

  Future<DesktopLocalScanResult?> _scanDesktopFolders() async {
    ++_scanSerial;
    final existingLoop = _desktopScanLoop;
    if (existingLoop != null) {
      // 扫描进行中收到新请求：递增序号让运行中的循环自动追平最新目录配置，
      // 不丢弃新请求也不允许旧扫描覆写最新状态。
      return existingLoop;
    }

    final loopCompleter = Completer<DesktopLocalScanResult?>();
    DesktopLocalScanResult? latest;
    _desktopScanLoop = loopCompleter.future;
    _isScanning = true;
    notifyListeners();

    try {
      var completedSerial = 0;
      while (completedSerial != _scanSerial) {
        final runSerial = _scanSerial;
        completedSerial = runSerial;
        final roots = List<String>.of(_customFolders);
        if (roots.isEmpty) {
          if (runSerial != _scanSerial) continue;
          latest = const DesktopLocalScanResult(songs: []);
          _folderSongs = const [];
          _unavailableFolders = const [];
          _partialScan = false;
          _scanFailed = false;
          _mergeDesktopSongs();
          notifyListeners();
          continue;
        }

        String? coverCacheDir = _coverCacheDirOverride;
        if (coverCacheDir == null && _desktopScannerOverride == null) {
          try {
            final temp = await getTemporaryDirectory();
            coverCacheDir =
                '${temp.path}${Platform.pathSeparator}ka_music_local_covers';
          } catch (_) {
            coverCacheDir = null;
          }
        }

        final DesktopLocalScanResult result;
        if (_desktopScannerOverride != null) {
          result = await _desktopScannerOverride(roots, coverCacheDir);
        } else {
          final isolateResult = await compute(
            _scanDesktopAudioIsolate,
            _DesktopScanRequest(roots: roots, coverCacheDir: coverCacheDir),
          );
          result = DesktopLocalScanResult(
            songs: [
              for (final rec in isolateResult.songs)
                Song(
                  id: rec.filePath,
                  title: rec.title,
                  artist: rec.artist,
                  albumName: rec.albumName,
                  hash: rec.filePath,
                  coverUrl: rec.coverUri,
                  duration: rec.durationMs != null
                      ? Duration(milliseconds: rec.durationMs!)
                      : null,
                  source: SongSource.local,
                ),
            ],
            unavailableFolders: isolateResult.unavailableFolders,
            hadErrors: isolateResult.hadErrors,
          );
        }

        // 扫描耗时期间目录配置若已再次变更，直接丢弃过期结果并用最新配置重扫。
        if (runSerial != _scanSerial) {
          continue;
        }

        latest = result;
        _folderSongs = result.songs;
        _unavailableFolders = List.unmodifiable(result.unavailableFolders);
        _partialScan = result.isPartial;
        _scanFailed = result.isPartial;
        _mergeDesktopSongs();
        if (!result.isPartial && coverCacheDir != null) {
          final cacheDir = coverCacheDir;
          final referencedUris = [
            for (final song in _folderSongs)
              if (song.coverUrl != null && song.coverUrl!.startsWith('file://'))
                song.coverUrl!,
          ];
          await Isolate.run(
            () => _pruneOrphanCoverCache(cacheDir, referencedUris),
          );
        }
        notifyListeners();
      }
      return latest;
    } catch (e) {
      latest = null;
      _scanFailed = true;
      _partialScan = true;
      debugPrint('Error scanning desktop local music: $e');
      return null;
    } finally {
      _isScanning = false;
      _desktopScanLoop = null;
      loopCompleter.complete(latest);
      notifyListeners();
    }
  }

  /// 记录文件父目录的原始大小写显示名（规范化路径作 key）。
  void _recordFolderDisplayName(String filePath) {
    final normalizedPath = filePath.trim().replaceAll('\\', '/');
    final index = normalizedPath.lastIndexOf('/');
    if (index <= 0) return;
    final rawParent = normalizedPath.substring(0, index);
    final normalized = FolderFilter.normalizeFolderPath(rawParent);
    if (normalized != null) {
      _folderDisplayNames.putIfAbsent(normalized, () => rawParent);
    }
  }

  /// 获取本地歌曲的专辑封面字节数据（带缓存，Android MediaStore 使用）。
  Future<Uint8List?> getAlbumArt(String albumId) async {
    if (!usesMediaStore || !_hasPermission) return null;
    final generation = _permissionGeneration;
    if (_albumArtCache.containsKey(albumId)) {
      return _albumArtCache[albumId];
    }
    try {
      final bytes = await _channel.invokeMethod<Uint8List>('getAlbumArt', {
        'albumId': int.tryParse(albumId),
      });
      if (generation != _permissionGeneration) return null;
      if (bytes != null) {
        _albumArtCache[albumId] = bytes;
      }
      return bytes;
    } catch (e) {
      debugPrint('Error getting album art: $e');
      return null;
    }
  }

  /// 获取本地歌曲的内嵌歌词。
  Future<String?> getEmbeddedLyrics(String filePath) async {
    try {
      return await compute(readEmbeddedLyricsMetadata, filePath);
    } catch (e) {
      debugPrint('Error getting embedded lyrics: $e');
      return null;
    }
  }
}

class _DesktopScanRequest {
  const _DesktopScanRequest({required this.roots, required this.coverCacheDir});

  final List<String> roots;
  final String? coverCacheDir;
}

class _DesktopScannedSong {
  const _DesktopScannedSong({
    required this.filePath,
    required this.title,
    required this.artist,
    this.albumName,
    this.durationMs,
    this.coverUri,
  });

  final String filePath;
  final String title;
  final String artist;
  final String? albumName;
  final int? durationMs;
  final String? coverUri;
}

class _DesktopIsolateScanResult {
  const _DesktopIsolateScanResult({
    required this.songs,
    required this.unavailableFolders,
    required this.hadErrors,
  });

  final List<_DesktopScannedSong> songs;
  final List<String> unavailableFolders;
  final bool hadErrors;
}

_DesktopIsolateScanResult _scanDesktopAudioIsolate(_DesktopScanRequest req) {
  final results = <_DesktopScannedSong>[];
  final unavailableFolders = <String>[];
  var hadErrors = false;
  final visitedDirectories = <String>{};
  Directory? coverDir;
  if (req.coverCacheDir != null && req.coverCacheDir!.isNotEmpty) {
    final dir = Directory(req.coverCacheDir!);
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      coverDir = dir;
    } catch (_) {
      coverDir = null;
    }
  }

  for (final rootPath in req.roots) {
    final rootDir = Directory(rootPath);
    if (!rootDir.existsSync()) {
      unavailableFolders.add(rootPath);
      continue;
    }

    // 显式目录栈遍历：单个子目录无权限时记录错误并继续扫描兄弟目录，不吞掉异常。
    final stack = <Directory>[rootDir];
    while (stack.isNotEmpty) {
      final currentDir = stack.removeLast();
      List<FileSystemEntity> entries;
      try {
        // 父目录别名和 Windows 目录联接可能指向同一个目录。
        // 仅按物理目录去重，曲目和排除规则沿用首次扫描的路径。
        final physical = currentDir.resolveSymbolicLinksSync();
        final key = (Platform.isWindows || Platform.isMacOS)
            ? physical.toLowerCase()
            : physical;
        if (visitedDirectories.contains(key)) continue;
        entries = currentDir.listSync(recursive: false, followLinks: false);
        visitedDirectories.add(key);
      } catch (_) {
        hadErrors = true;
        if (!unavailableFolders.contains(currentDir.path)) {
          unavailableFolders.add(currentDir.path);
        }
        continue;
      }

      for (final entity in entries) {
        final path = entity.path;
        final sep = path.lastIndexOf(RegExp(r'[/\\]'));
        final fileName = sep >= 0 ? path.substring(sep + 1) : path;
        if (fileName.startsWith('.')) continue;

        if (entity is Directory) {
          stack.add(entity);
          continue;
        }
        if (entity is! File) continue;

        final lower = path.toLowerCase();
        final dot = lower.lastIndexOf('.');
        if (dot < 0) continue;
        final ext = lower.substring(dot);
        if (!LocalMusicController._supportedExtensions.contains(ext)) continue;

        final filePath = entity.absolute.path;

        String title = _fallbackTitleFromFileName(fileName);
        String artist = '未知艺人';
        String? albumName;
        int? durationMs;
        String? coverUri;

        // 文件名中若为「歌手 - 歌名」格式，用作元数据缺失时的兜底。
        final dashIdx = title.indexOf(' - ');
        if (dashIdx > 0 && dashIdx + 3 < title.length) {
          artist = title.substring(0, dashIdx).trim();
          title = title.substring(dashIdx + 3).trim();
        }

        try {
          final meta = readMetadata(entity, getImage: coverDir != null);
          if (meta.title != null && meta.title!.trim().isNotEmpty) {
            title = meta.title!.trim();
          }
          if (meta.artist != null && meta.artist!.trim().isNotEmpty) {
            artist = meta.artist!.trim();
          }
          if (meta.album != null && meta.album!.trim().isNotEmpty) {
            albumName = meta.album!.trim();
          }
          if (meta.duration != null && meta.duration!.inMilliseconds > 0) {
            durationMs = meta.duration!.inMilliseconds;
          }
          if (coverDir != null && meta.pictures.isNotEmpty) {
            final picBytes = meta.pictures.first.bytes;
            if (picBytes.isNotEmpty) {
              coverUri = writeCachedCover(coverDir.path, picBytes);
            }
          }
        } catch (_) {
          // 某些音频文件缺少标准标签，保留文件名兜底信息即可。
        }

        results.add(
          _DesktopScannedSong(
            filePath: filePath,
            title: title,
            artist: artist,
            albumName: albumName,
            durationMs: durationMs,
            coverUri: coverUri,
          ),
        );
      }
    }
  }

  results.sort(
    (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
  );
  return _DesktopIsolateScanResult(
    songs: results,
    unavailableFolders: unavailableFolders,
    hadErrors: hadErrors,
  );
}

String _fallbackTitleFromFileName(String fileName) {
  final dot = fileName.lastIndexOf('.');
  return dot > 0 ? fileName.substring(0, dot) : fileName;
}

void _pruneOrphanCoverCache(String coverCacheDir, List<String> coverUris) {
  final dir = Directory(coverCacheDir);
  if (!dir.existsSync()) return;
  final referenced = <String>{};
  for (final uri in coverUris) {
    try {
      final path = File.fromUri(Uri.parse(uri)).path;
      final sep = path.lastIndexOf(Platform.pathSeparator);
      referenced.add(
        (sep >= 0 ? path.substring(sep + 1) : path).toLowerCase(),
      );
    } catch (_) {}
  }
  try {
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) continue;
      final path = entity.path;
      final sep = path.lastIndexOf(Platform.pathSeparator);
      final name = (sep >= 0 ? path.substring(sep + 1) : path).toLowerCase();
      if (!name.startsWith('cover_')) continue;
      if (name.contains('.tmp.') || !referenced.contains(name)) {
        try {
          entity.deleteSync();
        } catch (_) {}
      }
    }
  } catch (_) {}
}
