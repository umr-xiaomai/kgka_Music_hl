import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show AppExitResponse, PointerDeviceKind;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:audio_service/audio_service.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'config/app_config.dart';
import 'models/music_models.dart';
import 'controllers/auth_controller.dart';
import 'controllers/download_controller.dart';
import 'controllers/player_controller.dart';
import 'controllers/local_music_controller.dart';
import 'controllers/theme_controller.dart';
import 'controllers/tray_controller.dart';
import 'core/api_client.dart';
import 'services/cache_service.dart';
import 'services/caption_service.dart';
import 'services/app_events.dart';
import 'services/deep_link_service.dart';
import 'services/device_info_service.dart';
import 'services/log_service.dart';
import 'services/local_playback_path.dart';
import 'services/macos_system_service.dart';
import 'services/search_ui_settings.dart';
import 'services/download_service.dart';
import 'services/music_audio_handler.dart';
import 'services/music_api.dart';
import 'services/widget_sync_service.dart';
import 'services/tray_service.dart';
import 'services/window_service.dart';
import 'ui/adaptive_layout.dart';
import 'ui/app_theme.dart';
import 'ui/pages/app_shell.dart';
import 'ui/pages/login_page.dart';
import 'ui/widgets/macos_window_drag_area.dart';
import 'ui/widgets/state_selector.dart';
import 'ui/widgets/toast.dart';
import 'ui/widgets/window_caption_bar.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 只在 Linux 注册 libmpv，Windows 沿用 just_audio_windows。
  if (!kIsWeb && Platform.isLinux) {
    JustAudioMediaKit.ensureInitialized(windows: false);
  }
  await AppConfig.loadCustomBaseUrl();

  final client = ApiClient();
  final api = MusicApi(client);
  final themeController = ThemeController();

  // 独立启动项并发初始化，缩短首帧前总等待时长：
  // 1) 日志目录与文件初始化；2) 系统音频服务初始化；
  // 3) 车机检测完成后读取主题配置；4) 搜索界面偏好预加载。
  final logInit = LogService.instance.init();
  final audioHandlerFuture = AudioService.init(
    builder: MusicAudioHandler.new,
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'kgka_music_hl.playback',
      androidNotificationChannelName: 'KA Music 播放控制',
      androidStopForegroundOnPause: false,
    ),
  );
  final themeInit = themeController
      .detectAutomotive(const DeviceInfoService())
      .then((_) => themeController.load());
  final searchUiInit = SearchUiSettings.instance.init();

  await Future.wait<void>([logInit, themeInit, searchUiInit]);
  final audioHandler = await audioHandlerFuture;
  // 「透明窗口顶栏」开关同样要在首帧前定下来：原生窗口在首帧之后才显示
  // （runner 的 SetNextFrameCallback），此时读到的值决定这一趟运行到底用
  // 原生标题栏还是透明顶栏，不存在「先显示再下沉」的闪烁窗口。
  final captionBarEnabled = await CaptionService.isEnabled();
  // 在首帧前把开关同步给原生侧：窗口显示的那一刻起，标题栏形态就已经定了。
  // 关闭时原生侧什么都不做，窗口就是系统原生标题栏。
  await CaptionService.applyNativeEnabled(captionBarEnabled);

  runApp(
    KaMusicApp(
      client: client,
      api: api,
      audioHandler: audioHandler,
      themeController: themeController,
      captionBarEnabled: captionBarEnabled,
    ),
  );
}

class KaMusicApp extends StatefulWidget {
  const KaMusicApp({
    super.key,
    required this.client,
    required this.api,
    required this.audioHandler,
    required this.themeController,
    this.captionBarEnabled = false,
  });

  final ApiClient client;
  final MusicApi api;
  final MusicAudioHandler audioHandler;
  final ThemeController themeController;

  /// 本次运行是否启用「透明窗口顶栏」。
  ///
  /// 在 `main()` 里读完设置才传给 widget：原生侧在窗口创建时不会自动下沉，
  /// 必须由 Dart 明确下发；而这个决定必须在首帧之前做完。
  final bool captionBarEnabled;

  @override
  State<KaMusicApp> createState() => _KaMusicAppState();
}

class _KaMusicAppState extends State<KaMusicApp> with WidgetsBindingObserver {
  late final ApiClient _client;
  late final MusicApi _api;
  late final CacheService _cacheService;
  late final DownloadService _downloadService;
  late final DownloadController _downloads;
  late final AuthController _auth;
  late final PlayerController _player;
  late final ThemeController _theme;
  Color? _cachedThemeSeed;
  bool? _cachedThemeTransparent;
  ThemeData? _cachedLightTheme;
  ThemeData? _cachedDarkTheme;
  late final WidgetSyncService _widgetSync;
  late final LocalMusicController _localMusic;
  late final Future<void> _playbackRestored;

