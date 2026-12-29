import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart'
    show ValueListenable, TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

import '../design_tokens.dart';

import 'package:flutter/services.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/download_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../controllers/local_music_controller.dart';
import '../../services/cache_service.dart';
import '../../services/app_events.dart';
import '../../services/macos_system_service.dart';
import '../../services/music_api.dart';
import '../widgets/desktop_player_bar.dart';
import '../widgets/liquid_glass_ui.dart';
import '../widgets/badge_aware_progress_ring.dart';
import '../widgets/mini_player.dart';
import '../widgets/artwork.dart';
import '../widgets/car_left_player_panel.dart';
import '../widgets/player_queue_view.dart';
import '../widgets/state_selector.dart';
import '../widgets/toast.dart';
import '../adaptive_layout.dart';
import 'home_page.dart';
import 'library_page.dart';
import 'player_page.dart';
import 'radio_page.dart';
import 'rank_page.dart';
import 'search_page.dart';
import 'settings_page.dart';

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.cache,
    required this.downloads,
    required this.theme,
    required this.localMusic,
    this.playbackRestored,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final CacheService cache;
  final DownloadController downloads;
  final ThemeController theme;
  final LocalMusicController localMusic;
  final Future<void>? playbackRestored;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell>
    with SingleTickerProviderStateMixin {
  var _index = 1; // 0=我的, 1=推荐(首页), 2=电台, 3=排行榜
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _innerNavigatorObserver = _InnerNavigatorObserver();

  // 播放页覆盖层与桌面右侧队列抽屉
  final ValueNotifier<({bool visible, bool occluded})> _playerOverlayState =
      ValueNotifier((visible: false, occluded: false));
  final ValueNotifier<bool> _playerTransitionActive = ValueNotifier(false);
  bool get _playerVisible => _playerOverlayState.value.visible;
  bool get _shellOccluded => _playerOverlayState.value.occluded;
  bool get _playerOverlayCoversInner =>
      _playerVisible && _playerController.value >= 1.0;
  bool _waitingForPlayback = false;
  PlayerRoute? _linkedPlayerRoute;
  Route<void>? _settingsRoute;
  Route<void>? _searchRoute;
  bool _desktopQueueVisible = false;
  bool _lastMacosGlassVisible = false;
  Rect? _lastMacosGlassRect;
  double? _lastMacosGlassRadius;
  ({bool visible, Rect? rect, double cornerRadius})? _pendingMacosGlassSync;
  bool _macosGlassFlushScheduled = false;
  final FocusScopeNode _playerFocusScope = FocusScopeNode(
    debugLabel: 'playerOverlay',
  );
  FocusNode? _playerTriggerFocusNode;
  var _playerFocusEpoch = 0;
  late final AnimationController _playerController;
  double _playerDragStartValue = 1.0; // 手势开始时动画值
  double _playerDragDistance = 0; // 跟随手指的累计拖动距离
  double _playerScreenWidth = 1;
  late List<Widget> _portraitPages;
  late List<Widget> _carPages;

  void _switchToMyTab() => setState(() => _index = 0);

  void _rebuildCachedPages() {
    final homePage = HomePage(
      api: widget.api,
      auth: widget.auth,
      player: widget.player,
      cache: widget.cache,
      theme: widget.theme,
      downloads: widget.downloads,
      localMusic: widget.localMusic,
      onSwitchToMyTab: _switchToMyTab,
    );
    final radioPage = RadioPage(api: widget.api, player: widget.player);
    final rankPage = RankPage(
      api: widget.api,
      auth: widget.auth,
      player: widget.player,
      embedded: true,
    );
    final libraryPage = LibraryPage(
      api: widget.api,
      auth: widget.auth,
      player: widget.player,
      downloads: widget.downloads,
      theme: widget.theme,
      localMusic: widget.localMusic,
    );
    _portraitPages = [homePage, rankPage, radioPage, libraryPage];
    _carPages = [homePage, libraryPage, radioPage, rankPage];
  }

  void _setOverlayState({bool? visible, bool? occluded}) {
    final next = (
      visible: visible ?? _playerVisible,
      occluded: occluded ?? _shellOccluded,
    );
    if (_playerOverlayState.value != next) {
      _playerOverlayState.value = next;
    }
  }

  @override
  void initState() {
    super.initState();
    _rebuildCachedPages();
    _playerController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
    )..addListener(_syncShellOccluded);
    AppEvents.pendingSearch.addListener(_onSearchRequest);
    widget.auth.addListener(_onSearchRequest);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onSearchRequest());
    AppEvents.openPlayerRequest.addListener(_onOpenPlayerRequest);
    AppEvents.openSettingsRequest.addListener(_onOpenSettingsRequest);
    AppEvents.escapeRequest.addListener(_onEscapeRequest);
    // 冷启动深链（如小部件点击或外部链接）可能早于本组件挂载：统一等待会话与队列恢复。
    widget.auth.addListener(_onOpenPlayerRequest);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onOpenPlayerRequest());
    if (MacosSystemService.isMacOS) {
      unawaited(MacosSystemService.syncFullScreenState());
    }
  }

  void _scheduleMacosSidebarGlassSync({
    required bool visible,
    Rect? rect,
    double cornerRadius = AppRadius.xxl,
  }) {
    if (!MacosSystemService.isMacOS) return;
    final normalizedRect = visible ? rect : null;
    if (!visible && !_lastMacosGlassVisible && _pendingMacosGlassSync == null) {
      return;
    }
    if (visible == _lastMacosGlassVisible &&
        normalizedRect == _lastMacosGlassRect &&
        cornerRadius == _lastMacosGlassRadius &&
        _pendingMacosGlassSync == null) {
      return;
    }
    _pendingMacosGlassSync = (
      visible: visible,
      rect: normalizedRect,
      cornerRadius: cornerRadius,
    );
    if (_macosGlassFlushScheduled) return;
    _macosGlassFlushScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _macosGlassFlushScheduled = false;
      final pending = _pendingMacosGlassSync;
      _pendingMacosGlassSync = null;
      if (!mounted || pending == null) return;
      if (!pending.visible && !_lastMacosGlassVisible) return;
      if (pending.visible == _lastMacosGlassVisible &&
          pending.rect == _lastMacosGlassRect &&
          pending.cornerRadius == _lastMacosGlassRadius) {
        return;
      }
      _lastMacosGlassVisible = pending.visible;
      _lastMacosGlassRect = pending.rect;
      _lastMacosGlassRadius = pending.cornerRadius;
      unawaited(
        MacosSystemService.setSidebarGlass(
          visible: pending.visible,
          rect: pending.rect,
          cornerRadius: pending.cornerRadius,
        ),
      );
    });
  }

  NavigatorState _activeNavigator(BuildContext context) {
    return _navigatorKey.currentState ??
        Toast.navigatorKey.currentState ??
        Navigator.of(context);
  }

  void _openSearch(BuildContext context, {String initialKeyword = ''}) {
    final navigator = _activeNavigator(context);
    _closePlayer(restoreTriggerFocus: false);
    if (_searchRoute?.isCurrent == true && initialKeyword.isEmpty) {
      return;
    }
    final route = MaterialPageRoute<void>(
      builder: (_) => SearchPage(
        api: widget.api,
        auth: widget.auth,
        player: widget.player,
        initialKeyword: initialKeyword,
      ),
    );
    final future = _searchRoute?.isCurrent == true
        ? navigator.pushReplacement(route)
        : navigator.push(route);
    _searchRoute = route;
    future.whenComplete(() {
      if (identical(_searchRoute, route)) _searchRoute = null;
    });
  }

  void _onSearchRequest() {
    final keyword = AppEvents.pendingSearch.value;
    if (!mounted ||
        keyword == null ||
        widget.auth.isRestoring ||
        !widget.auth.isLoggedIn) {
      return;
    }
    AppEvents.pendingSearch.value = null;
    _openSearch(context, initialKeyword: keyword);
  }

  void _onOpenPlayerRequest() {
    if (!mounted || !AppEvents.hasPendingOpenPlayer) return;
    if (widget.auth.isRestoring ||
        !widget.auth.isLoggedIn ||
        _waitingForPlayback) {
      return;
    }
    if (widget.player.currentSong == null && widget.playbackRestored != null) {
      _waitingForPlayback = true;
      unawaited(
        widget.playbackRestored!.whenComplete(() {
          _waitingForPlayback = false;
          _presentLinkedPlayer();
        }),
      );
      return;
    }
    _presentLinkedPlayer();
  }

  void _presentLinkedPlayer() {
    if (!mounted ||
        widget.auth.isRestoring ||
        !widget.auth.isLoggedIn ||
        !AppEvents.consumePendingOpenPlayer()) {
      return;
    }
    if (MacosSystemService.isMacOS) {
      unawaited(MacosSystemService.showMainWindow());
    }
    // 二级页在首页覆盖层之上，使用迷你播放器路由，返回时保留原页面。
    if (widget.player.currentSong != null &&
        ModalRoute.of(context)?.isCurrent == false) {
      if (_linkedPlayerRoute?.isCurrent == true) return;
      final route = PlayerRoute(widget.player, widget.auth);
      _linkedPlayerRoute = route;
      Navigator.of(context, rootNavigator: true).push(route).whenComplete(() {
        if (identical(_linkedPlayerRoute, route)) _linkedPlayerRoute = null;
      });
    } else if (!_playerVisible) {
      _openPlayer();
    }
  }

  void _onOpenSettingsRequest() {
    if (!mounted || widget.auth.isRestoring || !widget.auth.isLoggedIn) return;
    _closePlayer(restoreTriggerFocus: false);
    _openSettings(context);
  }

  void _onEscapeRequest() {
    if (!mounted) return;
    _handleEscape();
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.auth != widget.auth ||
        oldWidget.player != widget.player ||
        oldWidget.cache != widget.cache ||
        oldWidget.downloads != widget.downloads ||
        oldWidget.theme != widget.theme ||
        oldWidget.localMusic != widget.localMusic) {
      if (oldWidget.auth != widget.auth) {
        oldWidget.auth.removeListener(_onSearchRequest);
        oldWidget.auth.removeListener(_onOpenPlayerRequest);
        widget.auth.addListener(_onSearchRequest);
        widget.auth.addListener(_onOpenPlayerRequest);
      }
      _rebuildCachedPages();
    }
  }

  @override
  void dispose() {
    widget.auth.removeListener(_onSearchRequest);
    widget.auth.removeListener(_onOpenPlayerRequest);
    AppEvents.pendingSearch.removeListener(_onSearchRequest);
    AppEvents.openPlayerRequest.removeListener(_onOpenPlayerRequest);
    AppEvents.openSettingsRequest.removeListener(_onOpenSettingsRequest);
    AppEvents.escapeRequest.removeListener(_onEscapeRequest);
    _playerController.removeListener(_syncShellOccluded);
    _playerController.dispose();
    _playerTransitionActive.dispose();
    _playerFocusScope.dispose();
    _playerOverlayState.dispose();
    _pendingMacosGlassSync = null;
    if (_lastMacosGlassVisible) {
      _lastMacosGlassVisible = false;
      _lastMacosGlassRect = null;
      _lastMacosGlassRadius = null;
      unawaited(MacosSystemService.setSidebarGlass(visible: false));
    }
    super.dispose();
  }

  void _syncShellOccluded() {
    final occluded = _playerOverlayCoversInner;
    final transitioning =
        _playerVisible &&
        (_playerController.isAnimating ||
            (_playerController.value > 0 && _playerController.value < 1));
    if (_playerTransitionActive.value != transitioning) {
      _playerTransitionActive.value = transitioning;
    }
    if (occluded != _shellOccluded && mounted) {
      _setOverlayState(occluded: occluded);
    }
  }

  void _openPlayer() {
    if (widget.player.currentSong == null) {
      Toast.info('当前暂无正在播放的歌曲');
      return;
    }
    final desktop = AdaptiveLayout.isDesktop;
    if (desktop && !_playerVisible) {
      final focused = FocusManager.instance.primaryFocus;
      _playerTriggerFocusNode =
          focused != null && focused.canRequestFocus && focused.context != null
          ? focused
          : null;
    }
    final focusEpoch = ++_playerFocusEpoch;
    _setOverlayState(visible: true, occluded: false);
    _playerController.forward(from: 0);
    if (!desktop) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_playerVisible ||
          focusEpoch != _playerFocusEpoch ||
          !(ModalRoute.of(context)?.isCurrent ?? true)) {
        return;
      }
      final hadFocusedChild = _playerFocusScope.focusedChild != null;
      _playerFocusScope.requestFocus();
      if (!hadFocusedChild) {
        _playerFocusScope.nextFocus();
      }
    });
  }

  void _closePlayer({bool restoreTriggerFocus = true}) {
    if (!_playerVisible) return;
    if (_playerController.status == AnimationStatus.reverse ||
        _playerController.isDismissed) {
      return;
    }
    final focusEpoch = _playerFocusEpoch;
    final trigger = restoreTriggerFocus ? _playerTriggerFocusNode : null;
    final innerRevision = _innerNavigatorObserver.revision;
    final innerRoute = _innerNavigatorObserver.currentRoute;
    if (_shellOccluded) {
      _setOverlayState(occluded: false);
    }
    _playerTransitionActive.value = true;
    _playerController.reverse().then((_) {
      if (!mounted ||
          !_playerController.isDismissed ||
          !_playerVisible ||
          focusEpoch != _playerFocusEpoch) {
        return;
      }
      _setOverlayState(visible: false, occluded: false);
      if (trigger == null ||
          _innerNavigatorObserver.revision != innerRevision ||
          !identical(_innerNavigatorObserver.currentRoute, innerRoute)) {
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _playerVisible ||
            focusEpoch != _playerFocusEpoch ||
            !(ModalRoute.of(context)?.isCurrent ?? true)) {
          return;
        }
        if (trigger.canRequestFocus && trigger.context != null) {
          trigger.requestFocus();
        }
      });
    });
  }

  Widget _wrapPlayerOverlay(Widget shell) {
    return ValueListenableBuilder<({bool visible, bool occluded})>(
      valueListenable: _playerOverlayState,
      child: RepaintBoundary(child: shell),
      builder: (context, overlay, cachedShell) {
        Widget shellLayer = ExcludeSemantics(
          excluding: overlay.visible,
          child: TickerMode(
            enabled: !_playerOverlayCoversInner,
            child: Offstage(offstage: overlay.occluded, child: cachedShell),
          ),
        );
        if (AdaptiveLayout.isDesktop) {
          shellLayer = ExcludeFocus(
            excluding: overlay.visible,
            child: shellLayer,
          );
        }
        Widget playerOverlay = PlayerRouteSemantics(
          animation: _playerController,
          child: _buildPlayerOverlay(),
        );
        if (AdaptiveLayout.isDesktop) {
          playerOverlay = FocusScope(
            node: _playerFocusScope,
            child: playerOverlay,
          );
        }
        return Stack(
          children: [
            // 底层页面单独隔离成合成层：播放页滑入/滑出时只重绘覆盖层；
            // 完全展开遮挡后关闭底层 Ticker 与 Offstage，避免黑胶旋转、进度环和模糊底栏空转。
            shellLayer,
            if (overlay.visible) Positioned.fill(child: playerOverlay),
          ],
        );
      },
    );
  }

  Widget _buildPlayerOverlay() {
    final size = MediaQuery.sizeOf(context);
    // Mac 的主界面覆盖层与二级页路由统一由 PlayerPage 驱动进出动画。
    if (MacosSystemService.isMacOS ||
        (!AdaptiveLayout.isWatchSize(size) && size.height >= size.width)) {
      return PlayerPage(
        player: widget.player,
        auth: widget.auth,
        onClose: _closePlayer,
        transition: _playerController,
      );
    }
    // 手表等极小屏上左缘手势条按比例收窄，否则 60dp 会吞掉近 1/3 屏宽的
    // 触摸事件，导致播放页中部竖滑失效（内容看着"滑不动"）。
    final isWatch = AdaptiveLayout.isWatch(context);
    // 左缘手势条起点：TopBar（SafeArea + 8 padding + 48 按钮）之下，
    // 避免 opaque 条遮挡播放页左上角返回按钮。
    final topBarBottom =
        MediaQuery.paddingOf(context).top + (isWatch ? 40 : 64);
    // 底部留出控制按钮与歌词缩放按钮区域，避免 opaque 条遮挡点击。
    final bottomControlsHeight =
        MediaQuery.paddingOf(context).bottom + (isWatch ? 48 : 96);
    return Stack(
      children: [
        SlideTransition(
          position: _playerController.drive(
            Tween<Offset>(
              begin: const Offset(1.0, 0.0),
              end: Offset.zero,
            ).chain(CurveTween(curve: Curves.easeOutCubic)),
          ),
          // ClipRect 必须放在 SlideTransition 内部、包着 PlayerPage：
          // 1) 播放页内的 _ArtworkBackground 使用 OverflowBox 把封面放大
          //    1.5 倍 + ImageFiltered(blur 34)，模糊层是 offscreen layer
          //    合成，会绕过外层 Stack 的 clip；ClipRect 作为 ImageFiltered
          //    的 RenderObject 祖先能约束其绘制边界；
          // 2) ClipRect 跟随 SlideTransition 移动，裁剪边界 = 移动后的
          //    播放页边界，关闭时放大溢出的模糊封面被裁掉，不再盖在底层
          //    首页上造成"模糊遮罩"。
          child: RepaintBoundary(
            child: ClipRect(
              child: PlayerPage(
                player: widget.player,
                auth: widget.auth,
                onClose: _closePlayer,
              ),
            ),
          ),
        ),
        // 左缘手势条：仅触屏移动端使用，避免桌面横屏左侧 60px 区域被隐形遮挡。
        if (!AdaptiveLayout.isDesktop)
          Positioned(
            left: 0,
            top: topBarBottom,
            bottom: bottomControlsHeight,
            width: isWatch ? 24 : 60,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragStart: (details) {
                _playerDragStartValue = _playerController.value;
                _playerScreenWidth = MediaQuery.sizeOf(context).width;
                _playerDragDistance = 0;
              },
              onHorizontalDragUpdate: (details) {
                final delta = details.primaryDelta ?? 0;
                _playerDragDistance += delta;
                final maxDrag = _playerScreenWidth;
                final progress =
                    (_playerDragStartValue - (_playerDragDistance / maxDrag))
                        .clamp(0.0, 1.0);
                _playerController.value = progress;
              },
              onHorizontalDragEnd: (details) {
                final velocity = details.primaryVelocity ?? 0;
                final shouldClose =
                    _playerDragDistance > _playerScreenWidth * 0.25 ||
                    (velocity > 200 && _playerDragDistance > 0);
                _playerDragDistance = 0;
                if (shouldClose) {
                  _closePlayer();
                } else {
                  _playerController.animateBack(1.0);
                }
              },
              onHorizontalDragCancel: () {
                _playerDragDistance = 0;
                if (_playerController.value < 1.0) {
                  _playerController.animateBack(1.0);
                }
              },
            ),
          ),
      ],
    );
  }

  /// 竖屏/侧栏页面索引：0=首页(推荐)、1=排行榜、2=电台、3=我的。
  int _getPortraitIndex() {
    if (_index == 1) return 0;
    if (_index == 3) return 1;
    if (_index == 2) return 2;
    return 3;
  }

  void _setPortraitIndex(int index) {
    setState(() {
      _index = switch (index) {
        0 => 1,
        1 => 3,
        2 => 2,
        _ => 0,
      };
    });
  }

  void _handleEscape() {
    if (_playerVisible) {
      _closePlayer();
      return;
    }
    if (_desktopQueueVisible) {
      setState(() => _desktopQueueVisible = false);
      return;
    }
    final innerNav = _navigatorKey.currentState;
    if (innerNav != null && innerNav.canPop()) {
      unawaited(innerNav.maybePop());
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!AdaptiveLayout.isDesktop) {
      return AppShortcutScope(
        player: widget.player,
        child: _buildShell(context),
      );
    }
    // 完整应用已由 KaMusicApp 的 MaterialApp.builder 在根 Navigator 外层挂载全局
    // AppShortcutScope，此处仅在独立挂载 AppShell（如单页测试）时兜底包裹。
    if (context.findAncestorWidgetOfExactType<AppShortcutScope>() != null) {
      return _buildShell(context);
    }
    return AppShortcutScope(
      player: widget.player,
      navigatorKey: Toast.navigatorKey,
      onEscape: _handleEscape,
      onOpenSearch: () => _openSearch(context),
      onOpenSettings: () {
        _closePlayer(restoreTriggerFocus: false);
        _openSettings(context);
      },
      child: _buildShell(context),
    );
  }

  Widget _buildShell(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final colorScheme = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final isLandscape = size.width > size.height;

    // 车机布局：仅在横屏且开启车机模式时启用（左侧播放面板 + 顶栏）。
    // 关闭时回到普通布局（宽屏用 NavigationRail），与原项目行为一致；
    // 平板横屏适配留给上游后续开发。
    if (isLandscape && widget.theme.carModeEnabled) {
      _scheduleMacosSidebarGlassSync(visible: false);
      // 车机模式下文字相对放大（保留系统无障碍设置）。
      final baseTextScaler = MediaQuery.textScalerOf(context);
      final scaledTextScaler = _RelativeTextScaler(
        base: baseTextScaler,
        multiplier: widget.theme.carModeScale,
      );
      return _wrapPlayerOverlay(
        MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: scaledTextScaler),
          child: PopScope(
            // 拦截 Android 返回键：先尝试 pop 内层 Navigator（搜索/设置/歌单等
            // push 到内层 Navigator 的页面），内层无法 pop 时才退出应用。
            // 不加 PopScope 会导致返回键只 pop root Navigator（只有一个 AppShell
            // route），从歌单页面返回直接退出应用。
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (didPop) return;
              if (_playerVisible) {
                _closePlayer();
                return;
              }
              final nav = _navigatorKey.currentState;
              if (nav != null && nav.canPop()) {
                nav.pop();
              } else {
                SystemNavigator.pop();
              }
            },
            child: Scaffold(
              body: Row(
                children: [
                  // ExcludeSemantics 规避 CarLeftPlayerPanel 频繁响应 player 更新
                  // 导致的 Windows AXTree 竞态崩溃（Flutter Windows 引擎 bug）
                  ExcludeSemantics(
                    excluding:
                        !kIsWeb &&
                        defaultTargetPlatform == TargetPlatform.windows,
                    child: CarLeftPlayerPanel(
                      player: widget.player,
                      auth: widget.auth,
                      onOpenPlayer: _openPlayer,
                    ),
                  ),
                  const VerticalDivider(width: 1, thickness: 1),
                  Expanded(
                    child: Navigator(
                      key: _navigatorKey,
                      observers: [_innerNavigatorObserver],
                      onGenerateRoute: (settings) {
                        return MaterialPageRoute(
                          builder: (navContext) {
                            final activePageIndex = switch (_index) {
                              0 => 1,
                              2 => 2,
                              3 => 3,
                              _ => 0,
                            };

                            return Scaffold(
                              body: Column(
                                children: [
                                  _buildCarTopNavBar(navContext, colorScheme),
                                  const Divider(height: 1),
                                  Expanded(
                                    child: _LazyIndexedStack(
                                      index: activePageIndex,
                                      children: _carPages,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // Original Portrait / Desktop Layout
    final useNavRail = size.width >= 720;
    final useDesktopBar = useNavRail && AdaptiveLayout.isDesktop;
    final portraitIndex = _getPortraitIndex();
    final contentLeftInset = useNavRail
        ? AppLayout.desktopDockContentInset
        : 0.0;

    Widget pageArea = Stack(
      children: [
        Positioned.fill(
          child: Padding(
            padding: EdgeInsets.only(left: contentLeftInset),
            child: _LazyIndexedStack(
              index: portraitIndex,
              children: _portraitPages,
            ),
          ),
        ),
        if (useNavRail && !useDesktopBar)
          Positioned(
            left: contentLeftInset,
            right: 0,
            bottom: bottomInset + 16,
            child: MiniPlayer(
              player: widget.player,
              auth: widget.auth,
              onOpenPlayer: _openPlayer,
            ),
          ),
        if (useDesktopBar && _desktopQueueVisible) ...[
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _desktopQueueVisible = false),
              child: ColoredBox(color: Colors.black.withValues(alpha: .28)),
            ),
          ),
          Positioned(
            top: 0,
            right: 0,
            bottom: 0,
            width: 360,
            child: Material(
              elevation: 16,
              color: colorScheme.surface,
              child: SafeArea(
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                      child: Row(
                        children: [
                          Text(
                            '播放队列',
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          const Spacer(),
                          IconButton(
                            tooltip: '关闭队列 (Esc)',
                            icon: const Icon(Icons.close_rounded, size: 20),
                            onPressed: () =>
                                setState(() => _desktopQueueVisible = false),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: PlayerQueueView(
                        player: widget.player,
                        auth: widget.auth,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );

    if (!useNavRail) {
      _scheduleMacosSidebarGlassSync(visible: false);
    }

    return _wrapPlayerOverlay(
      // 底层 Scaffold 会被缓存，返回拦截仍须随浮层开关同步更新。
      ValueListenableBuilder<({bool visible, bool occluded})>(
        valueListenable: _playerOverlayState,
        builder: (context, overlay, child) => PopScope(
          canPop: !overlay.visible,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _playerVisible) _closePlayer();
          },
          child: child!,
        ),
        child: Scaffold(
          extendBody: true,
          backgroundColor: Colors.transparent,
          body: ListenableBuilder(
            listenable: Listenable.merge([
              widget.theme,
              MacosSystemService.isFullScreen,
              _playerOverlayState,
            ]),
            builder: (context, _) {
              if (!useNavRail) {
                return LiquidGlassBackground(
                  child: AdaptiveContentPadding(child: pageArea),
                );
              }
              return LayoutBuilder(
                builder: (context, constraints) {
                  final isMac = MacosSystemService.isMacOS;
                  final topInset = MediaQuery.paddingOf(context).top;
                  final dockTop = topInset + (isMac ? 6.0 : 12.0);
                  final dockBottomMargin = useDesktopBar
                      ? AppLayout.desktopDockMarginBottom
                      : bottomInset + AppLayout.desktopDockMarginBottom;
                  final railAreaHeight = useDesktopBar
                      ? (constraints.maxHeight -
                                AppLayout.desktopPlayerBarHeight)
                            .clamp(0.0, double.infinity)
                      : constraints.maxHeight;
                  final dockHeight =
                      (railAreaHeight - dockTop - dockBottomMargin).clamp(
                        0.0,
                        double.infinity,
                      );
                  final dockRect = Rect.fromLTWH(
                    AppLayout.desktopDockMarginLeft,
                    dockTop,
                    AppLayout.desktopDockWidth,
                    dockHeight,
                  );
                  final isLiquid = widget.theme.liquidGlassEnabled;
                  final nativeGlassActive =
                      isMac &&
                      useDesktopBar &&
                      isLiquid &&
                      !widget.theme.backgroundEnabled &&
                      !MacosSystemService.isFullScreen.value &&
                      !_playerOverlayState.value.visible &&
                      dockRect.width > 0 &&
                      dockRect.height > 0;

                  _scheduleMacosSidebarGlassSync(
                    visible: nativeGlassActive,
                    rect: dockRect,
                    cornerRadius: AppRadius.xxl,
                  );

                  final railAndContent = Stack(
                    children: [
                      Positioned.fill(child: pageArea),
                      if (dockHeight > 0)
                        Positioned(
                          left: AppLayout.desktopDockMarginLeft,
                          top: dockTop,
                          width: AppLayout.desktopDockWidth,
                          height: dockHeight,
                          child: _KaNavigationRail(
                            currentIndex: portraitIndex,
                            auth: widget.auth,
                            onTap: _setPortraitIndex,
                            onSearch: useDesktopBar
                                ? () => _openSearch(context)
                                : null,
                            onSettings: () => _openSettings(context),
                            transitionActive: _playerTransitionActive,
                            liquidGlassEnabled: isLiquid,
                            nativeGlassActive: nativeGlassActive,
                          ),
                        ),
                    ],
                  );

                  final mainContent = useDesktopBar
                      ? Column(
                          children: [
                            Expanded(child: railAndContent),
                            DesktopPlayerBar(
                              player: widget.player,
                              auth: widget.auth,
                              onOpenPlayer: _openPlayer,
                              queueOpen: _desktopQueueVisible,
                              onToggleQueue: () => setState(
                                () => _desktopQueueVisible =
                                    !_desktopQueueVisible,
                              ),
                            ),
                          ],
                        )
                      : railAndContent;

                  return LiquidGlassBackground(
                    transparentCutout: nativeGlassActive
                        ? RRect.fromRectAndRadius(
                            dockRect,
                            const Radius.circular(AppRadius.xxl),
                          )
                        : null,
                    child: AdaptiveContentPadding(child: mainContent),
                  );
                },
              );
            },
          ),
          bottomNavigationBar: useNavRail
              ? null
              : _KaBottomDock(
                  currentIndex: portraitIndex,
                  onTap: _setPortraitIndex,
                  player: widget.player,
                  onOpenPlayer: _openPlayer,
                  transitionActive: _playerTransitionActive,
                ),
        ),
      ),
    );
  }

  void _openSettings(BuildContext context) {
    if (_settingsRoute?.isCurrent == true) return;
    final route = MaterialPageRoute<void>(
      builder: (_) => SettingsPage(
        api: widget.api,
        auth: widget.auth,
        player: widget.player,
        theme: widget.theme,
        downloads: widget.downloads,
        cache: widget.cache,
        localMusic: widget.localMusic,
      ),
    );
    _settingsRoute = route;
    _activeNavigator(context).push(route).whenComplete(() {
      if (identical(_settingsRoute, route)) _settingsRoute = null;
    });
  }

  Widget _buildCarTopNavBar(BuildContext context, ColorScheme colorScheme) {
    final tabs = ['我的', '推荐', '电台', '排行榜'];
    final topInset = MediaQuery.paddingOf(context).top;
    return Container(
      // 顶部加上状态栏高度，避免导航栏内容被状态栏遮挡
      padding: EdgeInsets.fromLTRB(16, topInset, 16, 0),
      height: 72 + topInset, // Increased from 64
      child: Row(
        children: [
          // Search Pill Button
          GestureDetector(
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => SearchPage(
                  api: widget.api,
                  auth: widget.auth,
                  player: widget.player,
                ),
              ),
            ),
            child: Container(
              height: 46, // Increased from 38
              padding: const EdgeInsets.symmetric(
                horizontal: 20,
              ), // Increased from 16
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest.withValues(
                  alpha: .54,
                ),
                borderRadius: BorderRadius.circular(
                  AppRadius.xxl,
                ), // Increased from 19 (height/2)
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.search_rounded,
                    color: colorScheme.onSurfaceVariant,
                    size: 22, // Increased from 20
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '搜索',
                    style: TextStyle(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 16, // Increased from default
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 32), // Increased from 24
          // Choice Chip Tabs
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final entry in tabs.indexed)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                      ), // Increased from 6
                      child: ChoiceChip(
                        showCheckmark: false,
                        label: Text(
                          entry.$2,
                          style: TextStyle(
                            fontSize: 17, // Increased from default
                            fontWeight: _index == entry.$1
                                ? FontWeight.w900
                                : FontWeight.w600,
                          ),
                        ),
                        selected: _index == entry.$1,
                        onSelected: (selected) {
                          if (selected) {
                            setState(() {
                              _index = entry.$1;
                            });
                          }
                        },
                        selectedColor: colorScheme.primary.withValues(
                          alpha: 0.18,
                        ),
                        labelStyle: TextStyle(
                          color: _index == entry.$1
                              ? colorScheme.primary
                              : colorScheme.onSurfaceVariant,
                        ),
                        backgroundColor: Colors.transparent,
                        side: BorderSide.none,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ), // Added explicit padding
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(
                            AppRadius.md,
                          ), // Added explicit shape for larger tap area
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // Settings Icon
          IconButton(
            tooltip: '设置',
            iconSize: 28, // Increased iconSize from default (24)
            icon: const Icon(Icons.settings_rounded),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SettingsPage(
                    api: widget.api,
                    auth: widget.auth,
                    player: widget.player,
                    theme: widget.theme,
                    downloads: widget.downloads,
                    cache: widget.cache,
                    localMusic: widget.localMusic,
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _InnerNavigatorObserver extends NavigatorObserver {
  int revision = 0;
  Route<dynamic>? currentRoute;

  void _update(Route<dynamic>? route) {
    revision++;
    currentRoute = route;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _update(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _update(previousRoute);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (identical(currentRoute, route)) _update(previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (identical(currentRoute, oldRoute)) _update(newRoute);
  }
}

/// 只在首次被选中时才构建对应 child 的 [IndexedStack]。
///
/// 普通 IndexedStack 会一次性构建全部 children，导致所有页面
/// 都在 initState 中发起网络请求。这里通过懒构建
/// 保证只有被访问过的 tab 才会真正初始化，避免重复请求与重复监听。
class _LazyIndexedStack extends StatefulWidget {
  const _LazyIndexedStack({required this.index, required this.children});

  final int index;
  final List<Widget> children;

  @override
  State<_LazyIndexedStack> createState() => _LazyIndexedStackState();
}

class _LazyIndexedStackState extends State<_LazyIndexedStack> {
  final _built = <int>{};

  @override
  void initState() {
    super.initState();
    _built.add(widget.index);
  }

  @override
  void didUpdateWidget(covariant _LazyIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _built.add(widget.index);
  }

  @override
  Widget build(BuildContext context) {
    return IndexedStack(
      index: widget.index,
      children: [
        for (var i = 0; i < widget.children.length; i++)
          _built.contains(i)
              ? TickerMode(
                  enabled: i == widget.index,
                  child: widget.children[i],
                )
              : const SizedBox.shrink(),
      ],
    );
  }
}

/// 在已有 [TextScaler] 基础上再乘固定倍数（Flutter 内置 TextScaler 无 `*` 运算符）。
class _RelativeTextScaler extends TextScaler {
  const _RelativeTextScaler({required this.base, required this.multiplier});

  final TextScaler base;
  final double multiplier;

  @override
  double scale(double fontSize) => base.scale(fontSize) * multiplier;

  @override
  double get textScaleFactor {
    // ignore: deprecated_member_use
    final baseFactor = base.textScaleFactor;
    return baseFactor * multiplier;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _RelativeTextScaler &&
          base == other.base &&
          multiplier == other.multiplier;

  @override
  int get hashCode => Object.hash(base, multiplier);

  @override
  String toString() => '$base × $multiplier';
}

/// 全局快捷键作用域（桌面端）：
/// - 空格播放/暂停、左右键切歌（在文本输入框聚焦时自动禁用放行，避免吞空格和方向键）
/// - Esc 关闭播放页或队列抽屉
/// - Cmd/Ctrl+Up/Down 调节应用内音量
/// - Cmd/Ctrl+F 搜索，Cmd+, 打开设置
class AppShortcutScope extends StatefulWidget {
  const AppShortcutScope({
    super.key,
    required this.player,
    required this.child,
    this.navigatorKey,
    this.onEscape,
    this.onOpenSearch,
    this.onOpenSettings,
  });

  final PlayerController player;
  final Widget child;
  final GlobalKey<NavigatorState>? navigatorKey;
  final VoidCallback? onEscape;
  final VoidCallback? onOpenSearch;
  final VoidCallback? onOpenSettings;

  @override
  State<AppShortcutScope> createState() => _AppShortcutScopeState();
}

class _AppShortcutScopeState extends State<AppShortcutScope> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'AppShortcutScope');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  void _handleEscape() {
    final nav = widget.navigatorKey?.currentState;
    if (nav != null && nav.canPop()) {
      unawaited(nav.maybePop());
      return;
    }
    widget.onEscape?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    return Shortcuts(
      shortcuts: {
        const SingleActivator(LogicalKeyboardKey.space):
            const _PlayPauseIntent(),
        const SingleActivator(LogicalKeyboardKey.arrowRight):
            const _NextIntent(),
        const SingleActivator(LogicalKeyboardKey.arrowLeft):
            const _PreviousIntent(),
        if (AdaptiveLayout.isDesktop) ...{
          const SingleActivator(LogicalKeyboardKey.escape):
              const _EscapeIntent(),
          SingleActivator(
            LogicalKeyboardKey.arrowUp,
            meta: isMac,
            control: !isMac,
          ): const _VolumeUpIntent(),
          SingleActivator(
            LogicalKeyboardKey.arrowDown,
            meta: isMac,
            control: !isMac,
          ): const _VolumeDownIntent(),
          SingleActivator(
            LogicalKeyboardKey.keyF,
            meta: isMac,
            control: !isMac,
          ): const _OpenSearchIntent(),
          if (isMac)
            const SingleActivator(LogicalKeyboardKey.comma, meta: true):
                const _OpenSettingsIntent(),
        },
      },
      child: Actions(
        actions: {
          _PlayPauseIntent: _NonEditingCallbackAction<_PlayPauseIntent>(
            onInvoke: () => unawaited(widget.player.togglePlay()),
          ),
          _NextIntent: _NonEditingCallbackAction<_NextIntent>(
            onInvoke: () => unawaited(widget.player.next()),
          ),
          _PreviousIntent: _NonEditingCallbackAction<_PreviousIntent>(
            onInvoke: () => unawaited(widget.player.previous()),
          ),
          _EscapeIntent: _EscapeCallbackAction(
            onEscape: _handleEscape,
            scopeFocusNode: _focusNode,
          ),
          _VolumeUpIntent: _NonEditingCallbackAction<_VolumeUpIntent>(
            onInvoke: () => unawaited(widget.player.adjustVolume(0.05)),
          ),
          _VolumeDownIntent: _NonEditingCallbackAction<_VolumeDownIntent>(
            onInvoke: () => unawaited(widget.player.adjustVolume(-0.05)),
          ),
          _OpenSearchIntent: CallbackAction<_OpenSearchIntent>(
            onInvoke: (_) {
              widget.onOpenSearch?.call();
              return null;
            },
          ),
          _OpenSettingsIntent: CallbackAction<_OpenSettingsIntent>(
            onInvoke: (_) {
              widget.onOpenSettings?.call();
              return null;
            },
          ),
        },
        child: Focus(
          focusNode: _focusNode,
          autofocus: true,
          skipTraversal: AdaptiveLayout.isDesktop,
          child: widget.child,
        ),
      ),
    );
  }
}

/// 仅在非文本编辑态启用的快捷键 Action：输入框聚焦时返回 `isEnabled = false`，
/// 令 Flutter 放行按键事件给平台输入法，不吞掉空格与方向键。
class _NonEditingCallbackAction<T extends Intent> extends Action<T> {
  _NonEditingCallbackAction({required this.onInvoke});

  final VoidCallback onInvoke;

  @override
  bool isEnabled(T intent) {
    final focused = FocusManager.instance.primaryFocus;
    final editing = focused?.context
        ?.findAncestorWidgetOfExactType<EditableText>();
    return editing == null;
  }

  @override
  Object? invoke(T intent) {
    onInvoke();
    return null;
  }
}

/// 桌面端 Esc 动作：
/// - 处于中文/日文 IME 组合输入态时放行给原生输入法取消候选词；
/// - 处于普通文本编辑聚焦态时先失焦，二次按 Esc 再关闭弹窗或退出当前页。
class _EscapeCallbackAction extends Action<_EscapeIntent> {
  _EscapeCallbackAction({required this.onEscape, required this.scopeFocusNode});

  final VoidCallback onEscape;
  final FocusNode scopeFocusNode;

  EditableTextState? _focusedEditable() {
    final focused = FocusManager.instance.primaryFocus;
    return focused?.context?.findAncestorStateOfType<EditableTextState>();
  }

  @override
  bool isEnabled(_EscapeIntent intent) {
    final editable = _focusedEditable();
    if (editable != null) {
      final composing = editable.textEditingValue.composing;
      if (composing.isValid && !composing.isCollapsed) {
        return false;
      }
    }
    return true;
  }

  @override
  Object? invoke(_EscapeIntent intent) {
    final focused = FocusManager.instance.primaryFocus;
    final editable = _focusedEditable();
    if (editable != null && focused != null) {
      final enclosing = focused.enclosingScope;
      final staysInsideScope =
          enclosing != null &&
          (enclosing == scopeFocusNode ||
              enclosing.ancestors.contains(scopeFocusNode));
      focused.unfocus();
      if (!staysInsideScope) {
        scopeFocusNode.requestFocus();
      }
      return null;
    }
    onEscape();
    return null;
  }
}

class _PlayPauseIntent extends Intent {
  const _PlayPauseIntent();
}

class _NextIntent extends Intent {
  const _NextIntent();
}

class _PreviousIntent extends Intent {
  const _PreviousIntent();
}

class _EscapeIntent extends Intent {
  const _EscapeIntent();
}

class _VolumeUpIntent extends Intent {
  const _VolumeUpIntent();
}

class _VolumeDownIntent extends Intent {
  const _VolumeDownIntent();
}

class _OpenSearchIntent extends Intent {
  const _OpenSearchIntent();
}

class _OpenSettingsIntent extends Intent {
  const _OpenSettingsIntent();
}

/// 桌面主导航：三端统一的悬浮圆角胶囊 Dock。
///
/// - Windows / Linux 及 macOS 回退场景（全屏、自定义背景等）：`RepaintBoundary` +
///   `BackdropFilter` 模糊，并在播放页过场动画期间按 [transitionActive] 冻结模糊；
/// - macOS 原生模式：由底层 `NSVisualEffectView(.behindWindow)` 提供系统级毛玻璃，
///   此处跳过 Flutter `BackdropFilter` 并保留轻透润色与柔光描边。
class _KaNavigationRail extends StatelessWidget {
  const _KaNavigationRail({
    required this.currentIndex,
    required this.auth,
    required this.onTap,
    required this.onSettings,
    required this.transitionActive,
    required this.liquidGlassEnabled,
    required this.nativeGlassActive,
    this.onSearch,
  });

  static const dockKey = ValueKey<String>('desktop_floating_dock');

  final int currentIndex;
  final AuthController auth;
  final ValueChanged<int> onTap;
  final VoidCallback onSettings;
  final ValueListenable<bool> transitionActive;
  final bool liquidGlassEnabled;
  final bool nativeGlassActive;
  final VoidCallback? onSearch;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final profile = auth.profile;
    final radius = BorderRadius.circular(AppRadius.xxl);

    final borderColor = liquidGlassEnabled
        ? (isDark
              ? Colors.white.withValues(alpha: .14)
              : Colors.white.withValues(alpha: .68))
        : colorScheme.outlineVariant;

    final innerContent = Column(
      children: [
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          child: Image.asset(
            'lib/assets/logo_app.png',
            width: 42,
            height: 42,
            cacheWidth: 128,
            cacheHeight: 128,
            fit: BoxFit.cover,
          ),
        ),
        const SizedBox(height: 14),
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (onSearch != null) ...[
                  _KaRailDestination(
                    label: '搜索',
                    icon: Icons.search_rounded,
                    selectedIcon: Icons.search_rounded,
                    selected: false,
                    onTap: onSearch!,
                  ),
                  const SizedBox(height: 4),
                ],
                _KaRailDestination(
                  label: '首页',
                  icon: Icons.home_outlined,
                  selectedIcon: Icons.home_rounded,
                  selected: currentIndex == 0,
                  onTap: () => onTap(0),
                ),
                const SizedBox(height: 4),
                _KaRailDestination(
                  label: '排行榜',
                  icon: Icons.leaderboard_rounded,
                  selectedIcon: Icons.leaderboard_rounded,
                  selected: currentIndex == 1,
                  onTap: () => onTap(1),
                ),
                const SizedBox(height: 4),
                _KaRailDestination(
                  label: '电台',
                  icon: Icons.radio_rounded,
                  selectedIcon: Icons.radio_rounded,
                  selected: currentIndex == 2,
                  onTap: () => onTap(2),
                ),
                const SizedBox(height: 4),
                _KaRailDestination(
                  label: '我的',
                  icon: Icons.library_music_outlined,
                  selectedIcon: Icons.library_music_rounded,
                  selected: currentIndex == 3,
                  onTap: () => onTap(3),
                ),
                const SizedBox(height: 12),
                _KaRailDestination(
                  label: '设置',
                  icon: Icons.settings_outlined,
                  selectedIcon: Icons.settings_rounded,
                  selected: false,
                  onTap: onSettings,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Tooltip(
          message: profile?.nickname ?? 'KA Music 用户',
          child: Artwork(
            url: profile?.avatarUrl,
            size: 38,
            borderRadius: AppRadius.pill,
            icon: Icons.person_rounded,
          ),
        ),
        const SizedBox(height: 14),
      ],
    );

    return RepaintBoundary(
      key: dockKey,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: AppShadow.floating,
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: ValueListenableBuilder<bool>(
            valueListenable: transitionActive,
            builder: (context, freezeEffects, _) {
              final surfaceColor = nativeGlassActive
                  ? colorScheme.surface.withValues(alpha: isDark ? .14 : .22)
                  : (liquidGlassEnabled
                        ? colorScheme.surface.withValues(
                            alpha: freezeEffects ? .90 : (isDark ? .72 : .76),
                          )
                        : colorScheme.surfaceContainerLowest);

              final body = DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  color: surfaceColor,
                  border: Border.all(color: borderColor, width: 1.0),
                ),
                child: innerContent,
              );

              if (liquidGlassEnabled && !nativeGlassActive && !freezeEffects) {
                return BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                  child: body,
                );
              }
              return body;
            },
          ),
        ),
      ),
    );
  }
}

class _KaRailDestination extends StatelessWidget {
  const _KaRailDestination({
    required this.label,
    required this.icon,
    required this.selectedIcon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.lg),
          child: AnimatedContainer(
            duration: AppMotion.fast,
            curve: AppMotion.ease,
            width: double.infinity,
            height: 56,
            decoration: BoxDecoration(
              color: selected
                  ? colorScheme.primary.withValues(alpha: .12)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(AppRadius.lg),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  selected ? selectedIcon : icon,
                  color: selected
                      ? colorScheme.onSurface
                      : colorScheme.onSurfaceVariant,
                  size: 22,
                ),
                const SizedBox(height: 4),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: selected
                        ? colorScheme.onSurface
                        : colorScheme.onSurfaceVariant,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 移动端胶囊底栏：首页、排行榜、中央唱片、电台、我的。
class _KaBottomDock extends StatelessWidget {
  const _KaBottomDock({
    required this.currentIndex,
    required this.onTap,
    required this.player,
    required this.onOpenPlayer,
    required this.transitionActive,
  });

  final int currentIndex;
  final ValueChanged<int> onTap;
  final PlayerController player;
  final VoidCallback onOpenPlayer;
  final ValueListenable<bool> transitionActive;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.paddingOf(context).bottom;

    return RepaintBoundary(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          15,
          4,
          15,
          bottomInset > 0 ? bottomInset : 12,
        ),
        // heightFactor: 1 让底栏高度收缩到胶囊本身：作为 Scaffold 的
        // bottomNavigationBar 时高度约束是有限的最大高度，不指定
        // heightFactor 的 Center 会撑满整屏高度，导致胶囊被垂直居中。
        child: Center(
          heightFactor: 1,
          child: Container(
            height: AppLayout.mobileDockHeight,
            constraints: const BoxConstraints(maxWidth: 390),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.pill),
              boxShadow: AppShadow.floating,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.pill),
              child: ValueListenableBuilder<bool>(
                valueListenable: transitionActive,
                builder: (context, freezeEffects, _) {
                  final isLiquid = ThemeController.instance.liquidGlassEnabled;
                  final body = DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      color: colorScheme.surface.withValues(
                        alpha: isLiquid && freezeEffects
                            ? .90
                            : (isLiquid ? .76 : .98),
                      ),
                      border: Border.all(color: colorScheme.outlineVariant),
                    ),
                    child: Row(
                      children: [
                        _KaDockDestination(
                          icon: Icons.home_outlined,
                          activeIcon: Icons.home_rounded,
                          label: '首页',
                          isSelected: currentIndex == 0,
                          onTap: () => onTap(0),
                        ),
                        _KaDockDestination(
                          icon: Icons.leaderboard_rounded,
                          activeIcon: Icons.leaderboard_rounded,
                          label: '排行榜',
                          isSelected: currentIndex == 1,
                          onTap: () => onTap(1),
                        ),
                        Expanded(
                          child: _CenterPlayerDisc(
                            player: player,
                            onOpenPlayer: onOpenPlayer,
                            freezeEffects: freezeEffects,
                          ),
                        ),
                        _KaDockDestination(
                          icon: Icons.radio_rounded,
                          activeIcon: Icons.radio_rounded,
                          label: '电台',
                          isSelected: currentIndex == 2,
                          onTap: () => onTap(2),
                        ),
                        _KaDockDestination(
                          icon: Icons.library_music_outlined,
                          activeIcon: Icons.library_music_rounded,
                          label: '我的',
                          isSelected: currentIndex == 3,
                          onTap: () => onTap(3),
                        ),
                      ],
                    ),
                  );

                  if (isLiquid && !freezeEffects) {
                    return BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                      child: body,
                    );
                  }
                  return body;
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底栏中央圆形黑胶唱片封面与环形进度条控制器。
class _CenterPlayerDisc extends StatefulWidget {
  const _CenterPlayerDisc({
    required this.player,
    required this.onOpenPlayer,
    required this.freezeEffects,
  });

  final PlayerController player;
  final VoidCallback onOpenPlayer;
  final bool freezeEffects;

  @override
  State<_CenterPlayerDisc> createState() => _CenterPlayerDiscState();
}

class _CenterPlayerDiscState extends State<_CenterPlayerDisc>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _rotationController;
  late Listenable _progressListenable;
  bool _appInBackground = false;
  bool _tickerEnabled = true;

  @override
  void initState() {
    super.initState();
    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 24),
    );
    _progressListenable = Listenable.merge([
      widget.player,
      widget.player.positionNotifier,
    ]);
    widget.player.addListener(_syncRotation);
    WidgetsBinding.instance.addObserver(this);
    _syncRotation();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled != _tickerEnabled) {
      _tickerEnabled = enabled;
      _syncRotation();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInBackground = state != AppLifecycleState.resumed;
    _syncRotation();
  }

  @override
  void didUpdateWidget(covariant _CenterPlayerDisc oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_syncRotation);
      widget.player.addListener(_syncRotation);
      _progressListenable = Listenable.merge([
        widget.player,
        widget.player.positionNotifier,
      ]);
    }
    _syncRotation();
  }

  @override
  void dispose() {
    widget.player.removeListener(_syncRotation);
    WidgetsBinding.instance.removeObserver(this);
    _rotationController.dispose();
    super.dispose();
  }

  void _syncRotation() {
    if (widget.player.isPlaying &&
        !_appInBackground &&
        _tickerEnabled &&
        !widget.freezeEffects) {
      if (!_rotationController.isAnimating) {
        _rotationController.repeat();
      }
    } else if (_rotationController.isAnimating) {
      _rotationController.stop(canceled: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ListenableSelector<({bool hasSong, String? coverUrl})>(
      listenable: widget.player,
      selector: () {
        final song = widget.player.currentSong;
        return (hasSong: song != null, coverUrl: song?.coverUrl);
      },
      builder: (context, discState, _) {
        final hasSong = discState.hasSong;
        final coverUrl = discState.coverUrl;

        return RepaintBoundary(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onOpenPlayer,
            onLongPress: () {
              if (hasSong) {
                HapticFeedback.lightImpact();
                widget.player.togglePlay();
              }
            },
            child: SizedBox(
              height: 60, // 与导航栏同高：ClipRRect 会裁掉一切凸出，CD 必须在栏内居中
              child: Center(
                child: SizedBox.square(
                  dimension: 46,
                  child: Stack(
                    clipBehavior: Clip.none,
                    alignment: Alignment.center,
                    children: [
                      // 1. 外圈环形播放进度条（仅显示已播放进度弧线）
                      // 高频 position 独立订阅，避免整条底栏随进度重建；
                      // 联合 player：暂停期间新歌 duration 解析完成也能刷新。
                      TickerAwareListenableBuilder(
                        listenable: _progressListenable,
                        builder: (context, _) {
                          final position = widget.player.positionNotifier.value;
                          final durationMs =
                              widget.player.duration.inMilliseconds;
                          final positionMs = position.inMilliseconds;
                          final progress =
                              (durationMs > 0 ? (positionMs / durationMs) : 0.0)
                                  .clamp(0.0, 1.0);
                          return BadgeAwareProgressRing(
                            progress: hasSong ? progress : 0.0,
                            color: colorScheme.primary,
                            size: 46,
                          );
                        },
                      ),
                      // 2. 内部黑胶唱片/专辑封面
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: .20),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: ClipOval(
                          child: hasSong
                              ? RepaintBoundary(
                                  child: RotationTransition(
                                    turns: _rotationController,
                                    child: Stack(
                                      alignment: Alignment.center,
                                      children: [
                                        Artwork(
                                          url: coverUrl,
                                          size: 38,
                                          borderRadius: 38,
                                        ),
                                        // 唱片同心圆边缘纹理
                                        DecoratedBox(
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: Colors.white.withValues(
                                                alpha: .25,
                                              ),
                                              width: 0.8,
                                            ),
                                          ),
                                          child: const SizedBox.expand(),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : Container(
                                  color: colorScheme.primaryContainer,
                                  child: Icon(
                                    Icons.music_note_rounded,
                                    size: 20,
                                    color: colorScheme.primary,
                                  ),
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _KaDockDestination extends StatelessWidget {
  const _KaDockDestination({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.isSelected,
    required this.onTap,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectedColor = colorScheme.onSurface;
    final unselectedColor = colorScheme.onSurfaceVariant.withValues(alpha: .85);

    return Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          splashColor: colorScheme.primary.withValues(alpha: .10),
          highlightColor: colorScheme.primary.withValues(alpha: .05),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      switchInCurve: Curves.easeOut,
                      switchOutCurve: Curves.easeIn,
                      transitionBuilder: (child, anim) =>
                          FadeTransition(opacity: anim, child: child),
                      child: Icon(
                        isSelected ? activeIcon : icon,
                        key: ValueKey<bool>(isSelected),
                        color: isSelected ? selectedColor : unselectedColor,
                        size: 21,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: isSelected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: isSelected ? selectedColor : unselectedColor,
                        height: 1.1,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
