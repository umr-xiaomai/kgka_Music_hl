import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../config/app_config.dart';
import '../models/app_version.dart';
import 'music_api.dart';

class AppUpdateService {
  AppUpdateService(
    this._api, {
    http.Client? client,
    TargetPlatform? platform,
    String currentVersion = AppConfig.appVersion,
  }) : _client = client,
       _platform = platform ?? defaultTargetPlatform,
       _currentVersion = currentVersion;

  final MusicApi _api;
  final http.Client? _client;
  final TargetPlatform _platform;
  final String _currentVersion;

  static const _repository = 'umr-xiaomai/kgka_Music_hl';
  static const _extensions = {
    TargetPlatform.macOS: ['.dmg', '.zip'],
    TargetPlatform.windows: ['.zip', '.exe', '.msix'],
    TargetPlatform.linux: ['.tar.gz', '.appimage', '.deb'],
  };

  static bool get isSupportedPlatform => _supports(defaultTargetPlatform);

  static bool _supports(TargetPlatform platform) =>
      !kIsWeb &&
      (platform == TargetPlatform.android || _extensions.containsKey(platform));

  Future<AppVersionInfo?> checkForUpdate({bool manual = false}) async {
    if (!_supports(_platform)) return null;
    if (_platform != TargetPlatform.android) {
      try {
        return await _checkDesktopRelease();
      } catch (_) {
        // 手动检查需要区分检查失败和已是最新版本。
        if (manual) rethrow;
        return null;
      }
    }

    final latest = await _api.latestAppVersion(AppUpdatePlatform.android);
    if (!latest.isNewerThanCurrent) {
      return null;
    }
    return latest;
  }

  Future<AppVersionInfo?> _checkDesktopRelease() async {
    final client = _client ?? http.Client();
    final http.Response response;
    try {
      response = await client
          .get(
            Uri.https('api.github.com', '/repos/$_repository/releases/latest'),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'KA-Music/$_currentVersion',
            },
          )
          .timeout(const Duration(seconds: 10));
    } finally {
      if (_client == null) client.close();
    }
    if (response.statusCode != 200) {
      throw http.ClientException('GitHub HTTP ${response.statusCode}');
    }
    final release = jsonDecode(utf8.decode(response.bodyBytes));
    if (release is! Map<String, dynamic>) {
      throw const FormatException('Invalid GitHub release payload');
    }

    final rawDraft = release['draft'];
    if (rawDraft != null && rawDraft is! bool) {
      throw const FormatException('Invalid GitHub release draft flag');
    }
    final rawPrerelease = release['prerelease'];
    if (rawPrerelease != null && rawPrerelease is! bool) {
      throw const FormatException('Invalid GitHub release prerelease flag');
    }
    if ((rawDraft ?? false) || (rawPrerelease ?? false)) {
      return null;
    }

    final rawTag = release['tag_name'];
    if (rawTag is! String) {
      throw const FormatException('Invalid GitHub release tag_name');
    }
    final tag = rawTag.trim();
    if (!_isNewer(tag, _currentVersion)) return null;

    final rawAssets = release['assets'];
    if (rawAssets != null && rawAssets is! List) {
      throw const FormatException('Invalid GitHub release assets');
    }
    final url =
        _assetUrl(rawAssets ?? const []) ?? _releaseUrl(release['html_url']);
    if (url == null) {
      throw const FormatException('Invalid GitHub release download URL');
    }

    final rawName = release['name'];
    if (rawName != null && rawName is! String) {
      throw const FormatException('Invalid GitHub release name');
    }
    final rawBody = release['body'];
    if (rawBody != null && rawBody is! String) {
      throw const FormatException('Invalid GitHub release body');
    }