  /// 透明顶栏：几何与按钮动作。
  ///
  /// 只在 Windows 上生效。`_captionMetrics == null` 表示原生模块不可用
  /// （非 Windows，或原生侧没装好），此时整个机制退化为「什么都不做」，
  /// 应用与改动前完全一致。
  final CaptionService _caption = CaptionService();
  CaptionMetrics? _captionMetrics;

  /// 系统托盘控制器。只在 Windows 上创建；其它平台保持 null，
  /// 调用处统一用 `_tray?.` 处理，不需要到处写平台判断。
  TrayController? _tray;

  final WindowService _window = WindowService();

  /// 本次启动**实际生效**的「关闭窗口时隐藏到托盘」策略。
  ///
  /// 不直接读设置：设置可能随时被修改，而托盘图标只在启动时安装一次。
  /// 只有图标确实可用（安装成功、且之后没有被系统清掉）时才允许隐藏，
  /// 否则窗口一隐藏就没有任何入口能恢复。关闭回调与 didRequestAppExit
  /// 都必须沿用这里缓存的值，而不是重新读设置。
  bool _hideOnClose = false;

  /// 本次运行中托盘已被判定不可用：初始化后段不得再开启隐藏策略。
  bool _trayUnavailable = false;

  /// 退出流程的防重入标记（见 [_ensureShutdown]）。
  bool _quitting = false;

