import 'package:shared_preferences/shared_preferences.dart';

class AppConfig {
  const AppConfig._();

  static const appName = 'KA Music';
  static const appVersion = '4.1.0';
  static const appVersionCode = '410';

  static const _defaultApiBaseUrl = 'https://music.api.hoilai.cn';
  // 网易云的路由和鉴权独立，不能沿用酷狗主站的服务器设置或会话。
  static final neteaseApi = Uri.parse('https://wyy.music.api.hoilai.cn');
  static const _customBaseUrlKey = 'settings.custom_api_base_url';

  static const apiBaseUrl = String.fromEnvironment(
    'KA_MUSIC_API_BASE_URL',
    defaultValue: _defaultApiBaseUrl,
  );

  static const debugLyrics = bool.fromEnvironment(
    'KA_MUSIC_DEBUG_LYRICS',
    defaultValue: true,
  );

  // ===== 缓存与下载配置 =====
  /// 数据缓存目录名 / 下载目录名 / 播放缓存目录名
  static const cacheDirName = 'ka_music_cache';
  static const downloadDirName = 'KA Music';
  static const playCacheDirName = 'ka_music_play_cache';

  /// 数据缓存 TTL（分级）
  static const homeCacheTtl = Duration(minutes: 30); // 首页推荐
  static const playlistDetailTtl = Duration(hours: 24); // 歌单/专辑详情
  static const libraryTtl = Duration(minutes: 30); // 个人歌单与收藏
  static const userProfileTtl = Duration(hours: 24); // 用户信息与会员资料

  /// 播放缓存大小上限（超过则按 LRU 清理），下载不设上限（用户主动管理）
  static const playCacheMaxBytes = 300 * 1024 * 1024; // 300MB（有损缓存池）

  /// 无损播放缓存独立预算（P2）。无损单曲 30~50MB，与有损共用 300MB
  /// 会把有损缓存挤空，因此单独给一池、独立淘汰。
  static const playLosslessCacheMaxBytes = 800 * 1024 * 1024; // 800MB

  /// 下载并发数
  static const maxConcurrentDownloads = 3;

  /// User-configured API base URL override. When non-null, takes precedence
  /// over the compile-time `apiBaseUrl`.
  static String? _customBaseUrl;

  /// The effective API base URL (custom if set, otherwise the default).
  static String get effectiveBaseUrl => _customBaseUrl ?? apiBaseUrl;

  /// Whether the user has set a custom API base URL.
  static bool get hasCustomBaseUrl => _customBaseUrl != null;

  /// The custom API base URL, or null if using the default.
  static String? get customBaseUrl => _customBaseUrl;

  /// The default (built-in) API base URL.
  static String get defaultApiBaseUrl => apiBaseUrl;

  /// 校验自定义 API 地址是否合法。留空合法（表示恢复默认）；非空必须是含主机的 http/https URL。
  static String? validateCustomBaseUrl(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    if (trimmed.contains(RegExp(r'\s'))) {
      return 'API 地址不能包含空格';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return '请输入以 http:// 或 https:// 开头的完整服务器地址';
    }
    if (uri.userInfo.isNotEmpty) {
      return 'API 地址不能包含用户名或密码';
    }
    return null;
  }

  static String _normalizeBaseUrl(String url) {
    var result = url.trim();
    while (result.endsWith('/') && result.length > 1) {
      result = result.substring(0, result.length - 1);
    }
    return result;
  }

  /// Load the custom API base URL from persistent storage.
  static Future<void> loadCustomBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_customBaseUrlKey);
    if (stored != null &&
        stored.trim().isNotEmpty &&
        validateCustomBaseUrl(stored) == null) {
      _customBaseUrl = _normalizeBaseUrl(stored);
    } else {
      _customBaseUrl = null;
    }
  }

  /// Save a custom API base URL. Pass `null` or empty to reset to default.
  static Future<void> saveCustomBaseUrl(String? url) async {
    final error = validateCustomBaseUrl(url);
    if (error != null) {
      throw FormatException(error);
    }
    final prefs = await SharedPreferences.getInstance();
    final trimmed = url?.trim();
    final normalized = (trimmed == null || trimmed.isEmpty)
        ? null
        : _normalizeBaseUrl(trimmed);
    if (normalized == null || normalized == _normalizeBaseUrl(apiBaseUrl)) {
      _customBaseUrl = null;
      await prefs.remove(_customBaseUrlKey);
    } else {
      _customBaseUrl = normalized;
      await prefs.setString(_customBaseUrlKey, normalized);
    }
  }

  static Uri apiUri(String path, [Map<String, Object?> query = const {}]) {
    final base = Uri.parse(effectiveBaseUrl);
    final cleanPath = path.startsWith('/') ? path.substring(1) : path;
    final normalizedBasePath = base.path.endsWith('/')
        ? base.path
        : '${base.path}/';

    return base.replace(
      path: '$normalizedBasePath$cleanPath',
      queryParameters: {
        for (final entry in query.entries)
          if (entry.value != null && entry.value.toString().isNotEmpty)
            entry.key: entry.value.toString(),
      },
    );
  }
}