    final name = rawName?.trim() ?? '';
    return AppVersionInfo(
      platform: _platform.name.toLowerCase(),
      versionName: name.isEmpty ? tag : name,
      // 只用于填充共享模型，桌面端的版本顺序已按三段数字判断。
      versionCode: normalizedVersionCode(tag),
      updateContent: rawBody ?? '',
      downloadUrl: url,
      forceUpdate: false,
    );
  }

  static final _version = RegExp(
    r'^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$',
    caseSensitive: false,
  );

  static bool _isNewer(String tag, String current) {
    final latest = _version.firstMatch(tag);
    final installed = _version.firstMatch(current);
    if (latest == null || installed == null) throw const FormatException();
    for (var i = 1; i <= 3; i++) {
      final a = int.parse(latest[i]!);
      final b = int.parse(installed[i]!);
      if (a != b) return a > b;
    }
    return false;
  }

  // ZIP 和 tar.gz 也可能属于其他平台或源码，必须核对文件名。
  bool _matchesArchive(String filename) {
    final parts = filename.split(RegExp(r'[^a-z0-9]+'));
    return switch (_platform) {
      TargetPlatform.macOS => parts.any(
        const {'mac', 'macos', 'osx', 'darwin'}.contains,
      ),
      TargetPlatform.windows => parts.any(
        const {'win', 'windows', 'win32', 'win64'}.contains,
      ),
      TargetPlatform.linux => parts.contains('linux'),
      _ => false,
    };
  }

  String? _assetUrl(List<dynamic> assets) {
    for (final extension in _extensions[_platform]!) {
      for (final asset in assets.whereType<Map<String, dynamic>>()) {
        final name = asset['name'];
        if (name is! String) continue;
        final filename = name.toLowerCase();
        if (!filename.endsWith(extension)) continue;
        if ((extension == '.zip' || extension == '.tar.gz') &&
            !_matchesArchive(filename)) {
          continue;
        }
        final url = _releaseUrl(asset['browser_download_url']);
        if (url != null) return url;
      }
    }
    return null;
  }

  static String? _extractRawAuthority(String url) {
    final schemeEnd = url.indexOf('://');
    if (schemeEnd < 0) return null;
    final rest = url.substring(schemeEnd + 3);
    final authorityEnd = rest.indexOf(RegExp(r'[/?#]'));
    return authorityEnd < 0 ? rest : rest.substring(0, authorityEnd);
  }

  static String _extractRawPath(String url) {
    final schemeEnd = url.indexOf('://');
    if (schemeEnd < 0) return '';
    final rest = url.substring(schemeEnd + 3);
    final pathStart = rest.indexOf('/');
    if (pathStart < 0) return '';
    final pathAndMore = rest.substring(pathStart);
    final pathEnd = pathAndMore.indexOf(RegExp(r'[?#]'));
    return pathEnd < 0 ? pathAndMore : pathAndMore.substring(0, pathEnd);
  }

  static bool _hasRawUserInfo(String url) {
    final authority = _extractRawAuthority(url);
    return authority != null && authority.contains('@');
  }

  static bool _hasRawPort(String url) {
    final authority = _extractRawAuthority(url);
    return authority != null && authority.contains(':');
  }

  static bool _hasDotSegmentsInPath(String path) {
    if (path.contains('\\')) return true;
    final rawSegments = path.split('/');
    if (rawSegments.contains('.') || rawSegments.contains('..')) {
      return true;
    }
    final String decodedPath;
    try {
      decodedPath = Uri.decodeComponent(path);
    } on ArgumentError {
      return true;
    }
    if (decodedPath.contains('\\')) return true;
    final decodedSegments = decodedPath.split('/');
    return decodedSegments.contains('.') || decodedSegments.contains('..');
  }

  static bool _hasDotPathSegments(String rawUrl, Uri uri) {
    final rawPath = _extractRawPath(rawUrl);
    if (_hasDotSegmentsInPath(rawPath)) return true;
    if (uri.pathSegments.any(
      (segment) =>
          segment == '.' ||
          segment == '..' ||
          segment.contains('/') ||
          segment.contains('\\'),
    )) {
      return true;
    }
    return _hasDotSegmentsInPath(uri.path);
  }

  static String? _releaseUrl(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty || _hasRawUserInfo(trimmed) || _hasRawPort(trimmed)) {
      return null;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        _hasDotPathSegments(trimmed, uri)) {
      return null;
    }
    final String decodedPath;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
    } on ArgumentError {
      return null;
    }
    final normalized = uri.normalizePath();
    if (!decodedPath.startsWith('/$_repository/releases/') ||
        !normalized.path.startsWith('/$_repository/releases/') ||
        decodedPath.toLowerCase().endsWith('.sha256') ||
        normalized.path.toLowerCase().endsWith('.sha256')) {
      return null;
    }
    return normalized.toString();
  }

  Uri? _resolveSafeDownloadUri(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty || _hasRawUserInfo(trimmed)) return null;
    if (_platform != TargetPlatform.android) {
      final releaseUrl = _releaseUrl(trimmed);
      if (releaseUrl == null) return null;
      return Uri.tryParse(releaseUrl);
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        _hasDotPathSegments(trimmed, uri)) {
      return null;
    }
    return uri.normalizePath();
  }

  Future<void> downloadAndInstall(AppVersionInfo version) async {
    if (!version.hasDownloadUrl) {
      throw StateError('更新包下载地址为空');
    }

    final uri = _resolveSafeDownloadUri(version.downloadUrl);
    if (uri == null) {
      throw StateError('更新包下载地址无效');
    }

    final success = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!success) {
      throw StateError('无法在浏览器中打开下载链接');
    }
  }
}