  /// 同一趟退出收尾的共享 Future：窗口关闭、托盘「退出」与 didRequestAppExit
  /// 并发触发时只落盘/释放一次，后来的调用方等待同一 Future 再销毁窗口。
  Future<void>? _shutdownFuture;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _client = widget.client;
    _api = widget.api;
    _cacheService = CacheService();
    _downloadService = DownloadService();
    _downloads = DownloadController(_downloadService, _api);
    _auth = AuthController(_api, _cacheService);
    _localMusic = LocalMusicController(
      downloads: !kIsWeb && Platform.isMacOS ? _downloads : null,
    );
    _player = PlayerController(_api, widget.audioHandler)
      ..downloadController = kIsWeb ? null : _downloads
      ..cacheService = _cacheService
      ..localMusic = _localMusic
      ..onUnavailableQueueFile = Toast.error;
    _theme = widget.themeController;
    _wireSystemMediaFavorite();
    _auth.restore();
    if (!kIsWeb) _downloads.initialize();
    // 先清理上次的播放别名缓存，再恢复播放：clearCache 会整目录删除别名，
    // 若与恢复播放并发，可能把恢复过程中刚建好的别名删掉导致首次播放失败。
    // 别名只是符号链接/副本，删掉不影响源文件。
    _playbackRestored = LocalPlaybackPath.clearCache().whenComplete(() async {
      if (mounted) await _restorePlaybackState();
    });
    DeepLinkService.initialize(
      player: _player,
      api: _api,
      auth: _auth,
      playbackRestored: _playbackRestored,
      onOpenPlayer: AppEvents.requestOpenPlayer,
      onOpenSearch: (keyword) {
        if (MacosSystemService.isMacOS) {
          unawaited(MacosSystemService.showMainWindow());
        }
        AppEvents.requestSearch(keyword);
      },
    );
    _widgetSync = WidgetSyncService(player: _player, auth: _auth);
    _widgetSync.start();
    // macOS 主菜单与状态栏播控挂在根应用生命周期，登出后仍可控制后台播放，
    // 导航指令统一走带登录与恢复守卫的 AppEvents。
    MacosSystemService.setMenuCommandHandler(_handleMacosMenuCommand);
    _initializeDesktopIntegration();
    _loadCaptionMetrics();
  }

  void _handleMacosMenuCommand(String command) {
    if (!mounted) return;
    switch (command) {
      case 'openPreferences':
        unawaited(MacosSystemService.showMainWindow());
        if (!_auth.isRestoring && _auth.isLoggedIn) {
          AppEvents.requestOpenSettings();
        }
      case 'openSearch':
        unawaited(MacosSystemService.showMainWindow());
        if (!_auth.isRestoring && _auth.isLoggedIn) {
          AppEvents.requestSearch('');
        }
      case 'togglePlay':
        unawaited(_player.togglePlay());
      case 'previous':
        unawaited(_player.previous());
      case 'next':
        unawaited(_player.next());
      case 'volumeUp':
        unawaited(_player.adjustVolume(0.05));
      case 'volumeDown':
        unawaited(_player.adjustVolume(-0.05));
      case 'toggleMute':
        unawaited(_player.toggleMute());
      case 'toggleLyrics':
        unawaited(
          _player.setDesktopLyricsEnabled(!_player.desktopLyricsEnabled),
        );
    }
  }

  /// 读取透明顶栏的几何。
  ///
  /// 「透明窗口顶栏」是设置项，默认关闭：关闭时不下沉、不读几何、不画按钮，
  /// 窗口保持系统原生标题栏，与改动前完全一致。
  ///
  /// 开关在 `main()` 里已经读好并同步给原生侧，这里只复用它，不再重复读盘
  /// （避免首帧被一次异步读首选项拖慢）。
  ///
  /// 读取失败时同样保持 `null`：不预留空间、不画按钮，界面与改动前一致。
  /// 宁可少一条顶栏，也不要在一个算错的高度上留缝或压住内容。
  Future<void> _loadCaptionMetrics() async {
    if (!CaptionService.isSupported) return;
    if (!widget.captionBarEnabled) return;

    // 先注册事件推送，再读几何：反过来的话，第一次最大化状态变化
    // 可能在 handler 就绪前就发生了。
    await _caption.initialize();
    if (!mounted) return;
    // 跨显示器拖动或改系统缩放后，原生按新 DPI 重算高度与按钮宽度并推过来。
    // 不接的话 Dart 仍按旧度量布局，顶栏会留空隙或压住内容。
    _caption.onMetricsChanged = (metrics) {
      if (!mounted) return;
      if (metrics == _captionMetrics) return;
      setState(() => _captionMetrics = metrics);
    };
    final metrics = await _caption.getMetrics();
    if (!mounted || metrics == null) return;
    setState(() => _captionMetrics = metrics);
  }

  /// 初始化 Windows 窗口控制与托盘。
  ///
  /// 失败不影响应用启动：托盘只是额外入口，主界面必须照常可用。
  Future<void> _initializeDesktopIntegration() async {
    if (!WindowService.isSupported) return;

    // 关闭按钮的处理必须由原生侧转发过来，原因见 windows/runner/tray.h：
    // 引擎的「最后一个窗口」判定被 just_audio_windows 的 MediaPlayer
    // 额外创建的顶层 SMTC 窗口破坏，didRequestAppExit 永远不会被调用。
    await _window.initialize();
    if (!mounted) return;
    _window.onCloseRequested = _handleCloseRequested;
    // 托盘图标挂上之前一律不隐藏：安装可能失败（原生模块缺失、资源管理器
    // 尚未就绪等），此时窗口一旦隐藏就没有任何入口能恢复。先下发保守策略，
    // 等图标确实可用后再按设置打开隐藏。
    _hideOnClose = false;
    await _window.setClosePolicy(hideOnClose: false);
    if (!mounted) return;

    // 托盘总开关关闭时完全不挂图标：既不建菜单，也不占通知区域。
    // 关掉总开关的人要的就是「没有托盘」，这时候还留一个图标是最糟的体验。
    final trayEnabled = await TrayService.isTrayEnabled();
    if (!mounted || !trayEnabled) return;

    final tray = TrayController(
      player: _player,
      auth: _auth,
      tray: TrayService(),
      window: _window,
      onQuit: _quitApplication,
      onUnavailable: _handleTrayUnavailable,
    );
    _tray = tray;
    final ready = await tray.initialize();
    if (!mounted || _quitting) {
      // 初始化期间页面已卸载（或已开始退出）：刚建好的控制器要立即释放，
      // 不能挂在已销毁的 State 上（它的定时器与监听会访问已释放的控制器），
      // 也不能在退出收尾之后才挂上托盘图标。
      if (identical(_tray, tray)) _tray = null;
      await tray.dispose();
      return;
    }
    if (!ready) {
      // 安装失败：托盘不可用，回退到「窗口可见 + 关闭即正常退出」。
      // 控制器若已订阅了播放器事件也要一并释放。
      _tray = null;
      await tray.dispose();
      _hideOnClose = false;
      await _window.setClosePolicy(hideOnClose: false);
      return;
    }
    // 图标确实挂上了，才允许按设置隐藏。本次启动生效的策略在这里定下来，
    // 关闭回调与 didRequestAppExit 都只读这个字段。
    final hideOnClose = await WindowService.isCloseToTrayEnabled();
    if (!mounted || _quitting || _trayUnavailable) {
      if (identical(_tray, tray)) _tray = null;
      await tray.dispose();
      return;
    }
    _hideOnClose = hideOnClose;
    await _window.setClosePolicy(hideOnClose: hideOnClose);
  }

  /// 托盘在运行中不可用（例如资源管理器重启后重建图标失败）。
  ///
  /// 此时若窗口处于隐藏状态，用户将没有任何入口恢复。回退到可见窗口与
  /// 正常退出：撤掉隐藏策略，并在窗口不可见时把它显示出来。
  Future<void> _handleTrayUnavailable() async {
    if (!mounted) return;
    _trayUnavailable = true;
    _hideOnClose = false;
    await _window.setClosePolicy(hideOnClose: false);
    if (!await _window.isVisible()) {
      await _window.show();
    }
  }

  /// 原生侧的关闭按钮回调。
  ///
  /// 只沿用本次启动实际生效的策略（[_hideOnClose]），不再重新读设置：
  /// 设置页的改动要重启才生效，且托盘不可用时绝不能按设置去隐藏窗口。
  Future<void> _handleCloseRequested() async {
    // 已在退出：迟到的关窗请求不能再把窗口藏起来或再走一遍收尾。
    if (_quitting) return;
    final hideOnClose = _hideOnClose;
    debugPrint('[KA Music][window] close requested, hideOnClose=$hideOnClose');
    if (hideOnClose) {
      await _window.hide();
      return;
    }

    await _ensureShutdown();
    await _window.close();
  }

  /// 把收藏能力接入系统媒体通知（锁屏/状态栏下拉的播放器）。
  ///
  /// audio_service 0.18 的 MediaControl.custom 会在 Android 13+ 的系统
  /// 媒体控制中渲染自定义按钮（占用自定义动作槽位）；点击经插件转发到
  /// [MusicAudioHandler.customAction]，最终执行 [_toggleFavoriteFromControls]。
  void _wireSystemMediaFavorite() {
    widget.audioHandler.attachFavoriteControl(
      isFavorite: _auth.isLiked,
      onToggle: _toggleFavoriteFromControls,
    );
    // 收藏状态、登录态、歌单加载、切歌都会改变按钮图标/可用性。
    _auth.addListener(_refreshSystemMediaControls);
    _player.addListener(_refreshSystemMediaControls);
  }

  /// 收藏状态等外部变化后刷新系统媒体通知。
  void _refreshSystemMediaControls() {
    if (!mounted) return;
    widget.audioHandler.refreshMediaControls();
  }

  /// 系统媒体通知收藏按钮的点击处理：与界面内 FavoriteAction 同一守卫逻辑，
  /// 走酷狗「我喜欢」歌单接口，失败回滚由 AuthController 内部处理。
  Future<void> _toggleFavoriteFromControls(Song song) async {
    if (song.source != SongSource.kugou) {
      Toast.info('该音源暂不支持收藏');
      return;
    }
    if (!_auth.isLoggedIn) {
      Toast.info('请先登录后再收藏');
      return;
    }
    if (_auth.likedPlaylist == null) {
      Toast.info('收藏列表加载中，请稍后重试');
      return;
    }
    try {
      await _auth.toggleLike(song);
    } on PlaylistWriteUnconfirmed catch (error) {
      Toast.info(error.message);
    } catch (_) {
      Toast.error('操作失败，请稍后重试');
    }
  }

  /// 恢复上次的播放队列和进度。
  Future<void> _restorePlaybackState() async {
    // 如果用户在本地状态读取完成前已经主动点歌，恢复流程会取消，
    // 避免已保存的旧队列覆盖用户刚刚选择的歌曲。
    if (!await _player.restoreQueueState()) return;
    final restoredSong = _player.currentSong;
    // 开机自启播放（推荐歌单）开启时，不预加载上次的歌曲：首页的自动播放逻辑
    // 会用每日推荐歌单接管，避免恢复队列与自动播放竞争覆盖同一播放源。
    if (await PlayerController.isAutoPlayOnStartup()) {
      return;
    }
    // “恢复上次播放列表”开启时：恢复上次队列/进度并自动播放（与推荐歌单互斥，
    // 不会走到上述分支）。本地无记录则尝试服务端「继续播放」。
    if (await PlayerController.isResumeLastPlaylistOnStartup()) {
      if (restoredSong != null) {
        if (!identical(_player.currentSong, restoredSong) ||
            !_player.canStartAutomatically) {
          return;
        }
        unawaited(
          _player.prepareRestoredSong(
            autoPlay: true,
            expectedSong: restoredSong,
          ),
        );
        return;
      }
      // 本地恢复期间用户已主动点歌，不再用服务端记录覆盖。
      if (_player.currentSong != null) return;
      // 服务端「继续播放」需要本地凭据先注入 MusicApi，避免冷启动竞态导致未鉴权失败。
      await _auth.localCredentialsRestored;
      if (!mounted || !_auth.isLoggedIn || _player.currentSong != null) return;
      try {
        final latest = await _api.latestListenSongs();
        if (!_player.canStartAutomatically ||
            _player.currentSong != null ||
            latest.songs.isEmpty) {
          return;
        }
        _player.restoreFromServerQueue(latest.songs);
        final serverRestoredSong = _player.currentSong;
        if (serverRestoredSong != null) {
          unawaited(
            _player.prepareRestoredSong(
              autoPlay: true,
              expectedSong: serverRestoredSong,
            ),
          );
        }
      } catch (_) {
        // 服务端恢复失败静默忽略，保持空状态。
      }
      return;
    }
    if (restoredSong != null) {
      if (!identical(_player.currentSong, restoredSong) ||
          _player.playAttemptSerial != 0) {
        return;
      }
      unawaited(_player.prepareRestoredSong(expectedSong: restoredSong));
      return;
    }
    // 读取开关期间用户已主动点歌，不能把这首新歌当成旧记录预加载。
    if (_player.currentSong != null) return;
    // 本地无播放记录时，等本地凭据注入后再尝试用服务端「继续播放」信息恢复。
    await _auth.localCredentialsRestored;
    if (!mounted || !_auth.isLoggedIn || _player.currentSong != null) return;
    try {
      final latest = await _api.latestListenSongs();
      if (!_player.canStartAutomatically ||
          _player.currentSong != null ||
          latest.songs.isEmpty) {
        return;
      }
      _player.restoreFromServerQueue(latest.songs);
      final serverRestoredSong = _player.currentSong;
      if (serverRestoredSong != null) {
        unawaited(
          _player.prepareRestoredSong(expectedSong: serverRestoredSong),
        );
      }
    } catch (_) {
      // 服务端恢复失败静默忽略，保持空状态。
    }
  }

  @override
  void dispose() {
    // 先摘托盘、注销静态通道上的 handler，再释放播放器与控制器：
    // 否则卸载后菜单防抖定时器、onCloseRequested 闭包或通道回调仍会访问
    // 已经销毁的 _player / _auth。
    final tray = _tray;
    _tray = null;
    if (tray != null) unawaited(tray.dispose());
    _caption.dispose();
    _window.dispose();
    MacosSystemService.setMenuCommandHandler(null);
    WidgetsBinding.instance.removeObserver(this);
    _auth.removeListener(_refreshSystemMediaControls);
    _player.removeListener(_refreshSystemMediaControls);
    widget.audioHandler.detachFavoriteControl();
    _auth.dispose();
    // 退出前保存播放状态
    _player.persistCurrentStateSync();
    _player.dispose();
    _localMusic.dispose();
    _downloads.dispose();
    _downloadService.dispose();
    _widgetSync.dispose();
    _client.close();
    super.dispose();
  }

  bool? _lastManageStorageGranted;

  Future<void> _refreshAudioAccess() async {
    final audioChanged = await _localMusic.refreshPermission();
    var storageChanged = false;
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final granted = await Permission.manageExternalStorage.isGranted;
        if (_lastManageStorageGranted != null &&
            _lastManageStorageGranted != granted) {
          storageChanged = true;
        }
        _lastManageStorageGranted = granted;
      } catch (_) {}
    }
    if ((audioChanged || storageChanged) && mounted) {
      await _downloads.rescanDownloads();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    switch (state) {
      case AppLifecycleState.resumed:
        _player.setAppForeground(true);
        unawaited(_refreshAudioAccess());
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        _player.setAppForeground(false);
    }
  }

  @override
  void didChangeMetrics() {
    // 视图尺寸 / DPR 变化时兜底重算一次顶栏几何，不完全依赖原生
    // WM_DPICHANGED 推送（原生推送在 Win32Window 调整窗口矩形之前到达，
    // 视图随后若还有尺寸调整，这里能把最终状态对齐）。内容未变时 setState
    // 被跳过，不会形成布局回路。
    if (!mounted || !widget.captionBarEnabled || _captionMetrics == null) {
      return;
    }
    unawaited(_refreshCaptionMetrics());
  }

  Future<void> _refreshCaptionMetrics() async {
    final metrics = await _caption.getMetrics();
    if (!mounted || metrics == null || metrics == _captionMetrics) return;
    setState(() => _captionMetrics = metrics);
  }

  void _ensureThemes() {
    final seed = _theme.seedColor;
    final transparent = _theme.backgroundEnabled;
    if (_cachedLightTheme != null &&
        _cachedDarkTheme != null &&
        _cachedThemeSeed == seed &&
        _cachedThemeTransparent == transparent) {
      return;
    }
    _cachedThemeSeed = seed;
    _cachedThemeTransparent = transparent;
    _cachedLightTheme = AppTheme.light(
      seedColor: seed,
      transparentBackground: transparent,
    );
    _cachedDarkTheme = AppTheme.dark(
      seedColor: seed,
      transparentBackground: transparent,
    );
  }

  /// 用户点了窗口的关闭按钮。
  ///
  /// 注意：Windows 上这个回调**不会**被调用 —— 引擎只在「进程内最后一个
  /// 顶层窗口」关闭时才发退出询问，而 just_audio_windows 的 MediaPlayer
  /// 会额外创建一个顶层 SMTC 窗口，使该判定永远为假。实际关闭处理见
  /// [_handleCloseRequested]（由原生侧的 onCloseRequested 转发）。
  ///
  /// 保留这个覆写是为了兜住引擎确实发起询问的场景（例如将来修好了窗口
  /// 计数，或加载音源之前就关窗），行为与 [_handleCloseRequested] 一致。
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (!WindowService.isSupported) {
      return AppExitResponse.exit;
    }

    if (!_quitting && _hideOnClose) {
      await _window.hide();
      return AppExitResponse.cancel;
    }

    // 这条路径由引擎发起，窗口随后会被引擎自己销毁，所以不能调用
    // _window.close()（那会二次销毁）。与关闭按钮、托盘退出共用同一份
    // 收尾 Future：若另一入口的收尾已在进行，等它完成再返回 exit，避免
    // 引擎提前销毁窗口打断落盘。播放器已释放后引擎的 MediaPlayer.Close
    // 不会再阻塞消息循环。
    await _ensureShutdown();
    return AppExitResponse.exit;
  }

  /// 真正退出应用（托盘的「退出」）。
  ///
  /// 与关闭按钮的区别：这里必须无条件退出，且不能被 didRequestAppExit 的
  /// 设置再拦一次。因此先落盘、摘托盘，再销毁窗口让消息循环结束。
  ///
  /// 为什么不用 `exitApplication(AppExitType.required)`：实测从托盘回调里
  /// 调用它会让进程以 0xC000041D（flutter_windows.dll 内的回调致命异常）
  /// 崩掉。走「销毁窗口 → WM_DESTROY → PostQuitMessage」这条标准路径，
  /// 退出码是干净的 0。
  void _quitApplication() {
    unawaited(_performQuit());
  }

  Future<void> _performQuit() async {
    // 防重入：连点两次「退出」不应走两遍销毁流程。
    if (_quitting) return;
    await _ensureShutdown();
    await _window.close();
  }

  /// 退出时的统一收尾（幂等）：落盘 → 摘托盘 → 释放播放器 → 刷日志。
  ///
  /// 顺序都是有原因的，改之前先看清楚：
  ///
  /// 1. **先落盘**（限 2 秒）。这是「重开软件能接着播」的保证；dispose 里的
  ///    保存是 fire-and-forget，进程随后结束就会丢。超时兜底确保磁盘异常时
  ///    进程仍能退出（窗口路径原生侧另有 6 秒强拆兜底）。
  /// 2. **摘托盘**（限 0.5 秒）。释放播放器期间菜单可能因状态变化重刷，先摘掉图标与
  ///    监听避免退出途中还触发播放/收藏动作。
  /// 3. **再释放播放器，且必须在窗口还活着的时候**（限 2 秒）。
  ///    just_audio_windows 的 MediaPlayer 属于 Flutter 平台线程，它自建的
  ///    SMTC 窗口也在同一线程；窗口一销毁消息泵就停了，而 MediaPlayer.Close()
  ///    内部走 CoWaitForMultipleHandles 等一条窗口消息 —— 那条消息永远不会
  ///    来，进程要卡到系统强制回收才退出。窗口还在时 Close() 能立刻完成；
  ///    若仍卡死则由超时放行，不让用户关不掉窗口。
  /// 4. **刷出缓冲日志**（限 0.5 秒），随后由调用方决定是否主动销毁窗口。
  ///
  /// 各步超时之和为 5 秒（2 + 0.5 + 2 + 0.5），必须小于原生兜底 6 秒
  /// （WindowHost::kQuitFallbackDelayMs），避免 Dart 还没走完就被原生强拆。
  Future<void> _ensureShutdown() {
    _quitting = true;
    return _shutdownFuture ??= _runShutdownSteps();
  }

  Future<void> _runShutdownSteps() async {
    try {
      await _player.persistCurrentStateAndWait().timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          debugPrint('[KA Music][window] persist before exit timed out (2s)');
        },
      );
    } catch (error) {
      debugPrint('[KA Music][window] persist before exit failed: $error');
    }

    final tray = _tray;
    _tray = null;
    if (tray != null) {
      try {
        await tray.dispose().timeout(const Duration(milliseconds: 500));
      } catch (_) {
        // 原生侧 OnDestroy 还会兜底 Shutdown/Remove 一次。
      }
    }

    await _disposeAudioPlayerWithTimeout();
    await _flushLogsBeforeExit();
  }

  /// 释放底层播放器并限时等待（2 秒）。
  ///
  /// 托盘菜单点「退出」走 _runShutdownSteps，没有 WindowHost 的 6 秒原生兜底
  /// 定时器；didRequestAppExit 同样没有。若 MediaPlayer.dispose 阻塞，不能
  /// 因为 _quitting 已置位而永远走不到销毁窗口。超时后继续退出流程，
  /// 剩余底层资源由随后的窗口销毁与进程退出回收。
  Future<void> _disposeAudioPlayerWithTimeout() async {
    try {
      await _player.audioPlayer.dispose().timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          debugPrint('[KA Music][window] audioPlayer.dispose timed out (2s)');
        },
      );
    } catch (error) {
      debugPrint('[KA Music][window] player dispose failed: $error');
    }
  }

  /// 退出前把缓冲里的日志刷到磁盘。
  ///
  /// 日志写入有 1 秒防抖，不刷的话最后几行（包括「close requested」和播放器
  /// 释放的记录）到不了磁盘。最多等 500ms，保证各步超时之和仍小于原生 6 秒兜底；
  /// 刷失败或超时不拦退出。
  Future<void> _flushLogsBeforeExit() async {
    try {
      await LogService.instance.flush().timeout(
        const Duration(milliseconds: 500),
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    _theme.applyOrientations(AdaptiveLayout.isTablet(context));
    final desktop = AdaptiveLayout.isDesktop;
    return AnimatedBuilder(
      animation: _theme,
      builder: (context, _) {
        _ensureThemes();
        return MaterialApp(
          title: AppConfig.appName,
          debugShowCheckedModeBanner: false,
          navigatorKey: Toast.navigatorKey,
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          scrollBehavior: desktop ? const _AppScrollBehavior() : null,
          themeMode: _theme.themeMode,
          theme: _cachedLightTheme,
          darkTheme: _cachedDarkTheme,
          builder: (context, child) {
            // 全局字体大小（保留系统无障碍缩放）。
            final baseScale = MediaQuery.textScalerOf(context).scale(1.0);
            final textScaler = TextScaler.linear(baseScale * _theme.fontScale);
            // 透明顶栏：把顶栏高度注入 MediaQuery 的顶部安全区，
            // 让整套界面「整体下移」，而不是给每个页面单独加 padding。
            //
            // 为什么用 padding.top 而不是外面包一层 Column/Padding：
            //   * Scaffold、SafeArea、AppBar、bottom sheet 全都已经按
            //     padding.top 布局。注入之后，各页面不需要任何改动就自动
            //     避开顶栏，也就不会出现「某个页面忘了留白」的漏网情况。
            //   * Column/Padding 只能包住直接子树，弹出的路由（push 到
            //     Navigator 的页面）和对话框都在 overlay 里，包不到。
            // 参考：Android 状态栏、iOS 刘海都是这么处理的。
            final captionMetrics = _captionMetrics;
            final mediaQuery = MediaQuery.of(context);
            final injected = captionMetrics == null
                ? mediaQuery
                : mediaQuery.copyWith(
                    // 取较大值：万一将来在真有状态栏的平台上运行，
                    // 不能因为注入而把系统安全区「压小」。
                    padding: mediaQuery.padding.copyWith(
                      top: math.max(
                        mediaQuery.padding.top,
                        captionMetrics.height,
                      ),
                    ),
                    // viewPadding 是 SafeArea 判断「有没有被系统遮挡」的依据，
                    // 只改 padding 不改它，两者会不一致：SafeArea 认为顶部
                    // 没有被遮挡，于是不加保护，内容落到顶栏下面。
                    viewPadding: mediaQuery.viewPadding.copyWith(
                      top: math.max(
                        mediaQuery.viewPadding.top,
                        captionMetrics.height,
                      ),
                    ),
                  );

            final content = captionMetrics == null
                ? child ?? const SizedBox.shrink()
                : Stack(
                    children: [
                      Positioned.fill(
                        child: child ?? const SizedBox.shrink(),
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: WindowCaptionBar(
                          metrics: captionMetrics,
                          service: _caption,
                        ),
                      ),
                    ],
                  );
            final background = _AppBackground(
              themeController: _theme,
              child: _SystemUiOverlay(child: content),
            );
            return MediaQuery(
              data: injected.copyWith(textScaler: textScaler),
              child: desktop
                  ? AppShortcutScope(
                      player: _player,
                      navigatorKey: Toast.navigatorKey,
                      onEscape: AppEvents.requestEscape,
                      onOpenSearch: () {
                        if (!_auth.isRestoring && _auth.isLoggedIn) {
                          AppEvents.requestSearch('');
                        }
                      },
                      onOpenSettings: () {
                        if (!_auth.isRestoring && _auth.isLoggedIn) {
                          AppEvents.requestOpenSettings();
                        }
                      },
                      child: MacosWindowFrame(child: background),
                    )
                  : background,
            );
          },
          home: ListenableSelector<bool>(
            listenable: _auth,
            pauseWhenTickerDisabled: false,
            selector: () => !_auth.isRestoring && !_auth.isLoggedIn,
            builder: (context, showLogin, _) {
              if (showLogin) {
                return LoginPage(auth: _auth, api: _api);
              }

              return AppShell(
                api: _api,
                auth: _auth,
                player: _player,
                cache: _cacheService,
                downloads: _downloads,
                theme: _theme,
                localMusic: _localMusic,
                playbackRestored: _playbackRestored,
              );
            },
          ),
        );
      },
    );
  }
}

/// 全局背景图层。
///
/// 当用户启用了自定义背景图时，在所有页面内容下方显示背景图，
/// 并叠加半透明遮罩（由 [ThemeController.backgroundOpacity] 控制）。
class _AppBackground extends StatefulWidget {
  const _AppBackground({required this.themeController, required this.child});

  final ThemeController themeController;
  final Widget child;

  @override
  State<_AppBackground> createState() => _AppBackgroundState();
}

class _AppBackgroundState extends State<_AppBackground> {
  ImageProvider? _imageProvider;
  String? _cachedPath;
  int? _cachedDecodeWidth;

  @override
  void initState() {
    super.initState();
    widget.themeController.addListener(_onThemeChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateProvider();
    _precacheBackground();
  }

  @override
  void didUpdateWidget(covariant _AppBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.themeController != widget.themeController) {
      oldWidget.themeController.removeListener(_onThemeChanged);
      widget.themeController.addListener(_onThemeChanged);
      _updateProvider();
      _precacheBackground();
    }
  }

  @override
  void dispose() {
    widget.themeController.removeListener(_onThemeChanged);
    super.dispose();
  }

  void _onThemeChanged() {
    _updateProvider();
    _precacheBackground();
    setState(() {});
  }

  int _targetDecodeWidth() {
    final size = MediaQuery.maybeSizeOf(context);
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context);
    if (size == null || dpr == null) return 1440;
    final longestPx = (size.longestSide * dpr).round();
    // 量化到固定宽度档位，避免桌面窗口拖拽缩放或移动端键盘弹出时逐像素重读与冲刷 ImageCache。
    if (longestPx <= 720) return 720;
    if (longestPx <= 1080) return 1080;
    if (longestPx <= 1440) return 1440;
    return 1920;
  }

  void _updateProvider() {
    final path = widget.themeController.backgroundImagePath;
    if (path == null) {
      _cachedPath = null;
      _cachedDecodeWidth = null;
      _imageProvider = null;
      return;
    }
    final decodeWidth = _targetDecodeWidth();
    if (path != _cachedPath || decodeWidth != _cachedDecodeWidth) {
      _cachedPath = path;
      _cachedDecodeWidth = decodeWidth;
      _imageProvider = ResizeImage.resizeIfNeeded(
        decodeWidth,
        null,
        FileImage(File(path)),
      );
    }
  }

  void _precacheBackground() {
    if (_imageProvider != null && mounted) {
      precacheImage(_imageProvider!, context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.themeController.backgroundEnabled;
    final path = widget.themeController.backgroundImagePath;

    if (!enabled || path == null || _imageProvider == null) {
      return widget.child;
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final overlayColor = isDark ? const Color(0xFF06070A) : Colors.white;
    final opacity = widget.themeController.backgroundOpacity;

    return Stack(
      children: [
        // 背景图层（复用同一个 FileImage provider，避免重复解码）
        Positioned.fill(
          child: Image(
            image: _imageProvider!,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
        ),
        // 半透明遮罩（opacity 越大遮罩越透明，背景图越明显）
        Positioned.fill(
          child: ColoredBox(
            color: overlayColor.withValues(alpha: 1.0 - opacity),
          ),
        ),
        // 页面内容
        widget.child,
      ],
    );
  }
}

class _AppScrollBehavior extends MaterialScrollBehavior {
  const _AppScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
  };
}

class _SystemUiOverlay extends StatelessWidget {
  const _SystemUiOverlay({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final colorScheme = Theme.of(context).colorScheme;
    final overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: colorScheme.surface,
      systemNavigationBarIconBrightness: isDark
          ? Brightness.light
          : Brightness.dark,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarContrastEnforced: false,
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: child,
    );
  }
}
