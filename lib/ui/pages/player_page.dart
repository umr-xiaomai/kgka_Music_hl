import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../adaptive_layout.dart';
import '../design_tokens.dart';
import '../widgets/crossfade_artwork.dart';
import '../widgets/status_bar_overlay.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../core/lyric_timeline.dart';
import '../../models/music_models.dart';
import '../../services/lyric_converter.dart';
import '../../services/macos_system_service.dart';
import '../widgets/audio_effects_sheet.dart';
import '../widgets/audio_quality_sheet.dart';
import '../widgets/blurred_lyric_view.dart';
import '../widgets/baked_cover_image.dart';
import '../widgets/desktop_player_bar.dart';
import '../widgets/playback_speed_sheet.dart';
import '../widgets/player_queue_view.dart';
import '../widgets/sleep_timer_sheet.dart';
import '../widgets/favorite_button.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/state_selector.dart';
import '../widgets/toast.dart';
import '../widgets/marquee_text.dart';
import '../widgets/clickable_artist_text.dart';
import 'comment_page.dart';
import 'song_detail_page.dart';
import 'desktop_lyrics_settings_page.dart';
import 'rhythm_game/rhythm_game_page.dart';

/// 首页覆盖层和独立路由共用读屏范围。macOS 转场结束后再公开播放控件。
class PlayerRouteSemantics extends StatelessWidget {
  const PlayerRouteSemantics({
    super.key,
    required this.animation,
    required this.child,
  });

  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scope = Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: child,
    );
    if (defaultTargetPlatform != TargetPlatform.macOS) return scope;
    return AnimatedBuilder(
      animation: animation,
      child: scope,
      builder: (context, child) =>
          ExcludeSemantics(excluding: !animation.isCompleted, child: child),
    );
  }
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.player,
    required this.auth,
    this.onClose,
    this.transition,
  });

  static const Key landscapeCoverKey = ValueKey('player_landscape_cover');

  final PlayerController player;
  final AuthController auth;
  final VoidCallback? onClose;
  final AnimationController? transition;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  static const _screenChannel = MethodChannel('kgka_music_hl/screen');
  Song? _currentSong;
  bool _isScreenOn = false;
  bool _isAppVisible = true;
  bool _isRouteCurrent = true;

  static bool _isLifecycleVisible(AppLifecycleState? state) {
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _isAppVisible = _isLifecycleVisible(WidgetsBinding.instance.lifecycleState);
    _currentSong = widget.player.currentSong;
    widget.player.addListener(_onPlayerStateChanged);
    _syncKeepScreenOn();
    // 不在此处调用 setPreferredOrientations：方向策略由 ThemeController 全局管理。
    // 如果这里解锁方向，即使用户在设置里没开横屏模式，旋转手机时播放页也会
    // 跟着旋转，影响竖屏体验。
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    final isCurrent = route == null || route.isCurrent;
    if (_isRouteCurrent != isCurrent) {
      _isRouteCurrent = isCurrent;
      _syncKeepScreenOn();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final visible = _isLifecycleVisible(state);
    if (_isAppVisible == visible) return;
    _isAppVisible = visible;
    _syncKeepScreenOn();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.player.removeListener(_onPlayerStateChanged);
    if (_isScreenOn) {
      unawaited(_setKeepScreenOn(false));
      _isScreenOn = false;
    }
    super.dispose();
  }

  void _syncKeepScreenOn() {
    final desired =
        widget.player.keepScreenOnEnabled && _isAppVisible && _isRouteCurrent;
    if (_isScreenOn == desired) return;
    _isScreenOn = desired;
    unawaited(_setKeepScreenOn(desired));
  }

  void _onPlayerStateChanged() {
    final newSong = widget.player.currentSong;
    _syncKeepScreenOn();
    if (!identical(_currentSong, newSong)) {
      setState(() {
        _currentSong = newSong;
      });
    }
  }

  Future<void> _setKeepScreenOn(bool enabled) async {
    try {
      await _screenChannel.invokeMethod<void>('setKeepScreenOn', enabled);
    } on MissingPluginException {
      // Non-Android targets can ignore this page-level screen setting.
    } on PlatformException {
      // Keeping playback usable is more important than failing the page open.
    }
  }

  @override
  Widget build(BuildContext context) {
    final close =
        widget.onClose ??
        () {
          final route = ModalRoute.of(context);
          if (route == null || route.isCurrent) {
            Navigator.of(context).pop();
          }
        };
    final song = _currentSong;
    final Widget body = song == null
        ? StatusBarOverlay(
            brightness: Brightness.dark,
            child: Scaffold(
              backgroundColor: Colors.black,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  const _FallbackBackground(),
                  SafeArea(
                    child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 5),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _GlassIconButton(
                              tooltip: '返回',
                              size: 40,
                              onPressed: close,
                              icon: Icons.keyboard_arrow_down_rounded,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.music_note_rounded,
                                  size: 48,
                                  color: Colors.white.withValues(alpha: .42),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  '暂无正在播放的歌曲',
                                  style: Theme.of(context).textTheme.titleMedium
                                      ?.copyWith(
                                        color: Colors.white.withValues(
                                          alpha: .72,
                                        ),
                                      ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          )
        : _PlayerBody(
            transition: widget.transition,
            player: widget.player,
            auth: widget.auth,
            song: song,
            onClose: close,
            onQueue: () => _showQueue(context),
          );
    final transition = widget.transition;
    if (transition == null) return body;
    final size = MediaQuery.sizeOf(context);
    final vertical =
        !AdaptiveLayout.isWatchSize(size) && size.height >= size.width;
    // 全窗横移时，倒放单向减速曲线会把大部分位移挤在最后几帧。
    final curve = !vertical && MacosSystemService.isMacOS
        ? Curves.easeInOutSine
        : Curves.decelerate;
    return SlideTransition(
      position: transition.drive(
        Tween<Offset>(
          begin: vertical ? const Offset(0, 1) : const Offset(1, 0),
          end: Offset.zero,
        ).chain(CurveTween(curve: curve)),
      ),
      child: RepaintBoundary(child: ClipRect(child: body)),
    );
  }

  void _showQueue(BuildContext context) {
    showPlayerQueue(context, player: widget.player, auth: widget.auth);
  }
}

class _PlayerBody extends StatefulWidget {
  const _PlayerBody({
    required this.transition,
    required this.player,
    required this.auth,
    required this.song,
    required this.onClose,
    required this.onQueue,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final VoidCallback onClose;
  final VoidCallback onQueue;
  final AnimationController? transition;

  @override
  State<_PlayerBody> createState() => _PlayerBodyState();
}

enum _DismissState { open, dragging, settling, closing }

enum _RawDragAxis { none, horizontal, vertical }

/// 网格操作项的音质副标题：一行内同时表达设置档位与服务端真实回传档位。
///
/// 网格副标题只有一行，不能照搬横屏列表版的「请求 X，实际 Y」；
/// 降级时（如请求无损只回 320K）显示 `FLAC → 320K`，
/// 一致或接口未返回码率时只显示设置档位，避免无信息量的提示挤占空间。
String _gridQualitySubtitle(PlayerController player) {
  if (player.isLocalPlaybackFile ||
      player.isPlayingDownload ||
      defaultTargetPlatform == TargetPlatform.macOS) {
    return player.playbackQualityBadge;
  }
  final badge = player.audioQuality.badge;
  final actual = player.currentActualQualityLabel;
  if (actual.isEmpty || actual == badge) return badge;
  return '$badge → $actual';
}

/// 播放页菜单的音质子标题：显示实际码率与设置档位是否一致。
String _actualQualitySubtitle(PlayerController player) {
  if (player.isLocalPlaybackFile) return '本地文件无法切换音质';
  if (player.isPlayingDownload) return '正在播放已下载文件';
  final actual = player.playbackQualityBadge;
  if (player.canRetryQuality) {
    return '已选 ${player.audioQuality.badge}，当前 $actual · 点按重试';
  }
  return player.playbackDetails;
}

class _PlayerBodyState extends State<_PlayerBody> with WidgetsBindingObserver {
  static const _posterPage = 0;
  static const _lyricPage = 1;
  static const _queuePage = 2;

  final _pageController = PageController();
  final _returnSnapshot = MacosSystemService.isMacOS
      ? SnapshotController()
      : null;
  final _posterVisible = ValueNotifier(true);
  final _lyricsVisible = ValueNotifier(false);
  final _mountLyrics = ValueNotifier(false);
  final _mountQueue = ValueNotifier(false);
  final _lyricPreferences = SharedPreferences.getInstance();
  bool _returningToCover = false;
  bool? _lastSystemUiLandscape;
  _DismissState _dismissState = _DismissState.open;
  double? _dragFraction;
  double _dragDistance = 0;
  final _activePointers = <int>{};
  ({PointerDownEvent down, VelocityTracker velocity})? _rawPointer;
  _RawDragAxis _rawDragAxis = _RawDragAxis.none;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.transition?.addStatusListener(_onTransitionStatus);
    _onTransitionStatus(widget.transition?.status);
  }

  @override
  void didUpdateWidget(covariant _PlayerBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.transition != widget.transition) {
      oldWidget.transition?.removeStatusListener(_onTransitionStatus);
      widget.transition?.addStatusListener(_onTransitionStatus);
      _onTransitionStatus(widget.transition?.status);
    }
  }

  void _onTransitionStatus(AnimationStatus? status) {
    // 收起时只平移最后一帧，避免每帧重新绘制封面和歌词。中断或结束就释放快照。
    _returnSnapshot?.allowSnapshotting = status == AnimationStatus.reverse;
    if (status == AnimationStatus.reverse ||
        status == AnimationStatus.dismissed) {
      // 系统返回或关闭按钮已开始收起，立刻作废手势，防止旧拖动写回进度或二次关闭。
      _dismissState = _DismissState.closing;
      _dragFraction = null;
      _dragDistance = 0;
    } else if (status == AnimationStatus.completed) {
      if (_dismissState != _DismissState.dragging) {
        _dismissState = _DismissState.open;
      }
    }
  }

  @override
  void didChangeMetrics() {
    // Android 下拉时也会发出同尺寸的窗口通知。只有布局尺寸变化才中断手势。
    final view = View.of(context);
    final size = view.physicalSize / view.devicePixelRatio;
    if (size == MediaQuery.sizeOf(context)) return;
    _activePointers.clear();
    _resetRawPointer();
    if (_dismissState == _DismissState.dragging ||
        _dismissState == _DismissState.settling) {
      _restoreOpenImmediately();
    }
  }

  void _restoreOpenImmediately() {
    _dragFraction = null;
    _dragDistance = 0;
    final transition = widget.transition;
    if (transition == null) {
      _dismissState = _DismissState.open;
      return;
    }
    if (transition.status == AnimationStatus.reverse ||
        transition.status == AnimationStatus.dismissed) {
      _dismissState = _DismissState.closing;
      return;
    }
    _dismissState = _DismissState.open;
    if (transition.value != 1.0) {
      transition.value = 1.0;
    }
  }

  void _requestClose() {
    if (_dismissState == _DismissState.closing) return;
    _dismissState = _DismissState.closing;
    _dragFraction = null;
    _dragDistance = 0;
    widget.onClose();
  }

  void _goToPage(int page) {
    if (!_pageController.hasClients) return;
    if (page == _queuePage) _mountQueue.value = true;
    unawaited(
      _pageController.animateToPage(
        page,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.transition?.removeStatusListener(_onTransitionStatus);
    if (_dismissState == _DismissState.dragging ||
        _dismissState == _DismissState.settling) {
      _restoreOpenImmediately();
    }
    _pageController.dispose();
    _posterVisible.dispose();
    _lyricsVisible.dispose();
    _mountLyrics.dispose();
    _mountQueue.dispose();
    _returnSnapshot?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    if (size.height < 150 || size.width < 150) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: SizedBox.shrink(),
      );
    }
    final landscape = size.width > size.height;
    _syncSystemUi(landscape);
    // 横屏（普通横屏与车机模式）统一使用左封面右歌词的分栏布局。
    // 手表等极小屏（shortestSide < 300dp）：一屏放不下全部内容，
    // 播放页需要切换成"纵向可滚动 + 压缩尺寸"的布局。
    final isWatch = AdaptiveLayout.isWatchSize(size);

    final content = _buildContent(landscape, isWatch);
    if (isWatch || landscape) {
      if (_dismissState == _DismissState.dragging ||
          _dismissState == _DismissState.settling) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _restoreOpenImmediately();
        });
      }
      if (_returnSnapshot != null && widget.transition != null) {
        return SnapshotWidget(
          controller: _returnSnapshot,
          mode: SnapshotMode.permissive,
          autoresize: true,
          child: content,
        );
      }
      return content;
    }
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _handleRawPointerDown,
      onPointerMove: _handleRawPointerMove,
      onPointerUp: _finishRawPointer,
      onPointerCancel: _finishRawPointer,
      child: content,
    );
  }

  void _handleRawPointerDown(PointerDownEvent event) {
    // 第二指落下即取消下拉，所有手指离开后才接收下一次单指手势。
    _activePointers.add(event.pointer);
    if (_activePointers.length > 1) {
      _cancelDrag();
      _resetRawPointer();
      return;
    }
    if (event.buttons != kPrimaryButton || !_pageController.hasClients) return;
    // 按落指时的页判断。空白处的 PageView 可能在越过 slop 前就开始横移。
    final page = _pageController.page;
    if (page == null || page.round() != _posterPage) return;
    if (page > 0) {
      if (!_returningToCover) return;
      // 与 PageView 的当前页判定一致，但仍露出的歌词部分只用于滚动歌词。
      final position = _pageController.position;
      final x = event.localPosition.dx - MediaQuery.paddingOf(context).left;
      final onLyrics = position.axisDirection == AxisDirection.right
          ? x >= position.viewportDimension - position.pixels
          : x < position.pixels;
      if (onLyrics) return;
    }
    _rawPointer = (
      down: event,
      velocity: VelocityTracker.withKind(event.kind)
        ..addPosition(event.timeStamp, event.position),
    );
  }

  void _handleRawPointerMove(PointerMoveEvent event) {
    final raw = _rawPointer;
    if (raw == null ||
        raw.down.pointer != event.pointer ||
        _rawDragAxis == _RawDragAxis.horizontal) {
      return;
    }
    raw.velocity.addPosition(event.timeStamp, event.position);
    if (_rawDragAxis == _RawDragAxis.none) {
      final offset = event.position - raw.down.position;
      final slop = computeHitSlop(
        event.kind,
        MediaQuery.gestureSettingsOf(context),
      );
      if (offset.distance < slop) return;
      _rawDragAxis = offset.dy.abs() > offset.dx.abs()
          ? _RawDragAxis.vertical
          : _RawDragAxis.horizontal;
      if (_rawDragAxis == _RawDragAxis.vertical) _startDrag();
      return;
    }
    if (_dismissState == _DismissState.dragging) {
      _stopPageDrag();
      _updateDrag(event.delta.dy);
    }
  }

  void _finishRawPointer(PointerEvent event) {
    _activePointers.remove(event.pointer);
    final raw = _rawPointer;
    if (raw == null || raw.down.pointer != event.pointer) return;
    _resetRawPointer();
    if (_dismissState == _DismissState.dragging) {
      if (event is PointerUpEvent) {
        _stopPageDrag();
        _endDrag(raw.velocity.getVelocity().pixelsPerSecond.dy);
      } else {
        _cancelDrag();
      }
    }
  }

  void _resetRawPointer() {
    _rawPointer = null;
    _rawDragAxis = _RawDragAxis.none;
  }

  // Listener 不参与手势竞技场。封面点击被判定为拖动后，PageView 仍可能
  // 拿到横拖。下一次移动或松手前终止它，避免同时横移或松手后惯性翻页。
  void _stopPageDrag() {
    if (!_pageController.hasClients) return;
    final position = _pageController.position;
    if (position.isScrollingNotifier.value || position.pixels != 0) {
      _pageController.jumpToPage(_posterPage);
    }
  }

  void _startDrag() {
    final transition = widget.transition;
    final canInterruptEntry =
        transition != null &&
        transition.status == AnimationStatus.forward &&
        transition.value > 0 &&
        transition.value < 1;
    if (_dismissState != _DismissState.open && !canInterruptEntry) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    var visualFraction = 0.0;
    if (transition != null) {
      if (canInterruptEntry) {
        // 竖屏入场使用 Curves.decelerate。当前视觉下移量为 (1 - t)²，
        // 停止动画后以该实际位置作为本次手势的起点，避免接管时跳动。
        visualFraction = math.pow(1 - transition.value, 2).toDouble();
        transition.stop(canceled: false);
      } else if (!transition.isCompleted) {
        return;
      }
    }
    _stopPageDrag();
    _dismissState = _DismissState.dragging;
    _dragFraction = visualFraction.clamp(0.0, 1.0);
    _dragDistance = 0;
  }

  void _updateDrag(double dy) {
    if (_dismissState != _DismissState.dragging || _dragFraction == null) {
      return;
    }
    final transition = widget.transition;
    if (transition != null &&
        (transition.status == AnimationStatus.reverse ||
            transition.status == AnimationStatus.dismissed)) {
      _dismissState = _DismissState.closing;
      _dragFraction = null;
      return;
    }
    final fraction = (_dragFraction! + dy / MediaQuery.sizeOf(context).height)
        .clamp(0.0, 1.0);
    _dragFraction = fraction;
    _dragDistance += dy;
    // decelerate 的剩余位移为 (1-t)²，反算进度让位移严格跟手。
    // 未松手前不让路由进入 dismissed 状态。
    transition?.value = math.max(.001, 1 - math.sqrt(fraction));
  }

  void _cancelDrag() {
    if (_dismissState != _DismissState.dragging) return;
    _stopPageDrag();
    _dragFraction = null;
    _dragDistance = 0;
    final transition = widget.transition;
    if (transition == null) {
      _dismissState = _DismissState.open;
      return;
    }
    if (transition.status == AnimationStatus.reverse ||
        transition.status == AnimationStatus.dismissed) {
      _dismissState = _DismissState.closing;
      return;
    }
    _dismissState = _DismissState.settling;
    transition.animateTo(1, duration: const Duration(milliseconds: 190)).then((
      _,
    ) {
      if (mounted &&
          _dismissState == _DismissState.settling &&
          transition.isCompleted) {
        _dismissState = _DismissState.open;
      }
    });
  }

  void _endDrag(double velocity) {
    if (_dismissState != _DismissState.dragging) return;
    final fraction = _dragFraction;
    if (fraction == null) {
      _dismissState = _DismissState.open;
      return;
    }
    final addedFraction = (_dragDistance / MediaQuery.sizeOf(context).height)
        .clamp(0.0, 1.0);
    if (addedFraction >= .18 || (addedFraction > .025 && velocity > 750)) {
      _requestClose();
    } else {
      _cancelDrag();
    }
  }

  Widget _buildContent(bool isSplitLayout, bool isWatch) {
    return StatusBarOverlay(
      brightness: Brightness.dark,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            ArtworkBackground(song: widget.song),
            if (isSplitLayout &&
                !kIsWeb &&
                defaultTargetPlatform == TargetPlatform.macOS)
              const Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0x0A090C12), Color(0x4A090C12)],
                    ),
                  ),
                ),
              ),
            SafeArea(
              // 横屏时同样需要处理顶部状态栏和底部系统导航栏（如车机空调控制栏）的遮挡。
              // 竖屏已由外层 Scaffold 处理，这里对所有方向统一保留 SafeArea。
              child: Column(
                children: [
                  if (!isSplitLayout)
                    _TopBar(
                      player: widget.player,
                      auth: widget.auth,
                      song: widget.song,
                      onClose: _requestClose,
                      onArtistTap: _openArtist,
                      compact: isWatch,
                    ),
                  Expanded(
                    child: isSplitLayout
                        ? _LandscapePlayerContent(
                            player: widget.player,
                            auth: widget.auth,
                            song: widget.song,
                            onClose: _requestClose,
                            onQueue: widget.onQueue,
                            onArtistTap: _openArtist,
                          )
                        : NotificationListener<ScrollNotification>(
                            onNotification: _handlePageScrollNotification,
                            child: PageView(
                              controller: _pageController,
                              allowImplicitScrolling: true,
                              onPageChanged: (page) =>
                                  _showPagesThrough(page.toDouble()),
                              children: [
                                ValueListenableBuilder<bool>(
                                  key: const PageStorageKey(
                                    'poster-player-page',
                                  ),
                                  valueListenable: _posterVisible,
                                  builder: (context, visible, _) =>
                                      _PosterPlayerPage(
                                        key: const PageStorageKey(
                                          'poster-player-page-content',
                                        ),
                                        player: widget.player,
                                        song: widget.song,
                                        onQueue: () => _goToPage(_queuePage),
                                        isPageVisible: visible,
                                        isWatch: isWatch,
                                      ),
                                ),
                                FutureBuilder<SharedPreferences>(
                                  key: const PageStorageKey(
                                    'lyric-player-page',
                                  ),
                                  future: _lyricPreferences,
                                  builder: (context, snapshot) =>
                                      ValueListenableBuilder(
                                        valueListenable: _mountLyrics,
                                        builder: (context, mount, _) {
                                          if (!mount ||
                                              snapshot.connectionState !=
                                                  ConnectionState.done) {
                                            return const SizedBox.expand();
                                          }
                                          return ValueListenableBuilder<bool>(
                                            valueListenable: _lyricsVisible,
                                            builder: (context, visible, _) =>
                                                _LyricPlayerPage(
                                                  key: const PageStorageKey(
                                                    'lyric-player-page-content',
                                                  ),
                                                  player: widget.player,
                                                  song: widget.song,
                                                  isPageVisible: visible,
                                                  isWatch: isWatch,
                                                ),
                                          );
                                        },
                                      ),
                                ),
                                ValueListenableBuilder(
                                  key: const PageStorageKey(
                                    'player-queue-page',
                                  ),
                                  valueListenable: _mountQueue,
                                  builder: (context, mount, _) {
                                    if (!mount) return const SizedBox.expand();
                                    return Theme(
                                      data: ThemeData.dark(useMaterial3: true),
                                      child: Material(
                                        color: Colors.transparent,
                                        child: PlayerQueueView(
                                          player: widget.player,
                                          auth: widget.auth,
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _syncSystemUi(bool landscape) {
    if (_lastSystemUiLandscape == landscape) {
      return;
    }
    _lastSystemUiLandscape = landscape;
    // 仅在 Android 上保持沉浸式全屏；iOS 上重置 SystemUiMode 会污染状态栏前景色，
    // 由本页的 StatusBarOverlay（及全局 _SystemUiOverlay）负责状态栏样式。
    if (!kIsWeb && Platform.isAndroid) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      });
    }
  }

  bool _handlePageScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.horizontal) {
      return false;
    }

    if (notification is ScrollUpdateNotification) {
      _returningToCover = (notification.scrollDelta ?? 0) < 0;
      final page = _pageController.page;
      if (page == null) return false;
      _showPagesThrough(page);
      final posterVisible = page < _lyricPage;
      final lyricsVisible = page > _posterPage && page < _queuePage;
      _posterVisible.value = posterVisible;
      _lyricsVisible.value = lyricsVisible;
    }
    return false;
  }

  // PageView 会预取相邻一页。横滑只唤醒即将露出的内容，不重建整个播放器。
  void _showPagesThrough(double page) {
    if (page > _posterPage + .05) _mountLyrics.value = true;
    if (page > _lyricPage + .05) _mountQueue.value = true;
  }

  Future<void> _openArtist(Song song) async {
    await openArtistDetail(
      context: context,
      api: widget.player.api,
      auth: widget.auth,
      player: widget.player,
      song: song,
    );
  }
}

const _lyricDisplayModeKey = 'settings.lyric_display_mode';

enum _LyricDisplayMode {
  lyricsWithTranslation,
  lyricsOnly,
  lyricsWithRomanization,
}

_LyricDisplayMode _parseLyricDisplayMode(String? raw) {
  for (final mode in _LyricDisplayMode.values) {
    if (mode.name == raw) return mode;
  }
  return _LyricDisplayMode.lyricsWithTranslation;
}

/// 根据当前歌曲实际具备的音轨计算本次生效的显示模式，不覆写用户的偏好设置。
_LyricDisplayMode _resolveLyricDisplayMode(
  List<LyricLine> lyrics,
  _LyricDisplayMode preferred,
) {
  final availableModes = _availableLyricDisplayModes(lyrics);
  if (availableModes.isEmpty) {
    return _LyricDisplayMode.lyricsOnly;
  }
  if (availableModes.contains(preferred)) {
    return preferred;
  }
  return _LyricDisplayMode.lyricsOnly;
}

List<_LyricDisplayMode> _availableLyricDisplayModes(List<LyricLine> lyrics) {
  if (lyrics.isEmpty) {
    return const [];
  }

  final modes = <_LyricDisplayMode>[];
  final hasTranslation = lyrics.any(
    (line) => line.translation != null && line.translation!.isNotEmpty,
  );
  final hasRomanization = lyrics.any(
    (line) => line.romanization != null && line.romanization!.isNotEmpty,
  );

  if (hasTranslation) {
    modes.add(_LyricDisplayMode.lyricsWithTranslation);
  }
  modes.add(_LyricDisplayMode.lyricsOnly);
  if (hasRomanization) {
    modes.add(_LyricDisplayMode.lyricsWithRomanization);
  }
  return modes;
}

String _lyricDisplayModeLabel(_LyricDisplayMode mode) {
  return switch (mode) {
    _LyricDisplayMode.lyricsWithTranslation => '歌词 + 翻译',
    _LyricDisplayMode.lyricsWithRomanization => '歌词 + 音译',
    _LyricDisplayMode.lyricsOnly => '仅歌词',
  };
}

double get _backgroundBlur =>
    ThemeController.maybeInstance?.playerBackgroundBlur ??
    ThemeController.defaultPlayerBackgroundBlur;

// 大图首帧就绪前，前景复用背景解码的原图。主题变化时两层一起更新。
int _coverPreviewPixels() => _backgroundBlur > 0 ? 360 : 720;

/// 新旧封面各自保留烘焙结果，背景和前景使用相同的过渡规则。
class ArtworkBackground extends StatelessWidget {
  const ArtworkBackground({super.key, required this.song});

  final Song song;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ExcludeSemantics(
        child: Stack(
          fit: StackFit.expand,
          children: [
            const _FallbackBackground(),
            ArtworkTransition(
              song: song,
              fit: StackFit.expand,
              builder: (url) => _BakedBackgroundLayer(url: url),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0, .16, .4, .72, 1],
                  colors: [
                    Color(0x55090C12),
                    Color(0x4D090C12),
                    Color(0x29090C12),
                    Color(0x51090C12),
                    Color(0x6B090C12),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BakedBackgroundLayer extends StatelessWidget {
  const _BakedBackgroundLayer({required this.url});

  final String? url;

  @override
  Widget build(BuildContext context) {
    final coverUrl = url;
    if (coverUrl == null || coverUrl.isEmpty) return const SizedBox.shrink();
    final blur = _backgroundBlur;
    final maxDimension = MediaQuery.sizeOf(context).longestSide;
    final decodeSize = _coverPreviewPixels();
    // 屏幕上的逻辑像素换算为烘焙图像的像素。
    final sigma = maxDimension > 0 ? blur * decodeSize / maxDimension : 0.0;
    // 桌面连续拖动窗口时，半像素内的变化复用同一张背景。
    final bakeSigma = AdaptiveLayout.isDesktop && sigma > 0
        ? math.max(0.5, (sigma * 2).round() / 2)
        : sigma;
    return ClipRect(
      child: BakedCoverImage(
        url: coverUrl,
        decodeWidth: decodeSize,
        decodeHeight: decodeSize,
        blurSigma: bakeSigma,
        // 保留封面色彩，并抬高暗部亮度。
        // dart format off
        colorFilter: const ColorFilter.matrix([
          .70, -.20, -.02, 0, 46,
          -.06, .56, -.02, 0, 46,
          -.06, -.20, .74, 0, 46,
          0, 0, 0, 1, 0,
        ]),
        // dart format on
        filterQuality: blur > 0 ? FilterQuality.low : FilterQuality.medium,
      ),
    );
  }
}

class _FallbackBackground extends StatelessWidget {
  const _FallbackBackground();

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.lerp(const Color(0xFF414852), accent, .26)!,
            Color.lerp(const Color(0xFF293440), accent, .16)!,
            const Color(0xFF222832),
          ],
        ),
      ),
    );
  }
}

class _LandscapePlayerContent extends StatelessWidget {
  const _LandscapePlayerContent({
    required this.player,
    required this.auth,
    required this.song,
    required this.onClose,
    required this.onQueue,
    required this.onArtistTap,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final VoidCallback onClose;
  final VoidCallback onQueue;
  final ValueChanged<Song> onArtistTap;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 350;
        // 原生窗口最窄为 840。嵌入更窄的容器时沿用紧凑横屏布局。
        final mac =
            !kIsWeb &&
            defaultTargetPlatform == TargetPlatform.macOS &&
            constraints.maxWidth >= 800;
        final header = _LandscapeHeader(
          player: player,
          auth: auth,
          song: song,
          onClose: onClose,
          compact: compact,
          trackInfo: _trackInfo(context, compact: compact, mac: mac),
        );
        if (mac) {
          return _buildMacPlayer(header, constraints);
        }
        return Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 14 : 24,
            compact ? 4 : 10,
            compact ? 16 : 30,
            compact ? 24 : 36,
          ),
          child: Column(
            children: [
              header,
              SizedBox(height: compact ? 2 : 10),
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      flex: 9,
                      child: _LandscapeArtworkShowcase(
                        player: player,
                        song: song,
                        compact: compact,
                      ),
                    ),
                    SizedBox(width: compact ? 18 : 34),
                    Expanded(
                      flex: 12,
                      child: _LandscapeRightPanel(
                        player: player,
                        auth: auth,
                        onQueue: onQueue,
                        compact: compact,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _trackInfo(
    BuildContext context, {
    required bool compact,
    required bool mac,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MarqueeText(
          text: song.title,
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
            color: Colors.white.withValues(alpha: .96),
            fontSize: mac ? 18 : (compact ? 14 : 16),
            fontWeight: FontWeight.w700,
          ),
        ),
        if (!compact)
          ClickableArtistText(
            song: song,
            api: player.api,
            auth: auth,
            player: player,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              fontSize: mac ? 13 : null,
              color: Colors.white.withValues(alpha: mac ? .72 : .58),
              fontWeight: FontWeight.w500,
            ),
          ),
      ],
    );
  }

  Widget _buildMacPlayer(Widget header, BoxConstraints constraints) {
    final inset = (constraints.maxWidth * .035).clamp(24.0, 52.0);
    final gap = (constraints.maxWidth * .05).clamp(36.0, 76.0);

    // 唱句与封面使用同一块高度。底栏内容变化不影响两者的中线。
    Widget content(Widget lyrics) => ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: math.min(1320, constraints.maxHeight * 1.9),
      ),
      // 歌词右边预留选句时间按钮，封面侧留出相应的阅读边距。
      child: Padding(
        padding: EdgeInsets.only(left: inset),
        child: Row(
          children: [
            Expanded(
              flex: 9,
              child: _LandscapeArtworkShowcase(
                player: player,
                song: song,
                compact: false,
              ),
            ),
            SizedBox(width: gap),
            Expanded(flex: 11, child: lyrics),
          ],
        ),
      ),
    );

    Widget footer(Widget? tools) => Row(
      children: [
        const Spacer(),
        _Controls(
          player: player,
          bright: true,
          onQueue: onQueue,
          compactOverride: true,
        ),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (tools != null) ...[tools, const SizedBox(width: 12)],
                _CommentEntry(player: player, song: song),
              ],
            ),
          ),
        ),
      ],
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(inset, 8, inset, 26),
      child: Column(
        children: [
          header,
          const SizedBox(height: 8),
          Expanded(
            child: _LandscapeLyricPanel(
              player: player,
              songHash: song.hash,
              lyrics: player.lyrics,
              compact: false,
              layoutBuilder: (lyrics, tools) => Column(
                children: [
                  Expanded(child: content(lyrics)),
                  const SizedBox(height: 18),
                  _Progress(player: player, bright: true, inlineTimes: true),
                  const SizedBox(height: 10),
                  footer(tools),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LandscapeHeader extends StatelessWidget {
  const _LandscapeHeader({
    required this.player,
    required this.auth,
    required this.song,
    required this.onClose,
    required this.compact,
    required this.trackInfo,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final VoidCallback onClose;
  final bool compact;
  final Widget trackInfo;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: compact ? 40 : 48),
      child: Row(
        children: [
          _LandscapeHeaderButton(
            tooltip: '返回',
            size: compact ? 36 : 42,
            iconSize: compact ? 20 : 22,
            onPressed: onClose,
            icon: Icons.keyboard_arrow_left_rounded,
          ),
          SizedBox(width: compact ? 10 : 18),
          Expanded(child: trackInfo),
          if (AdaptiveLayout.isDesktop) ...[
            DesktopVolumeButton(
              player: player,
              size: compact ? 36 : 42,
              iconSize: compact ? 20 : 22,
            ),
            SizedBox(width: compact ? 6 : 8),
          ],
          ListenableSelector<({bool liked, bool enabled})>(
            listenable: auth,
            selector: () => (
              liked: auth.isLiked(song),
              enabled:
                  FavoriteAction.canToggle(song) && !auth.isLikePending(song),
            ),
            builder: (context, fav, _) => _LandscapeHeaderButton(
              tooltip: fav.liked ? '取消收藏' : '收藏',
              size: compact ? 36 : 42,
              iconSize: compact ? 20 : 22,
              onPressed: fav.enabled
                  ? () => FavoriteAction.toggle(context, auth, song)
                  : null,
              iconColor: fav.liked ? Colors.redAccent : Colors.white,
              icon: fav.liked
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
            ),
          ),
          SizedBox(width: compact ? 6 : 8),
          _LandscapeHeaderButton(
            tooltip: '更多',
            size: compact ? 36 : 42,
            iconSize: compact ? 20 : 22,
            onPressed: () => _showMoreSheet(context),
            icon: Icons.more_horiz_rounded,
          ),
        ],
      ),
    );
  }

  void _showMoreSheet(BuildContext context) {
    final isCarMode = ThemeController.instance.carModeEnabled;
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    showSongActionSheet(
      context: context,
      song: song,
      actions: [
        SongSheetAction(
          icon: Icons.speed_rounded,
          title: '倍速播放',
          subtitle: player.playbackSpeedLabel,
          onTap: () => showPlaybackSpeedSheet(context: context, player: player),
        ),
        SongSheetAction(
          icon: Icons.high_quality_rounded,
          title: '音质：${player.playbackQualityLabel}',
          subtitle: _actualQualitySubtitle(player),
          onTap: () => showPlaybackQualityPicker(context, player),
        ),
        SongSheetAction(
          icon: Icons.auto_awesome_rounded,
          title: '试听高潮',
          subtitle: '播放歌曲高潮片段',
          onTap: () async {
            if (!player.isClimaxSupported) {
              Toast.error(
                player.currentSong?.source == SongSource.netease
                    ? '网易云歌曲暂不支持高潮片段'
                    : '这首歌暂不支持高潮片段',
              );
              return;
            }
            final ok = await player.playClimaxPreview();
            if (!ok) Toast.error('暂无高潮片段');
          },
        ),
        if (player.isAudioEffectsSupported)
          SongSheetAction(
            icon: Icons.graphic_eq_rounded,
            title: '音效',
            subtitle: player.audioEffectsLabel,
            onTap: () =>
                showAudioEffectsSheet(context: context, player: player),
          ),
        if (!isCarMode)
          SongSheetAction(
            icon: Icons.info_outline_rounded,
            title: '详细信息',
            subtitle: '专辑、发行年份、时长、音源',
            onTap: () => openSongDetailPage(
              context,
              song,
              api: player.api,
              auth: auth,
              player: player,
            ),
          ),
        if (!isCarMode && supportsComments(song))
          SongSheetAction(
            icon: Icons.comment_outlined,
            title: '查看评论',
            subtitle: '热门 / 最新、楼层回复',
            onTap: () => openCommentPage(context, song),
          ),
        if (song.source == SongSource.kugou)
          SongSheetAction(
            icon: Icons.playlist_add_rounded,
            title: '添加到歌单',
            onTap: () => showAddToPlaylistSheet(
              context: context,
              auth: auth,
              song: song,
            ),
          ),
        SongSheetAction(
          icon: Icons.bedtime_rounded,
          title: '定时播放',
          subtitle: player.isSleepTimerActive
              ? '剩余 ${_formatSleepRemaining(player.sleepTimerRemaining)}'
              : player.isSleepFinishCurrentSong
              ? '播完歌曲后停止'
              : null,
          onTap: () => showSleepTimerSheet(context: context, player: player),
        ),
        if (!isCarMode && player.playerGameEnabled)
          SongSheetAction(
            icon: Icons.sports_esports_rounded,
            title: '进入音乐游戏',
            subtitle: '伴随当前歌曲开始节奏挑战',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => RhythmGamePage(player: player),
              ),
            ),
          ),
        if (!isCarMode)
          SongSheetAction(
            icon: Icons.sports_esports_outlined,
            title: '播放页音乐游戏',
            subtitle: player.playerGameEnabled ? '已开启（点击隐藏）' : '已关闭（点击开启）',
            onTap: () async {
              final next = !player.playerGameEnabled;
              await player.setPlayerGameEnabled(next);
              Toast.info(next ? '已开启播放页音乐游戏入口' : '已隐藏播放页音乐游戏入口');
            },
          ),
        if (player.isDesktopLyricsSupported) ...[
          SongSheetAction(
            icon: player.desktopLyricsEnabled
                ? Icons.lyrics_rounded
                : Icons.lyrics_outlined,
            title: isMac ? '状态栏歌词' : '桌面歌词',
            subtitle: player.desktopLyricsEnabled ? '已开启' : '已关闭',
            onTap: () async {
              // 操作面板已关闭，不能再 pop 承载播放器的页面。
              await player.setDesktopLyricsEnabled(
                !player.desktopLyricsEnabled,
              );
            },
          ),
          if (player.desktopLyricsEnabled &&
              player.isDesktopLyricsStyleSupported)
            SongSheetAction(
              icon: Icons.tune_rounded,
              title: '歌词设置',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => DesktopLyricsSettingsPage(player: player),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _LandscapeHeaderButton extends StatelessWidget {
  const _LandscapeHeaderButton({
    required this.tooltip,
    required this.size,
    required this.iconSize,
    required this.onPressed,
    required this.icon,
    this.iconColor = Colors.white,
  });

  final String tooltip;
  final double size;
  final double iconSize;
  final VoidCallback? onPressed;
  final IconData icon;
  final Color iconColor;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: .075),
        shape: CircleBorder(
          side: BorderSide(color: Colors.white.withValues(alpha: .13)),
        ),
        clipBehavior: Clip.antiAlias,
        child: SizedBox.square(
          dimension: size,
          child: IconButton(
            iconSize: iconSize,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints.tightFor(width: size, height: size),
            onPressed: onPressed,
            icon: Icon(
              icon,
              color: onPressed == null
                  ? iconColor.withValues(alpha: .4)
                  : iconColor,
            ),
          ),
        ),
      ),
    );
  }
}

class _LandscapeArtworkShowcase extends StatefulWidget {
  const _LandscapeArtworkShowcase({
    required this.player,
    required this.song,
    required this.compact,
  });

  final PlayerController player;
  final Song song;
  final bool compact;

  @override
  State<_LandscapeArtworkShowcase> createState() =>
      _LandscapeArtworkShowcaseState();
}

class _LandscapeArtworkShowcaseState extends State<_LandscapeArtworkShowcase> {
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragEnd: (details) {
        final velocity = details.primaryVelocity ?? 0.0;
        if (velocity < -200) {
          widget.player.next();
        } else if (velocity > 200) {
          widget.player.previous();
        }
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final available = math.min(
            constraints.maxWidth,
            constraints.maxHeight,
          );
          final coverSize = (available * (widget.compact ? .82 : .9))
              .clamp(
                140.0,
                !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS
                    ? 480.0
                    : 360.0,
              )
              .toDouble();

          return Center(
            child: RepaintBoundary(
              child: ExcludeSemantics(
                child: Container(
                  width: coverSize,
                  height: coverSize,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(
                      widget.compact ? 16 : 22,
                    ),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: .12),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0x38070C16),
                        blurRadius: 36,
                        offset: const Offset(0, 14),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(
                      widget.compact ? 15 : 21,
                    ),
                    child: CrossfadeArtwork(
                      key: PlayerPage.landscapeCoverKey,
                      song: widget.song,
                      size: double.infinity,
                      previewPixels: _coverPreviewPixels,
                      borderRadius: widget.compact ? 15 : 21,
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _LandscapeRightPanel extends StatelessWidget {
  const _LandscapeRightPanel({
    required this.player,
    required this.auth,
    required this.onQueue,
    required this.compact,
  });

  final PlayerController player;
  final AuthController auth;
  final VoidCallback onQueue;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final song = player.currentSong;
    return LayoutBuilder(
      builder: (context, constraints) {
        final veryTight = constraints.maxHeight < 250;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: _LandscapeLyricPanel(
                player: player,
                songHash: song?.hash ?? '',
                lyrics: player.lyrics,
                compact: compact || veryTight,
              ),
            ),
            if (song != null && !veryTight)
              ListenableSelector<bool>(
                listenable: ThemeController.instance,
                selector: () => ThemeController.instance.carModeEnabled,
                builder: (context, isCarMode, _) {
                  if (isCarMode) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: _CommentEntry(player: player, song: song),
                  );
                },
              ),
            SizedBox(height: veryTight ? 2 : 6),
            _Progress(player: player, bright: true, compact: true),
            SizedBox(height: veryTight ? 0 : 4),
            _Controls(
              player: player,
              bright: true,
              onQueue: onQueue,
              compactOverride: true,
              denseOverride: veryTight,
            ),
          ],
        );
      },
    );
  }
}

class _LandscapeLyricPanel extends StatefulWidget {
  const _LandscapeLyricPanel({
    required this.player,
    required this.songHash,
    required this.lyrics,
    required this.compact,
    this.layoutBuilder,
  });

  final PlayerController player;
  final String songHash;
  final List<LyricLine> lyrics;
  final bool compact;
  final Widget Function(Widget lyrics, Widget? tools)? layoutBuilder;

  @override
  State<_LandscapeLyricPanel> createState() => _LandscapeLyricPanelState();
}

// 分栏和竖屏共用定位规则。连续播放只更新进度，手动定位和补偿变化
// 则结束浏览，并让视口立即跟上新的当前行。
class _PlayerLyricController extends LyricController {
  int? _seekRevision;
  int? _offsetMs;

  // Tap-a-line jump pending flag. Never touch progress here: the
  // flag only (a) lets the switch choreography run for the jump
  // and (b) stops stopSelection scrolling back to the old line
  // before the seek lands, so the wave eases directly to the
  // tapped line.
  bool _tapJumpPending = false;
  DateTime? _tapJumpUntil;

  bool get tapJumpPending {
    if (!_tapJumpPending) return false;
    if (_tapJumpUntil != null && DateTime.now().isAfter(_tapJumpUntil!)) {
      _tapJumpPending = false;
      _tapJumpUntil = null;
      return false;
    }
    return true;
  }

  void markTapJump(Duration time) {
    final lines = lyricNotifier.value?.lines;
    if (lines != null && lines.isNotEmpty) {
      var idx = 0;
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].start <= time) idx = i;
      }
      if (idx == activeIndexNotifiter.value) {
        // 目标就是当前行时不标记跳转，同时清掉可能残留的旧 pending。
        clearTapJump();
        return;
      }
    }
    _tapJumpPending = true;
    _tapJumpUntil = DateTime.now().add(const Duration(milliseconds: 2500));
  }

  void clearTapJump() {
    _tapJumpPending = false;
    _tapJumpUntil = null;
  }

  // Visibility snap: while the lyric page is off-screen the ticker
  // is stopped, so the active index goes stale. On entry the
  // progress sync jumps it straight to the current line; mark that
  // one synchronous change so the view lands at the anchor instead
  // of animated-scrolling through every line in between.
  bool _snapPending = false;
  bool get snapPending => _snapPending;
  void markSnap() => _snapPending = true;
  void clearSnap() => _snapPending = false;

  void resetForEmptyLyrics() {
    // 视图卸载后就收不到新歌词的重置事件了，先取消浏览并清掉旧曲行号。
    stopSelection();
    selectedIndexNotifier.value = 0;
  }

  void syncPosition(PlayerController player) {
    setProgress(player.lyricPosition);
    final jump =
        player.isScrubbing ||
        _seekRevision != player.seekRevision ||
        _offsetMs != player.lyricOffsetMs;
    _seekRevision = player.seekRevision;
    _offsetMs = player.lyricOffsetMs;
    if (jump) stopSelection();
  }
}

LyricScrollAnimationConfig _macLyricScrollAnimationBuilder(double _) =>
    LyricScrollAnimationConfig(
      duration: const Duration(milliseconds: 110),
      curve: Curves.easeOutCubic,
    );

LyricStyle _playbackLyricStyle(LyricStyle style) {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return style;
  // 不再让上一句的淡出和当前句的渐显遮住实时逐字进度。
  return style.copyWith(
    enableSwitchAnimation: false,
    switchEnterDuration: Duration.zero,
    switchExitDuration: Duration.zero,
    scrollAnimationBuilder: _macLyricScrollAnimationBuilder,
  );
}

class _LandscapeLyricPanelState extends State<_LandscapeLyricPanel>
    with SingleTickerProviderStateMixin {
  static const _lyricScaleKey = 'settings.lyric_scale';

  late final _PlayerLyricController _lyricController;
  late final Ticker _ticker;
  late bool _playing;
  final _selectedCenter = ValueNotifier<double?>(null);
  bool get _useBlurredLandscapeView =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// 已加载歌词的快照：用于区分"歌词为空但准备中"与"歌词为空且加载完成"。
  List<LyricLine> _loadedLyrics = const [];

  /// 上次的准备状态快照：isPreparing 变化时也要刷新（"正在准备音乐..."->"暂无歌词"）。
  bool _lastPreparing = false;
  double _lyricScale = 1.0;
  _LyricDisplayMode _preferredDisplayMode =
      _LyricDisplayMode.lyricsWithTranslation;
  bool _userChangedScale = false;
  bool _userChangedDisplayMode = false;

  @override
  void initState() {
    super.initState();
    _playing = widget.player.isPlaying;
    _loadedLyrics = widget.lyrics;
    _lastPreparing = widget.player.isPreparing;
    _loadLyricPreferences();
    _lyricController = _PlayerLyricController();
    _lyricController.setOnTapLineCallback(_jumpToLine);
    if (!_useBlurredLandscapeView) {
      _lyricController.isSelectingNotifier.addListener(_syncTicker);
    }
    // 横屏分栏布局下，歌词并非由父级 rebuild 传入（_PlayerPage 仅在
    // currentSong 变化时 setState），切歌后 isPreparing/lyrics 的后续变化
    // 必须由本组件自己监听 player，否则歌词会一直卡在"正在准备音乐..."。
    widget.player.addListener(_onPlayerChanged);
    widget.player.positionNotifier.addListener(_onScrubPositionChanged);
    _syncLyrics();
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  Future<void> _loadLyricPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    final scale = prefs.getDouble(_lyricScaleKey) ?? 1.0;
    final preferred = _parseLyricDisplayMode(
      prefs.getString(_lyricDisplayModeKey),
    );
    setState(() {
      if (!_userChangedScale) _lyricScale = scale;
      if (!_userChangedDisplayMode) {
        _preferredDisplayMode = preferred;
        _syncLyrics();
      }
    });
  }

  Future<void> _setLyricScale(double scale) async {
    _userChangedScale = true;
    final clamped = scale.clamp(0.7, 1.6);
    setState(() => _lyricScale = clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_lyricScaleKey, clamped);
  }

  Future<void> _setPreferredDisplayMode(_LyricDisplayMode mode) async {
    _userChangedDisplayMode = true;
    setState(() {
      _preferredDisplayMode = mode;
      _syncLyrics();
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lyricDisplayModeKey, mode.name);
  }

  void _toggleDisplayMode() {
    final modes = _availableLyricDisplayModes(_loadedLyrics);
    if (modes.length <= 1) return;
    final effective = _resolveLyricDisplayMode(
      _loadedLyrics,
      _preferredDisplayMode,
    );
    final idx = modes.indexOf(effective);
    final nextIdx = idx >= 0 ? (idx + 1) % modes.length : 0;
    unawaited(_setPreferredDisplayMode(modes[nextIdx]));
  }

  @override
  void didUpdateWidget(covariant _LandscapeLyricPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onPlayerChanged);
      oldWidget.player.positionNotifier.removeListener(_onScrubPositionChanged);
      widget.player.addListener(_onPlayerChanged);
      widget.player.positionNotifier.addListener(_onScrubPositionChanged);
    }
    if (oldWidget.songHash != widget.songHash ||
        oldWidget.lyrics != widget.lyrics) {
      _loadedLyrics = widget.lyrics;
      _syncLyrics();
    }
    _syncTicker();
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerChanged);
    widget.player.positionNotifier.removeListener(_onScrubPositionChanged);
    _selectedCenter.dispose();
    _lyricController.isSelectingNotifier.removeListener(_syncTicker);
    _ticker.dispose();
    _lyricController.dispose();
    super.dispose();
  }

  void _jumpToLine(Duration time) {
    _lyricController.markTapJump(time);
    _lyricController.stopSelection();
    unawaited(widget.player.seek(widget.player.lyricSeekTarget(time)));
  }

  /// player 状态变化（切歌/加载完成/歌词到达）时自动刷新，不依赖父级 rebuild。
  void _onPlayerChanged() {
    if (!mounted) return;
    final incoming = widget.player.lyrics;
    final lyricsChanged =
        !identical(incoming, _loadedLyrics) &&
        !listEquals(incoming, _loadedLyrics);
    final changed =
        lyricsChanged || _lastPreparing != widget.player.isPreparing;
    if (changed ||
        (_useBlurredLandscapeView && _playing != widget.player.isPlaying)) {
      setState(() {
        _playing = widget.player.isPlaying;
        if (changed) {
          _loadedLyrics = lyricsChanged ? incoming : _loadedLyrics;
          _lastPreparing = widget.player.isPreparing;
          _syncLyrics();
        }
      });
    }
    _syncTicker();
  }

  void _onScrubPositionChanged() {
    if (!mounted || !_useBlurredLandscapeView || !widget.player.isScrubbing) {
      return;
    }
    if (_loadedLyrics.isNotEmpty) {
      _lyricController.syncPosition(widget.player);
    }
  }

  void _syncLyrics() {
    final lyrics = _loadedLyrics;
    if (lyrics.isEmpty) {
      _lyricController.resetForEmptyLyrics();
    } else {
      final mode = _resolveLyricDisplayMode(lyrics, _preferredDisplayMode);
      final model = convertToFlutterLyricModel(
        lyrics,
        showTranslation: mode == _LyricDisplayMode.lyricsWithTranslation,
        showRomanization: mode == _LyricDisplayMode.lyricsWithRomanization,
      );
      _lyricController.loadLyricModel(model);
    }
  }

  void _syncTicker() {
    final player = widget.player;
    if (_loadedLyrics.isNotEmpty &&
        (_useBlurredLandscapeView || !player.isScrubbing)) {
      _lyricController.syncPosition(player);
    }
    final shouldTick =
        widget.player.isPlaying &&
        _loadedLyrics.isNotEmpty &&
        !widget.player.isScrubbing &&
        // 浏览歌词时只固定视口，实际播放行和逐字高亮继续按音频时间更新。
        (_useBlurredLandscapeView ||
            !_lyricController.isSelectingNotifier.value);
    if (shouldTick && !_ticker.isActive) {
      _ticker.start();
    } else if (!shouldTick && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.player.isScrubbing) {
      return;
    }
    _lyricController.setProgress(widget.player.lyricPosition);
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final lyrics = _loadedLyrics;
    final layoutBuilder = widget.layoutBuilder;
    final mac = layoutBuilder != null;
    if (lyrics.isEmpty) {
      final empty = Align(
        alignment: Alignment.centerLeft,
        child: Text(
          player.isPreparing ? '正在准备音乐...' : '暂无歌词',
          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
            color: Colors.white.withValues(alpha: .62),
            fontWeight: FontWeight.w600,
          ),
        ),
      );
      return layoutBuilder?.call(empty, null) ?? empty;
    }

    final baseSize = mac
        ? (MediaQuery.sizeOf(context).width * .031)
              .clamp(28.0, 40.0)
              .roundToDouble()
        : (widget.compact ? 26.0 : 34.0);
    final fontSize = baseSize * _lyricScale;
    final inactiveFontSize = mac
        ? fontSize * .72
        : (widget.compact ? 18.0 : 24.0) * _lyricScale;
    final translationFontSize = mac
        ? fontSize * .54
        : (widget.compact ? 14.0 : 18.0) * _lyricScale;
    final availableModes = _availableLyricDisplayModes(lyrics);
    final canToggleMode = availableModes.length > 1;
    final displayMode = _resolveLyricDisplayMode(lyrics, _preferredDisplayMode);

    final style = LyricStyles.default1.copyWith(
      anchorPosition: mac ? .5 : LyricStyles.default1.selectionAnchorPosition,
      activeAnchorPosition: mac
          ? .5
          : LyricStyles.default1.activeAnchorPosition,
      textStyle: Theme.of(context).textTheme.titleLarge!.copyWith(
        color: Colors.white.withValues(alpha: mac ? .48 : .36),
        fontSize: inactiveFontSize,
        height: 1.24,
        fontWeight: FontWeight.w600,
      ),
      activeStyle: Theme.of(context).textTheme.headlineMedium!.copyWith(
        color: Colors.white.withValues(alpha: .55),
        fontSize: fontSize,
        height: 1.24,
        fontWeight: FontWeight.w700,
      ),
      translationStyle: Theme.of(context).textTheme.bodyMedium!.copyWith(
        color: Colors.white.withValues(alpha: .48),
        fontSize: translationFontSize,
        height: 1.24,
        fontWeight: FontWeight.w500,
      ),
      lineGap: widget.compact ? 10 : 16,
      contentPadding: EdgeInsets.fromLTRB(
        mac ? 12 : 24,
        // 首句同样允许滚到中线，不能被默认的 32 点上边距卡在顶部。
        mac
            ? MediaQuery.sizeOf(context).height / 2
            : (widget.compact ? 16 : 32),
        _useBlurredLandscapeView ? 78 : 24,
        widget.compact ? 16 : 32,
      ),
      fadeRange: mac
          ? FadeRange(top: 68, bottom: 68)
          : FadeRange(top: 56, bottom: 56),
      textAlign: TextAlign.left,
      contentAlignment: CrossAxisAlignment.start,
      activeHighlightColor: Colors.white,
      // 逐字高亮的尾部渐变带：已唱实心白，正在唱的字渐隐到未唱灰。
      activeHighlightTailGradientWidth: 16,
      enableSwitchAnimation: true,
      switchEnterDuration: const Duration(milliseconds: 460),
      switchExitDuration: const Duration(milliseconds: 500),
      switchEnterCurve: Curves.easeInOutCubic,
      switchExitCurve: Curves.easeOutCubic,
      scrollDuration: const Duration(milliseconds: 500),
      scrollDurationMap: {
        0: Duration(milliseconds: 500),
        200: Duration(milliseconds: 820),
        450: Duration(milliseconds: 980),
        800: Duration(milliseconds: 1120),
      },
      scrollCurve: const Cubic(0.45, 0.0, 0.25, 1.0),
    );
    final view = _useBlurredLandscapeView
        ? _withLyricSelection(
            controller: _lyricController,
            player: player,
            lyrics: lyrics,
            compact: true,
            selectedCenter: _selectedCenter,
            jumpToLine: _jumpToLine,
            child: BlurredLyricView(
              isTapJumpPending: () => _lyricController.tapJumpPending,
              onTapJumpConsumed: _lyricController.clearTapJump,
              onSelectedCenterChanged: (center) =>
                  _selectedCenter.value = center,
              controller: _lyricController,
              playing: player.isPlaying,
              style: _playbackLyricStyle(style),
              maxBlurSigma: 0,
              blurStep: 0,
            ),
          )
        : ExcludeSemantics(
            // Windows 上隔离歌词高频重绘，避免触发 AXTree 竞态。
            child: LyricView(controller: _lyricController, style: style),
          );
    final tools = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_useBlurredLandscapeView)
          ValueListenableBuilder<bool>(
            valueListenable: _lyricController.isSelectingNotifier,
            builder: (_, selecting, _) => selecting
                ? Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _GlassIconButton(
                      tooltip: '回到当前歌词',
                      size: 32,
                      onPressed: _lyricController.stopSelection,
                      icon: Icons.my_location_rounded,
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        _GlassIconButton(
          tooltip: '缩小歌词',
          size: 32,
          onPressed: () => _setLyricScale(_lyricScale - 0.1),
          icon: Icons.text_decrease_rounded,
        ),
        const SizedBox(width: 6),
        _GlassIconButton(
          tooltip: '放大歌词',
          size: 32,
          onPressed: () => _setLyricScale(_lyricScale + 0.1),
          icon: Icons.text_increase_rounded,
        ),
        if (canToggleMode) ...[
          const SizedBox(width: 6),
          _GlassIconButton(
            tooltip: '切换歌词模式（当前：${_lyricDisplayModeLabel(displayMode)}）',
            size: 32,
            onPressed: _toggleDisplayMode,
            icon: switch (displayMode) {
              _LyricDisplayMode.lyricsWithTranslation =>
                Icons.translate_rounded,
              _LyricDisplayMode.lyricsWithRomanization =>
                Icons.record_voice_over_rounded,
              _LyricDisplayMode.lyricsOnly => Icons.lyrics_rounded,
            },
          ),
        ],
      ],
    );
    if (layoutBuilder != null) return layoutBuilder(view, tools);
    return Stack(
      children: [
        view,
        Positioned(right: 4, bottom: 4, child: tools),
      ],
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.player,
    required this.auth,
    required this.song,
    required this.onClose,
    required this.onArtistTap,
    this.compact = false,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final VoidCallback onClose;
  final ValueChanged<Song> onArtistTap;

  /// 手表等极小屏：压缩内边距与按钮尺寸，避免横向溢出。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final buttonSize = compact ? 32.0 : 40.0;
    final isDesktop =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    return Padding(
      padding: compact
          ? const EdgeInsets.fromLTRB(8, 3, 8, 3)
          : const EdgeInsets.fromLTRB(16, 8, 16, 5),
      child: Row(
        children: [
          _GlassIconButton(
            tooltip: '返回',
            size: buttonSize,
            onPressed: onClose,
            icon: Icons.keyboard_arrow_down_rounded,
          ),
          SizedBox(
            width: compact
                ? 6
                : (!isDesktop && MediaQuery.sizeOf(context).width >= 350
                      ? 46
                      : 12),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                MarqueeText(
                  text: song.title,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    color: Colors.white.withValues(alpha: .96),
                    fontWeight: FontWeight.w700,
                    fontSize: compact ? 13 : 15,
                  ),
                ),
                Center(
                  child: ClickableArtistText(
                    song: song,
                    api: player.api,
                    auth: auth,
                    player: player,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Colors.white.withValues(alpha: .82),
                      fontWeight: FontWeight.w500,
                      fontSize: compact ? 10 : 12,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (isDesktop && !compact) ...[
            DesktopVolumeButton(player: player, size: buttonSize, iconSize: 20),
            const SizedBox(width: 6),
          ],
          ListenableSelector<({bool liked, bool enabled})>(
            listenable: auth,
            selector: () => (
              liked: auth.isLiked(song),
              enabled:
                  FavoriteAction.canToggle(song) && !auth.isLikePending(song),
            ),
            builder: (context, fav, _) => _GlassIconButton(
              tooltip: fav.liked ? '取消收藏' : '收藏',
              size: buttonSize,
              onPressed: fav.enabled
                  ? () => FavoriteAction.toggle(context, auth, song)
                  : null,
              iconColor: fav.liked ? Colors.redAccent : Colors.white,
              icon: fav.liked
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
            ),
          ),
          SizedBox(width: compact ? 4 : 6),
          _GlassIconButton(
            tooltip: '更多',
            size: buttonSize,
            onPressed: () => _showMoreSheet(context),
            icon: Icons.more_horiz_rounded,
          ),
        ],
      ),
    );
  }

  void _showMoreSheet(BuildContext context) {
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    showSongActionSheet(
      context: context,
      song: song,
      actions: [
        // Grid actions
        SongSheetAction(
          icon: Icons.speed_rounded,
          title: '倍速',
          subtitle: player.playbackSpeedLabel,
          isGrid: true,
          onTap: () => showPlaybackSpeedSheet(context: context, player: player),
        ),
        SongSheetAction(
          icon: Icons.high_quality_rounded,
          title: '音质',
          subtitle: _gridQualitySubtitle(player),
          isGrid: true,
          onTap: () => showPlaybackQualityPicker(context, player),
        ),
        if (player.isAudioEffectsSupported)
          SongSheetAction(
            icon: Icons.graphic_eq_rounded,
            title: '音效',
            isGrid: true,
            onTap: () =>
                showAudioEffectsSheet(context: context, player: player),
          ),
        SongSheetAction(
          icon: Icons.auto_awesome_rounded,
          title: '高潮',
          isGrid: true,
          onTap: () async {
            if (!player.isClimaxSupported) {
              Toast.error(
                player.currentSong?.source == SongSource.netease
                    ? '网易云歌曲暂不支持高潮片段'
                    : '这首歌暂不支持高潮片段',
              );
              return;
            }
            final ok = await player.playClimaxPreview();
            if (!ok) Toast.error('暂无高潮片段');
          },
        ),
        SongSheetAction(
          icon: Icons.bedtime_rounded,
          title: '定时',
          isGrid: true,
          onTap: () => showSleepTimerSheet(context: context, player: player),
        ),

        if (player.isDesktopLyricsSupported) ...[
          SongSheetAction(
            icon: player.desktopLyricsEnabled
                ? Icons.lyrics_rounded
                : Icons.lyrics_outlined,
            title: isMac ? '状态栏歌词' : '桌面歌词',
            isGrid: true,
            onTap: () async {
              // 操作面板已关闭，不能再 pop 承载播放器的页面。
              await player.setDesktopLyricsEnabled(
                !player.desktopLyricsEnabled,
              );
            },
          ),
          if (player.desktopLyricsEnabled &&
              player.isDesktopLyricsStyleSupported)
            SongSheetAction(
              icon: Icons.tune_rounded,
              title: '歌词设置',
              isGrid: true,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => DesktopLyricsSettingsPage(player: player),
                ),
              ),
            ),
        ],
        // List actions
        SongSheetAction(
          icon: Icons.info_outline_rounded,
          title: '详细信息',
          subtitle: '专辑、发行年份、时长、音源',
          onTap: () => openSongDetailPage(
            context,
            song,
            api: player.api,
            auth: auth,
            player: player,
          ),
        ),
        if (supportsComments(song))
          SongSheetAction(
            icon: Icons.comment_outlined,
            title: '查看评论',
            subtitle: '热门 / 最新、楼层回复',
            onTap: () => openCommentPage(context, song),
          ),
        if (song.source == SongSource.kugou)
          SongSheetAction(
            icon: Icons.playlist_add_rounded,
            title: '添加到歌单',
            onTap: () => showAddToPlaylistSheet(
              context: context,
              auth: auth,
              song: song,
            ),
          ),
        SongSheetAction(
          icon: Icons.sports_esports_outlined,
          title: '播放页音乐游戏',
          subtitle: player.playerGameEnabled ? '已开启（点击隐藏）' : '已关闭（点击开启）',
          onTap: () async {
            final next = !player.playerGameEnabled;
            await player.setPlayerGameEnabled(next);
            Toast.info(next ? '已开启播放页音乐游戏入口' : '已隐藏播放页音乐游戏入口');
          },
        ),
      ],
    );
  }
}

String _formatSleepRemaining(Duration? remaining) {
  if (remaining == null || remaining <= Duration.zero) return '';
  final minutes = remaining.inMinutes;
  final seconds = remaining.inSeconds.remainder(60);
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

bool _isPhonePortrait(BuildContext context) {
  if (kIsWeb ||
      (defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.iOS)) {
    return false;
  }
  final size = MediaQuery.sizeOf(context);
  return size.height > size.width &&
      !AdaptiveLayout.isWatchSize(size) &&
      !AdaptiveLayout.isTablet(context);
}

class _PosterPlayerPage extends StatefulWidget {
  const _PosterPlayerPage({
    super.key,
    required this.player,
    required this.song,
    required this.onQueue,
    this.isPageVisible = true,
    this.isWatch = false,
  });

  final PlayerController player;
  final Song song;
  final VoidCallback onQueue;
  final bool isPageVisible;

  /// 手表等极小屏：整页改为纵向滚动，控件尺寸同时压缩。
  final bool isWatch;

  @override
  State<_PosterPlayerPage> createState() => _PosterPlayerPageState();
}

class _PosterPlayerPageState extends State<_PosterPlayerPage>
    with AutomaticKeepAliveClientMixin {
  void _openMoreMenu(BuildContext context) {
    showSongActionSheet(
      context: context,
      song: widget.song,
      actions: [
        SongSheetAction(
          icon: Icons.speed_rounded,
          title: '倍速',
          subtitle: widget.player.playbackSpeedLabel,
          isGrid: true,
          onTap: () =>
              showPlaybackSpeedSheet(context: context, player: widget.player),
        ),
        SongSheetAction(
          icon: Icons.high_quality_rounded,
          title: '音质',
          subtitle: _gridQualitySubtitle(widget.player),
          isGrid: true,
          onTap: () => showPlaybackQualityPicker(context, widget.player),
        ),
        if (widget.player.isAudioEffectsSupported)
          SongSheetAction(
            icon: Icons.graphic_eq_rounded,
            title: '音效',
            isGrid: true,
            onTap: () =>
                showAudioEffectsSheet(context: context, player: widget.player),
          ),
        SongSheetAction(
          icon: Icons.bedtime_outlined,
          title: '定时关闭',
          subtitle: widget.player.sleepTimerRemaining == null
              ? null
              : formatDuration(widget.player.sleepTimerRemaining!),
          isGrid: true,
          onTap: () =>
              showSleepTimerSheet(context: context, player: widget.player),
        ),
      ],
    );
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        if (widget.isWatch) {
          return _buildWatchScrollable(constraints);
        }

        final compact = constraints.maxHeight < 620;
        // 极矮横屏（某些分辨率）下：唱片区弹性缩放，控制按钮永不被挤出屏幕
        final tiny = constraints.maxHeight < 460;
        final portrait = constraints.maxHeight > constraints.maxWidth;
        final phonePortrait = _isPhonePortrait(context);
        // 竖屏将进度条和播控提到单手自然握持区，消除评论与进度条之间的空档，同时封顶底部留白。
        final lift = portrait
            ? ((constraints.maxHeight - 580) * .38).clamp(0.0, 56.0)
            : 0.0;
        final artworkMaxWidth = portrait
            ? math.min(constraints.maxWidth * (phonePortrait ? .8 : .74), 400.0)
            : math.min(constraints.maxWidth - 56, 400.0);
        final artworkRadius = compact ? 14.0 : 18.0;

        final artwork = ConstrainedBox(
          constraints: BoxConstraints(maxWidth: artworkMaxWidth),
          child: AspectRatio(
            aspectRatio: 1,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _openMoreMenu(context),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(artworkRadius),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0x38070C16),
                      blurRadius: 30,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(artworkRadius),
                  child: Hero(
                    tag: 'player_cover',
                    child: CrossfadeArtwork(
                      song: widget.song,
                      size: double.infinity,
                      previewPixels: _coverPreviewPixels,
                      borderRadius: artworkRadius,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        return Padding(
          padding: EdgeInsets.fromLTRB(28, 8, 28, 18 + lift),
          child: Column(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, space) {
                    if (tiny) return Center(child: artwork);
                    final gap = compact ? 12.0 : 20.0;
                    // 手机歌词随封面实际宽度对齐，平板和桌面保留整行预览。
                    final available =
                        space.maxHeight -
                        gap -
                        _PosterLyricPreview.heightFor(compact);
                    return SizedBox(
                      width: phonePortrait
                          ? math.min(artworkMaxWidth, math.max(0.0, available))
                          : space.maxWidth,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(child: artwork),
                          SizedBox(height: gap),
                          _PosterLyricPreview(
                            player: widget.player,
                            isPageVisible: widget.isPageVisible,
                            compact: compact,
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              _CommentEntry(player: widget.player, song: widget.song),
              SizedBox(height: tiny ? 2 : (compact ? 2 : 6)),
              _Progress(player: widget.player, bright: true),
              const SizedBox(height: 10),
              _Controls(
                player: widget.player,
                bright: true,
                onQueue: widget.onQueue,
              ),
            ],
          ),
        );
      },
    );
  }

  /// 手表等极小屏布局：内容一屏放不下，改为纵向滚动。
  ///
  /// 封面按屏宽弹性缩放，歌词预览 / 进度条 / 控制按钮依次排布；
  /// 使用 [AlwaysScrollableScrollPhysics] 保证即使内容刚好铺满也能拖动，
  /// 不会出现"整页滑不动、底部控件看不到"的情况。
  Widget _buildWatchScrollable(BoxConstraints constraints) {
    final artworkSize = (constraints.maxWidth * .58).clamp(64.0, 132.0);
    return SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: ClampingScrollPhysics(),
      ),
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox.square(
            dimension: artworkSize.toDouble(),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Hero(
                tag: 'player_cover',
                child: CrossfadeArtwork(
                  song: widget.song,
                  size: double.infinity,
                  previewPixels: _coverPreviewPixels,
                  borderRadius: 12,
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          _PosterLyricPreview(
            player: widget.player,
            isPageVisible: widget.isPageVisible,
            compact: true,
          ),
          const SizedBox(height: 2),
          _CommentEntry(player: widget.player, song: widget.song),
          _Progress(player: widget.player, bright: true, compact: true),
          const SizedBox(height: 2),
          // 控件行最宽约 220dp，小屏上等比缩小到可见区域内，避免横向溢出。
          FittedBox(
            fit: BoxFit.scaleDown,
            child: _Controls(
              player: widget.player,
              bright: true,
              compactOverride: true,
              denseOverride: true,
              onQueue: widget.onQueue,
            ),
          ),
        ],
      ),
    );
  }
}

class _PosterLyricPreview extends StatefulWidget {
  static double heightFor(bool compact) => compact ? 58 : 96;

  const _PosterLyricPreview({
    required this.player,
    this.isPageVisible = true,
    this.compact = false,
  });

  final PlayerController player;
  final bool isPageVisible;

  /// 手表等极小屏：缩小行高与字号，减少占用的竖向空间。
  final bool compact;

  @override
  State<_PosterLyricPreview> createState() => _PosterLyricPreviewState();
}

class _PosterLyricPreviewState extends State<_PosterLyricPreview>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final _positionNotifier = ValueNotifier<Duration>(Duration.zero);
  int _currentIndex = -1;
  List<LyricLine> _lastLyrics = const [];
  bool _lastIsPreparing = false;
  bool _lastIsPlaying = false;

  @override
  void initState() {
    super.initState();
    _positionNotifier.value = widget.player.lyricPosition;
    _lastLyrics = widget.player.lyrics;
    _lastIsPreparing = widget.player.isPreparing;
    _lastIsPlaying = widget.player.isPlaying;
    _currentIndex = lyricIndexAt(_lastLyrics, _positionNotifier.value);
    _ticker = createTicker(_onTick);
    widget.player.addListener(_syncTicker);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _PosterLyricPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_syncTicker);
      widget.player.addListener(_syncTicker);
      _lastIsPlaying = widget.player.isPlaying;
    }
    if (!widget.player.isScrubbing) {
      _positionNotifier.value = widget.player.lyricPosition;
    }
    _syncTicker();
  }

  @override
  void dispose() {
    widget.player.removeListener(_syncTicker);
    _ticker.dispose();
    _positionNotifier.dispose();
    super.dispose();
  }

  void _syncTicker() {
    final lyricsChanged = !identical(widget.player.lyrics, _lastLyrics);
    final preparingChanged = widget.player.isPreparing != _lastIsPreparing;
    final playingChanged = widget.player.isPlaying != _lastIsPlaying;
    if (lyricsChanged || preparingChanged || playingChanged) {
      _lastLyrics = widget.player.lyrics;
      _lastIsPreparing = widget.player.isPreparing;
      _lastIsPlaying = widget.player.isPlaying;
      _positionNotifier.value = widget.player.lyricPosition;
      _currentIndex = lyricIndexAt(_lastLyrics, _positionNotifier.value);
      if (mounted) {
        setState(() {});
      }
    } else if (widget.isPageVisible && !widget.player.isScrubbing) {
      // 暂停时没有逐帧回调，seek 和切页也要刷新预览行号。
      _updatePreview();
    }
    final shouldTick =
        widget.isPageVisible &&
        widget.player.isPlaying &&
        widget.player.lyrics.isNotEmpty &&
        !widget.player.isScrubbing;
    if (shouldTick && !_ticker.isActive) {
      _ticker.start();
    } else if (!shouldTick && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.player.isScrubbing) {
      return;
    }
    _updatePreview();
  }

  void _updatePreview() {
    final lyrics = widget.player.lyrics;
    if (lyrics.isEmpty) return;
    final newPos = widget.player.lyricPosition;
    _positionNotifier.value = newPos;
    final newIndex = lyricIndexAt(lyrics, newPos);
    // 只有换行时才调用 setState 重建组件树，避免卡拉OK逐字进度每帧全量 rebuild
    if (newIndex != _currentIndex) {
      setState(() {
        _currentIndex = newIndex;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = widget.player.lyrics;
    final compact = widget.compact;
    // 封面与歌词整体居中，切歌时占位和正文必须等高。
    final previewHeight = _PosterLyricPreview.heightFor(compact);
    if (lyrics.isEmpty) {
      final phonePortrait = _isPhonePortrait(context);
      return SizedBox(
        height: previewHeight,
        child: Align(
          alignment: phonePortrait ? Alignment.centerLeft : Alignment.center,
          child: Text(
            widget.player.isPreparing ? '歌词加载中...' : '暂无歌词',
            textAlign: phonePortrait ? TextAlign.left : TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: Colors.white.withValues(alpha: .78),
              fontWeight: FontWeight.w800,
              fontSize: compact ? 15 : null,
            ),
          ),
        ),
      );
    }

    final index = _currentIndex >= 0 && _currentIndex < lyrics.length
        ? _currentIndex
        : lyricIndexAt(lyrics, _positionNotifier.value);
    final current = lyrics[index];
    final next = index + 1 < lyrics.length ? lyrics[index + 1] : null;
    final currentStyle = Theme.of(context).textTheme.titleLarge!.copyWith(
      color: Colors.white.withValues(alpha: .96),
      fontSize: compact ? 15 : 24,
      height: 1.26,
      fontWeight: FontWeight.w700,
    );
    final nextStyle = Theme.of(context).textTheme.titleMedium!.copyWith(
      color: Colors.white.withValues(alpha: .76),
      fontSize: compact ? 12 : 14,
      height: 1.24,
      fontWeight: FontWeight.w500,
    );

    // 逐行歌词可能没有时长，也可能标到了下一句之后。
    final songEnd =
        widget.player.duration -
        Duration(milliseconds: widget.player.lyricOffsetMs);
    final available = (next?.time ?? songEnd) - current.time;
    var duration = lyricDurationAt(lyrics, index, songEnd) ?? Duration.zero;
    if (available > Duration.zero &&
        (duration <= Duration.zero || duration > available)) {
      duration = available;
    }
    if (duration <= Duration.zero) duration = const Duration(seconds: 5);
    Widget scrollingText(String text, TextStyle style) => Flow(
      delegate: _PreviewScroll(_positionNotifier, current.time, duration),
      children: [
        Text(
          text,
          textAlign: TextAlign.left,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.visible,
          style: style,
        ),
      ],
    );

    // 歌词预览每帧更新位置，用 ExcludeSemantics 防止 Windows AXTree 竞态崩溃
    return ExcludeSemantics(
      child: SizedBox(
        height: previewHeight,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 260),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeOutCubic,
          child: Column(
            key: ValueKey(current.time.inMilliseconds),
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                height: compact ? 22 : 36,
                child: current.words.isEmpty
                    ? scrollingText(current.text, currentStyle)
                    : RepaintBoundary(
                        child: ClipRect(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _LyricText(
                              line: current,
                              active: true,
                              positionListenable: _positionNotifier,
                              styleOverride: currentStyle,
                              textAlign: TextAlign.left,
                              singleLine: true,
                            ),
                          ),
                        ),
                      ),
              ),
              SizedBox(height: compact ? 3 : 8),
              SizedBox(
                height: compact ? 16 : 25,
                child: scrollingText(
                  current.translation?.isNotEmpty == true
                      ? current.translation!
                      : (next?.text ?? ''),
                  nextStyle,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 用歌词时钟定位，不另起计时器。约束变化时直接使用本帧排版后的宽度。
class _PreviewScroll extends FlowDelegate {
  _PreviewScroll(this.position, this.start, this.duration)
    : super(repaint: position);

  final ValueListenable<Duration> position;
  final Duration start;
  final Duration duration;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      BoxConstraints(maxHeight: constraints.maxHeight);

  @override
  void paintChildren(FlowPaintingContext context) {
    final size = context.getChildSize(0)!;
    final overflow = size.width - context.size.width;
    var offset = 0.0;
    if (overflow > 0) {
      final elapsed = (position.value - start).inMicroseconds;
      final total = duration.inMicroseconds;
      // 留出读句首和句尾的时间，短句按比例缩短停留。
      final hold = math.min(300000, total ~/ 10);
      final progress = ((elapsed - hold) / (total - hold * 2)).clamp(0.0, 1.0);
      offset = overflow * progress;
    }
    context.paintChild(
      0,
      transform: Matrix4.translationValues(
        -offset,
        (context.size.height - size.height) / 2,
        0,
      ),
    );
  }

  @override
  bool shouldRepaint(_PreviewScroll oldDelegate) =>
      position != oldDelegate.position ||
      start != oldDelegate.start ||
      duration != oldDelegate.duration;
}

const _lyricPageInset = 20.0;

class _LyricPlayerPage extends StatefulWidget {
  const _LyricPlayerPage({
    super.key,
    required this.player,
    required this.song,
    required this.isPageVisible,
    this.isWatch = false,
  });

  final PlayerController player;
  final Song song;
  final bool isPageVisible;

  /// 手表等极小屏：压缩内边距、字号与悬浮按钮尺寸。
  final bool isWatch;

  @override
  State<_LyricPlayerPage> createState() => _LyricPlayerPageState();
}

class _LyricPlayerPageState extends State<_LyricPlayerPage>
    with AutomaticKeepAliveClientMixin {
  _LyricDisplayMode _preferredDisplayMode =
      _LyricDisplayMode.lyricsWithTranslation;
  bool _userChangedScale = false;
  bool _userChangedDisplayMode = false;
  List<LyricLine> _lastLyrics = const [];

  /// 歌词字体缩放倍率（持久化）。
  static const _lyricScaleKey = 'settings.lyric_scale';
  double _lyricScale = 1.0;
  bool _showBottomControls = true;
  late bool _playing;

  bool _lastLyricBlurEnabled = false;
  bool _lastIsPreparing = false;

  @override
  void initState() {
    super.initState();
    _playing = widget.player.isPlaying;
    _lastLyrics = widget.player.lyrics;
    _lastLyricBlurEnabled = widget.player.lyricBlurEnabled;
    _lastIsPreparing = widget.player.isPreparing;
    _loadLyricPreferences();
    widget.player.addListener(_onPlayerLyricsChanged);
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerLyricsChanged);
    super.dispose();
  }

  void _onPlayerLyricsChanged() {
    final blurChanged = widget.player.lyricBlurEnabled != _lastLyricBlurEnabled;
    final preparingChanged = widget.player.isPreparing != _lastIsPreparing;
    if (widget.player.lyrics != _lastLyrics ||
        blurChanged ||
        _playing != widget.player.isPlaying ||
        preparingChanged) {
      _playing = widget.player.isPlaying;
      _lastLyrics = widget.player.lyrics;
      _lastLyricBlurEnabled = widget.player.lyricBlurEnabled;
      _lastIsPreparing = widget.player.isPreparing;
      setState(() {});
    }
  }

  Future<void> _loadLyricPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      if (!_userChangedScale) {
        _lyricScale = prefs.getDouble(_lyricScaleKey) ?? 1.0;
      }
      if (!_userChangedDisplayMode) {
        _preferredDisplayMode = _parseLyricDisplayMode(
          prefs.getString(_lyricDisplayModeKey),
        );
      }
    });
  }

  Future<void> _setLyricScale(double scale) async {
    _userChangedScale = true;
    final clamped = scale.clamp(0.7, 1.6);
    setState(() => _lyricScale = clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_lyricScaleKey, clamped);
  }

  Future<void> _setPreferredDisplayMode(_LyricDisplayMode mode) async {
    _userChangedDisplayMode = true;
    setState(() => _preferredDisplayMode = mode);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lyricDisplayModeKey, mode.name);
  }

  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant _LyricPlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onPlayerLyricsChanged);
      widget.player.addListener(_onPlayerLyricsChanged);
    }
  }

  void _toggleLyricDisplayMode() {
    final availableModes = _availableLyricDisplayModes(widget.player.lyrics);
    if (availableModes.length <= 1) {
      return;
    }

    final effective = _resolveLyricDisplayMode(
      widget.player.lyrics,
      _preferredDisplayMode,
    );
    final currentIndex = availableModes.indexOf(effective);
    final nextIndex = currentIndex >= 0
        ? (currentIndex + 1) % availableModes.length
        : 0;
    unawaited(_setPreferredDisplayMode(availableModes[nextIndex]));
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final availableModes = _availableLyricDisplayModes(widget.player.lyrics);
    final canToggleLyricDisplayMode = availableModes.length > 1;
    final displayMode = _resolveLyricDisplayMode(
      widget.player.lyrics,
      _preferredDisplayMode,
    );

    return Padding(
      padding: widget.isWatch
          ? const EdgeInsets.fromLTRB(6, 2, 6, 6)
          : const EdgeInsets.fromLTRB(_lyricPageInset, 8, _lyricPageInset, 18),
      child: Stack(
        children: [
          Positioned.fill(
            child: _LyricViewport(
              player: widget.player,
              lyrics: widget.player.lyrics,
              isPreparing: widget.player.isPreparing,
              displayMode: displayMode,
              isPageVisible: widget.isPageVisible,
              lyricScale: _lyricScale,
              compact: widget.isWatch,
              onEmptyTap: () =>
                  setState(() => _showBottomControls = !_showBottomControls),
            ),
          ),
          // 字体大小调节与评论按钮（严格保持原版左下角位置与紧凑排布）
          Positioned(
            left: 0,
            bottom: widget.isWatch ? 2 : 16,
            child: AnimatedOpacity(
              opacity: _showBottomControls ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_showBottomControls,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _GlassIconButton(
                      tooltip: '缩小歌词',
                      size: widget.isWatch ? 30 : null,
                      onPressed: () => _setLyricScale(_lyricScale - 0.1),
                      icon: Icons.text_decrease_rounded,
                    ),
                    SizedBox(width: widget.isWatch ? 4 : 8),
                    _GlassIconButton(
                      tooltip: '放大歌词',
                      size: widget.isWatch ? 30 : null,
                      onPressed: () => _setLyricScale(_lyricScale + 0.1),
                      icon: Icons.text_increase_rounded,
                    ),
                    // 歌词页也放一个评论入口，避免必须滑回封面页才能看评论。
                    if (supportsComments(widget.song)) ...[
                      SizedBox(width: widget.isWatch ? 4 : 8),
                      _GlassIconButton(
                        tooltip: '查看评论',
                        size: widget.isWatch ? 30 : null,
                        onPressed: () => openCommentPage(context, widget.song),
                        icon: Icons.comment_outlined,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          // 右下角：歌词模式切换 + 轻量化播放/暂停按钮（同款毛玻璃，不挤压歌词画幅）
          Positioned(
            right: 0,
            bottom: widget.isWatch ? 2 : 16,
            child: AnimatedOpacity(
              opacity: _showBottomControls ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 200),
              child: IgnorePointer(
                ignoring: !_showBottomControls,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (canToggleLyricDisplayMode) ...[
                      _GlassIconButton(
                        tooltip:
                            '切换歌词模式（当前：${_lyricDisplayModeLabel(displayMode)}）',
                        size: widget.isWatch ? 30 : null,
                        onPressed: _toggleLyricDisplayMode,
                        icon: switch (displayMode) {
                          _LyricDisplayMode.lyricsWithTranslation =>
                            Icons.translate_rounded,
                          _LyricDisplayMode.lyricsWithRomanization =>
                            Icons.record_voice_over_rounded,
                          _LyricDisplayMode.lyricsOnly => Icons.lyrics_rounded,
                        },
                      ),
                      SizedBox(width: widget.isWatch ? 4 : 8),
                    ],
                    _GlassIconButton(
                      tooltip: _playing ? '暂停播放' : '继续播放',
                      size: widget.isWatch ? 30 : null,
                      onPressed: widget.player.togglePlay,
                      icon: _playing
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LyricViewport extends StatefulWidget {
  const _LyricViewport({
    required this.onEmptyTap,
    required this.player,
    required this.lyrics,
    required this.isPreparing,
    required this.displayMode,
    required this.isPageVisible,
    required this.lyricScale,
    this.compact = false,
  });

  final VoidCallback onEmptyTap;
  final PlayerController player;
  final List<LyricLine> lyrics;
  final bool isPreparing;
  final _LyricDisplayMode displayMode;
  final bool isPageVisible;
  final double lyricScale;

  /// 手表等极小屏：整体缩小歌词字号与行距。
  final bool compact;

  @override
  State<_LyricViewport> createState() => _LyricViewportState();
}

const double _lyricAnchorFraction = 0.43;

class _LyricViewportState extends State<_LyricViewport>
    with SingleTickerProviderStateMixin {
  static const double _lyricBlurSigma = 3.4;
  static const double _lyricBlurStep = 1.2;

  late final _PlayerLyricController _lyricController;
  late final Ticker _ticker;

  @override
  void initState() {
    super.initState();
    _lyricController = _PlayerLyricController();
    _lyricController.setOnTapLineCallback(_jumpToLine);

    _syncLyrics();
    _ticker = createTicker(_onTick);
    widget.player.addListener(_syncTicker);
    if (widget.isPageVisible) _lyricController.markSnap();
    _syncTicker();
    _lyricController.clearSnap();
  }

  @override
  void didUpdateWidget(covariant _LyricViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_syncTicker);
      widget.player.addListener(_syncTicker);
    }
    if (widget.lyrics.isEmpty) {
      _lyricController.resetForEmptyLyrics();
    } else if (oldWidget.isPageVisible && !widget.isPageVisible) {
      _lyricController.stopSelection();
    }
    // Reload lyrics BEFORE marking snap: loadLyricModel syncs activeIndex once
    // using stale progress, which would otherwise consume the snap early and
    // leave the real landing in _syncTicker to replay the switch wave.
    if (oldWidget.lyrics != widget.lyrics ||
        oldWidget.displayMode != widget.displayMode) {
      _syncLyrics();
    }
    // Entering the lyric page: the sync in _syncTicker below jumps
    // the stale active index to the current line. Mark it as a snap
    // (consumed synchronously by the view, cleared right after so a
    // no-change sync cannot eat the next normal line switch).
    final enteringLyricPage = !oldWidget.isPageVisible && widget.isPageVisible;
    if (enteringLyricPage) _lyricController.markSnap();
    _syncTicker();
    if (enteringLyricPage) _lyricController.clearSnap();
  }

  @override
  void dispose() {
    widget.player.removeListener(_syncTicker);
    _ticker.dispose();
    _lyricController.dispose();
    super.dispose();
  }

  void _jumpToLine(Duration time) {
    _lyricController.markTapJump(time);
    _lyricController.stopSelection();
    unawaited(widget.player.seek(widget.player.lyricSeekTarget(time)));
  }

  void _syncLyrics() {
    final lyrics = widget.lyrics;
    if (lyrics.isEmpty) return;
    final showTranslation =
        widget.displayMode == _LyricDisplayMode.lyricsWithTranslation;
    final showRomanization =
        widget.displayMode == _LyricDisplayMode.lyricsWithRomanization;
    _lyricController.loadLyricModel(
      convertToFlutterLyricModel(
        lyrics,
        showTranslation: showTranslation,
        showRomanization: showRomanization,
      ),
    );
  }

  void _syncTicker() {
    final visible =
        widget.isPageVisible &&
        widget.lyrics.isNotEmpty &&
        !widget.player.isScrubbing;
    // 同步离散的进度变化（切页、暂停、seek、歌词加载），无需启动帧循环。
    if (visible) _lyricController.syncPosition(widget.player);
    final shouldTick = visible && widget.player.isPlaying;
    if (shouldTick && !_ticker.isActive) {
      _ticker.start();
    } else if (!shouldTick && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.player.isScrubbing) {
      return;
    }
    _lyricController.setProgress(widget.player.lyricPosition);
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = widget.lyrics;
    if (lyrics.isEmpty) {
      return Center(
        child: Text(
          widget.isPreparing ? '正在准备音乐...' : '暂无歌词',
          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
            color: Colors.white,
            fontWeight: FontWeight.w800,
            fontSize: widget.compact ? 15 : null,
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        // 手机两侧各留 7.5%，扣除页面外层边距。其他布局保留原内边距。
        var inset = widget.compact ? 8.0 : 20.0;
        if (_isPhonePortrait(context)) {
          final pageWidth = constraints.maxWidth + 2 * _lyricPageInset;
          inset = math.max(0.0, pageWidth * .075 - _lyricPageInset);
        }
        return _buildLyrics(context, lyrics, inset);
      },
    );
  }

  Widget _buildLyrics(
    BuildContext context,
    List<LyricLine> lyrics,
    double inset,
  ) {
    final scale = widget.lyricScale;
    // 手表等极小屏上再乘一个基础缩小系数，避免一行歌词占满整屏。
    final baseScale = widget.compact ? .58 : 1.0;
    final mainFontSize = 38.0 * scale * baseScale;
    final inactiveFontSize = 30.0 * scale * baseScale;
    final subtitleFontSize = 20.0 * scale * baseScale;

    final lyricStyle = LyricStyles.default1.copyWith(
      textStyle: Theme.of(context).textTheme.headlineSmall!.copyWith(
        color: Colors.white.withValues(alpha: .42),
        fontSize: inactiveFontSize,
        height: 1.24,
        fontWeight: FontWeight.w600,
        letterSpacing: 0,
      ),
      activeStyle: Theme.of(context).textTheme.headlineMedium!.copyWith(
        color: Colors.white.withValues(alpha: .55),
        fontSize: mainFontSize,
        height: 1.24,
        fontWeight: FontWeight.w700,
        letterSpacing: 0,
      ),
      translationStyle: Theme.of(context).textTheme.titleLarge!.copyWith(
        color: Colors.white.withValues(alpha: .40),
        fontSize: subtitleFontSize,
        height: 1.3,
        fontWeight: FontWeight.w400,
      ),
      translationActiveColor: Colors.white.withValues(alpha: .95),
      lineGap: 16 * scale * baseScale,
      translationLineGap: 6 * scale * baseScale,
      contentPadding: EdgeInsets.symmetric(
        horizontal: inset,
        vertical: 40 * scale * baseScale,
      ),
      activeLineResumeDuration: const Duration(milliseconds: 3500),
      anchorPosition: _lyricAnchorFraction,
      activeAnchorPosition: _lyricAnchorFraction,
      fadeRange: FadeRange(top: 90, bottom: 80),
      textAlign: TextAlign.left,
      contentAlignment: CrossAxisAlignment.start,
      activeHighlightColor: Colors.white,
      // 逐字高亮的尾部渐变带：已唱实心白，正在唱的字渐隐到未唱灰。
      activeHighlightTailGradientWidth: 16 * scale * baseScale,
      // 开启行切换动画：上一句缩小淡出、下一句放大淡入并平滑过渡颜色。
      enableSwitchAnimation: true,
      switchEnterDuration: const Duration(milliseconds: 460),
      switchExitDuration: const Duration(milliseconds: 500),
      switchEnterCurve: Curves.easeInOutCubic,
      switchExitCurve: Curves.easeOutCubic,
      scrollDuration: const Duration(milliseconds: 500),
      scrollDurationMap: {
        0: Duration(milliseconds: 500),
        200: Duration(milliseconds: 820),
        450: Duration(milliseconds: 980),
        800: Duration(milliseconds: 1120),
      },
      scrollCurve: const Cubic(0.45, 0.0, 0.25, 1.0),
    );

    final blurEnabled = widget.player.lyricBlurEnabled;
    final maxBlurSigma = blurEnabled ? _lyricBlurSigma : 0.0;
    final blurStep = blurEnabled ? _lyricBlurStep : 0.0;

    final lyricView = BlurredLyricView(
      isTapJumpPending: () => _lyricController.tapJumpPending,
      onTapJumpConsumed: _lyricController.clearTapJump,
      isSnapPending: () => _lyricController.snapPending,
      onSnapConsumed: _lyricController.clearSnap,
      controller: _lyricController,
      playing: widget.player.isPlaying,
      onEmptyTap: widget.onEmptyTap,
      style: _playbackLyricStyle(lyricStyle),
      maxBlurSigma: maxBlurSigma,
      blurStep: blurStep,
    );

    return _withLyricSelection(
      controller: _lyricController,
      player: widget.player,
      lyrics: lyrics,
      compact: widget.compact,
      jumpToLine: _jumpToLine,
      child: lyricView,
    );
  }
}

Widget _lyricSemantics(
  LyricController controller,
  List<LyricLine> lyrics,
  Widget lyricView,
) {
  return defaultTargetPlatform == TargetPlatform.windows
      // Windows 上避免逐字高频重绘进入 AXTree 竞态崩溃，保留隔离。
      ? ExcludeSemantics(child: lyricView)
      : ListenableBuilder(
          listenable: Listenable.merge([
            controller.activeIndexNotifiter,
            controller.selectedIndexNotifier,
            controller.isSelectingNotifier,
          ]),
          builder: (context, child) {
            final isSelecting = controller.isSelectingNotifier.value;
            final index = isSelecting
                ? controller.selectedIndexNotifier.value
                : controller.activeIndexNotifiter.value;
            final text = index >= 0 && index < lyrics.length
                ? lyrics[index].text
                : '';
            final label = text.isEmpty
                ? '歌词区域'
                : (isSelecting ? '已定位歌词：$text' : '当前歌词：$text');
            return Semantics(
              container: true,
              label: label,
              hint: '上下滑动浏览歌词，点击歌词文字可跳转播放',
              child: child,
            );
          },
          child: ExcludeSemantics(child: lyricView),
        );
}

Widget _withLyricSelection({
  required LyricController controller,
  required PlayerController player,
  required List<LyricLine> lyrics,
  required bool compact,
  ValueListenable<double?>? selectedCenter,
  required ValueChanged<Duration> jumpToLine,
  required Widget child,
}) {
  return LayoutBuilder(
    builder: (context, constraints) {
      return Stack(
        fit: StackFit.expand,
        children: [
          _lyricSemantics(controller, lyrics, child),
          // 无痕线浏览选句：在目标行右侧浮现轻量化时间与跳转按钮，不画横贯全屏的线。
          ListenableBuilder(
            listenable: Listenable.merge([
              controller.isSelectingNotifier,
              controller.selectedIndexNotifier,
              controller.anchorPositionNotifier,
              ?selectedCenter,
            ]),
            builder: (context, _) {
              final index = controller.selectedIndexNotifier.value;
              if (!controller.isSelectingNotifier.value ||
                  index < 0 ||
                  index >= lyrics.length) {
                return const SizedBox.shrink();
              }
              final line = lyrics[index];
              final time = formatDuration(player.lyricSeekTarget(line.time));
              final anchorY = controller.anchorPositionNotifier.value > 0
                  ? controller.anchorPositionNotifier.value
                  : constraints.maxHeight * _lyricAnchorFraction;
              final maxTop = math.max(
                8.0,
                constraints.maxHeight - (compact ? 44.0 : 118.0),
              );
              final pillTop = (anchorY - (compact ? 16.0 : 20.0)).clamp(
                8.0,
                maxTop,
              );
              return Stack(
                fit: StackFit.expand,
                children: [
                  Positioned(
                    top: selectedCenter == null
                        ? pillTop
                        : (selectedCenter.value ?? anchorY).clamp(
                            18.0,
                            math.max(18.0, constraints.maxHeight - 56),
                          ),
                    right: 0,
                    child: FractionalTranslation(
                      translation: Offset(0, selectedCenter == null ? 0 : -0.5),
                      child: Semantics(
                        button: true,
                        label: '跳转到 $time ${line.text}',
                        child: Tooltip(
                          message: '跳转到 $time',
                          child: Material(
                            color: Colors.white.withValues(alpha: .14),
                            shape: StadiumBorder(
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: .22),
                              ),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: () => jumpToLine(line.time),
                              child: Padding(
                                padding: EdgeInsets.symmetric(
                                  horizontal: compact ? 8 : 11,
                                  vertical: compact ? 5 : 7,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      time,
                                      style: TextStyle(
                                        color: Colors.white.withValues(
                                          alpha: .94,
                                        ),
                                        fontSize: compact ? 11 : 12,
                                        fontWeight: FontWeight.w600,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    Icon(
                                      Icons.play_arrow_rounded,
                                      size: compact ? 15 : 17,
                                      color: Colors.white,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (selectedCenter == null)
                    Positioned(
                      right: 0,
                      bottom: compact ? 38 : 66,
                      child: _GlassIconButton(
                        tooltip: '回到当前歌词',
                        size: compact ? 30 : null,
                        onPressed: controller.stopSelection,
                        icon: Icons.my_location_rounded,
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      );
    },
  );
}

class _LyricText extends StatelessWidget {
  const _LyricText({
    required this.line,
    required this.active,
    this.positionListenable,
    this.styleOverride,
    this.textAlign = TextAlign.start,
    this.singleLine = false,
  });

  final LyricLine line;
  final bool active;
  final ValueListenable<Duration>? positionListenable;
  final TextStyle? styleOverride;
  final TextAlign textAlign;
  final bool singleLine;

  @override
  Widget build(BuildContext context) {
    final style =
        styleOverride ??
        Theme.of(context).textTheme.headlineMedium!.copyWith(
          color: Colors.white,
          fontSize: active ? 34 : 27,
          height: 1.24,
          fontWeight: active ? FontWeight.w900 : FontWeight.w800,
        );

    if (!active || line.words.isEmpty) {
      if (singleLine) {
        return Text(
          line.text,
          textAlign: textAlign,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.visible,
          style: style,
        );
      }
      return Text(line.text, textAlign: textAlign, style: style);
    }

    if (singleLine) {
      return _KaraokeLineView(
        line: line,
        positionListenable: positionListenable,
        style: style,
        baseColor: Colors.white.withValues(alpha: .34),
        activeColor: Colors.white,
        textDirection: Directionality.of(context),
        textAlign: textAlign,
        maxLines: 1,
        maxWidth: double.infinity,
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        return _KaraokeLineView(
          line: line,
          positionListenable: positionListenable,
          style: style,
          baseColor: Colors.white.withValues(alpha: .34),
          activeColor: Colors.white,
          textDirection: Directionality.of(context),
          textAlign: textAlign,
          maxLines: null,
          maxWidth: constraints.maxWidth,
        );
      },
    );
  }
}

/// 持有并释放 [TextPainter]，同时在排版时预计算每个词的几何框，
/// 避免每帧逐词调用 native `getBoxesForSelection` 与多次全段重绘。
class _KaraokeLineView extends StatefulWidget {
  const _KaraokeLineView({
    required this.line,
    this.positionListenable,
    required this.style,
    required this.baseColor,
    required this.activeColor,
    required this.textDirection,
    required this.textAlign,
    required this.maxLines,
    required this.maxWidth,
  });

  final LyricLine line;
  final ValueListenable<Duration>? positionListenable;
  final TextStyle style;
  final Color baseColor;
  final Color activeColor;
  final TextDirection textDirection;
  final TextAlign textAlign;
  final int? maxLines;
  final double maxWidth;

  @override
  State<_KaraokeLineView> createState() => _KaraokeLineViewState();
}

class _KaraokeLineViewState extends State<_KaraokeLineView> {
  TextPainter? _textPainter;
  TextPainter? _highlightPainter;
  List<List<Rect>> _wordRects = const [];
  int _layoutVersion = 0;

  @override
  void initState() {
    super.initState();
    _rebuildLayout();
  }

  @override
  void didUpdateWidget(covariant _KaraokeLineView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.line != widget.line ||
        oldWidget.style != widget.style ||
        oldWidget.baseColor != widget.baseColor ||
        oldWidget.activeColor != widget.activeColor ||
        oldWidget.textDirection != widget.textDirection ||
        oldWidget.textAlign != widget.textAlign ||
        oldWidget.maxLines != widget.maxLines ||
        oldWidget.maxWidth != widget.maxWidth) {
      _rebuildLayout();
    }
  }

  void _rebuildLayout() {
    _textPainter?.dispose();
    _highlightPainter?.dispose();
    final layoutWidth = widget.maxLines == 1
        ? double.infinity
        : widget.maxWidth;
    final basePainter = TextPainter(
      text: TextSpan(
        text: widget.line.text,
        style: widget.style.copyWith(color: widget.baseColor),
      ),
      textDirection: widget.textDirection,
      textAlign: widget.textAlign,
      maxLines: widget.maxLines,
    )..layout(maxWidth: layoutWidth);

    final highlightPainter = TextPainter(
      text: TextSpan(
        text: widget.line.text,
        style: widget.style.copyWith(color: widget.activeColor),
      ),
      textDirection: widget.textDirection,
      textAlign: widget.textAlign,
      maxLines: widget.maxLines,
    )..layout(maxWidth: layoutWidth);

    final rects = <List<Rect>>[];
    var start = 0;
    for (final word in widget.line.words) {
      final end = start + word.text.length;
      final boxes = basePainter.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
      );
      rects.add([for (final box in boxes) box.toRect()]);
      start = end;
    }

    _textPainter = basePainter;
    _highlightPainter = highlightPainter;
    _wordRects = rects;
    _layoutVersion++;
  }

  @override
  void dispose() {
    _textPainter?.dispose();
    _highlightPainter?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textPainter = _textPainter!;
    final highlightPainter = _highlightPainter!;
    final width = widget.maxLines == 1 ? textPainter.width : widget.maxWidth;
    return CustomPaint(
      size: Size(width, textPainter.height),
      painter: _KaraokeLinePainter(
        line: widget.line,
        positionListenable: widget.positionListenable,
        textPainter: textPainter,
        highlightPainter: highlightPainter,
        wordRects: _wordRects,
        singleLine: widget.maxLines == 1,
        layoutVersion: _layoutVersion,
      ),
    );
  }
}

class _KaraokeLinePainter extends CustomPainter {
  _KaraokeLinePainter({
    required this.line,
    required this.positionListenable,
    required this.textPainter,
    required this.highlightPainter,
    required this.wordRects,
    required this.singleLine,
    required this.layoutVersion,
  }) : super(repaint: positionListenable);

  final LyricLine line;
  final ValueListenable<Duration>? positionListenable;
  final TextPainter textPainter;
  final TextPainter highlightPainter;
  final List<List<Rect>> wordRects;
  final bool singleLine;
  final int layoutVersion;

  Duration get _currentPosition => positionListenable?.value ?? Duration.zero;

  @override
  void paint(Canvas canvas, Size size) {
    final currentPos = _currentPosition;
    final words = line.words;
    if (singleLine) {
      // 单行卡拉OK只需计算最右高亮边界，单次 clipRect + 单次 paint 完成整行高亮。
      var minLeft = double.infinity;
      var maxRight = 0.0;
      for (var i = 0; i < words.length && i < wordRects.length; i++) {
        final progress = _wordProgress(words[i], currentPos);
        if (progress <= 0) continue;
        for (final rect in wordRects[i]) {
          final right = rect.left + rect.width * progress;
          if (rect.left < minLeft) minLeft = rect.left;
          if (right > maxRight) maxRight = right;
        }
      }
      // 直接跟随逐字高亮的实际像素边界，变速和长停顿时仍能看到当前词。
      final overflow = math.max(0.0, textPainter.width - size.width);
      final offset = (maxRight - size.width / 2).clamp(0.0, overflow);
      canvas.save();
      canvas.translate(-offset, 0);
      textPainter.paint(canvas, Offset.zero);
      if (minLeft < maxRight) {
        canvas.save();
        canvas.clipRect(Rect.fromLTRB(minLeft, 0, maxRight, size.height));
        highlightPainter.paint(canvas, Offset.zero);
        canvas.restore();
      }
      canvas.restore();
      return;
    }

    textPainter.paint(canvas, Offset.zero);
    for (var i = 0; i < words.length && i < wordRects.length; i++) {
      final progress = _wordProgress(words[i], currentPos);
      if (progress <= 0) continue;
      for (final rect in wordRects[i]) {
        final clipWidth = rect.width * progress;
        if (clipWidth <= 0) continue;
        canvas.save();
        canvas.clipRect(
          Rect.fromLTWH(rect.left, rect.top, clipWidth, rect.height),
        );
        highlightPainter.paint(canvas, Offset.zero);
        canvas.restore();
      }
    }
  }

  double _wordProgress(LyricWord word, Duration currentPos) {
    if (currentPos < word.time) return 0;
    final durationMs = word.duration.inMilliseconds;
    if (durationMs <= 0) return 1;
    final elapsed = currentPos.inMilliseconds - word.time.inMilliseconds;
    return (elapsed / durationMs).clamp(0, 1).toDouble();
  }

  @override
  bool shouldRepaint(covariant _KaraokeLinePainter oldDelegate) {
    return oldDelegate.positionListenable != positionListenable ||
        oldDelegate.layoutVersion != layoutVersion ||
        oldDelegate.line != line;
  }
}

/// 只改变手指下面的白点，轨道、命中范围和高潮标记的坐标保持不变。
class _SeekThumb extends RoundSliderThumbShape {
  const _SeekThumb({required super.enabledThumbRadius});

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final radius = enabledThumbRadius - .5 + 3 * activationAnimation.value;
    context.canvas.drawCircle(
      center,
      radius,
      Paint()..color = sliderTheme.thumbColor!,
    );
  }
}

class _Progress extends StatefulWidget {
  const _Progress({
    required this.player,
    this.bright = false,
    this.compact = false,
    this.inlineTimes = false,
  });

  final PlayerController player;
  final bool bright;
  final bool compact;
  final bool inlineTimes;

  @override
  State<_Progress> createState() => _ProgressState();
}

class _ProgressState extends State<_Progress> {
  Song? _draggingSong;
  int? _draggingRequestSerial;

  bool _sameTrack(Song? a, Song? b) {
    if (a == null || b == null) return false;
    return a.source == b.source && a.id == b.id && a.hash == b.hash;
  }

  bool _isDragValid() {
    return _draggingSong != null &&
        _sameTrack(_draggingSong, widget.player.currentSong) &&
        _draggingRequestSerial == widget.player.playRequestSerial;
  }

  void _clearDrag() {
    _draggingSong = null;
    _draggingRequestSerial = null;
  }

  void _onSliderChangeStart(double _) {
    _draggingSong = widget.player.currentSong;
    _draggingRequestSerial = widget.player.playRequestSerial;
  }

  void _onSliderChanged(double value) {
    if (_draggingSong == null) {
      _draggingSong = widget.player.currentSong;
      _draggingRequestSerial = widget.player.playRequestSerial;
    }
    if (!_isDragValid()) return;
    widget.player.previewSeek(Duration(milliseconds: value.round()));
  }

  void _onSliderChangeEnd(double value) {
    final dragSong = _draggingSong;
    final dragSerial = _draggingRequestSerial;
    final valid = _isDragValid();
    _clearDrag();
    if (!valid) return;
    unawaited(
      widget.player.seek(
        Duration(milliseconds: value.round()),
        expectedSong: dragSong,
        expectedPlayRequest: dragSerial,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final bright = widget.bright;
    final compact = widget.compact;
    final textColor = bright
        ? Colors.white.withValues(alpha: .82)
        : Theme.of(context).colorScheme.onSurfaceVariant;
    final timeStyle = TextStyle(
      color: textColor,
      fontSize: widget.inlineTimes ? 12 : (compact ? 10 : 11),
      fontWeight: FontWeight.w500,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final sliderThemeData = SliderTheme.of(context).copyWith(
      trackHeight: compact ? 2 : 3,
      thumbShape: _SeekThumb(enabledThumbRadius: compact ? 3 : 4),
      overlayShape: RoundSliderOverlayShape(overlayRadius: compact ? 9 : 12),
      activeTrackColor: bright
          ? Colors.white.withValues(alpha: .92)
          : Theme.of(context).colorScheme.primary,
      inactiveTrackColor: bright
          ? Colors.white.withValues(alpha: .20)
          : Theme.of(context).colorScheme.surfaceContainerHighest,
      thumbColor: bright
          ? Colors.white
          : Theme.of(context).colorScheme.onSurface,
    );

    // 外层仅订阅歌曲时长与高潮点（每首歌变化一次），避免 5Hz 进度推进反复触发
    // LayoutBuilder、Overlay.wrap 与总时长文本重建；内层仅更新 Slider 与按秒变化的当前时间。
    return RepaintBoundary(
      child: ListenableSelector<({Duration duration, int? climaxMs})>(
        listenable: player,
        selector: () {
          final climax = player.climax;
          return (
            duration: player.duration,
            climaxMs: climax != null && climax.isValid
                ? climax.startTime.inMilliseconds
                : null,
          );
        },
        builder: (context, meta, _) {
          final max = meta.duration.inMilliseconds <= 0
              ? 1.0
              : meta.duration.inMilliseconds.toDouble();
          final climaxFraction =
              meta.climaxMs != null && max > 0 && meta.climaxMs! <= max.toInt()
              ? meta.climaxMs! / max
              : null;

          Widget sliderChild = TickerAwareListenableBuilder(
            listenable: player.positionNotifier,
            builder: (context, _) {
              final value = player.positionNotifier.value.inMilliseconds
                  .clamp(0, max.toInt())
                  .toDouble();
              return Slider(
                value: value,
                max: max,
                onChangeStart: _onSliderChangeStart,
                onChanged: _onSliderChanged,
                onChangeEnd: _onSliderChangeEnd,
              );
            },
          );
          if (defaultTargetPlatform == TargetPlatform.macOS) {
            // macOS 切换播放页时同步移除滑块与其 OverlayPortal，避免 AXTree 竞态；
            // 将 Overlay.wrap 置于 5Hz 监听之外，保持相同卸载语义且避免逐次触发布局。
            sliderChild = Overlay.wrap(
              alwaysSizeToContent: true,
              child: sliderChild,
            );
          }

          final slider = LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final trackInset = widget.inlineTimes
                  ? 12.0
                  : (compact ? 3.0 : 4.0);
              final dotSize = compact ? 5.0 : 6.0;
              return Stack(
                alignment: Alignment.centerLeft,
                clipBehavior: Clip.none,
                children: [
                  SliderTheme(data: sliderThemeData, child: sliderChild),
                  if (climaxFraction != null)
                    // 用 Stack 的 Alignment 定位垂直方向，而不是写死 top 值：
                    // Slider 的实际高度随主题 / 紧凑档变化，硬编码会错位（手表上会跑到轨道下方）。
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: EdgeInsets.only(
                          left:
                              trackInset +
                              climaxFraction * (width - 2 * trackInset) -
                              dotSize / 2,
                        ),
                        child: IgnorePointer(
                          child: Container(
                            width: dotSize,
                            height: dotSize,
                            decoration: BoxDecoration(
                              color: bright
                                  ? Colors.white
                                  : Theme.of(context).colorScheme.primary,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: bright
                                    ? Colors.black.withValues(alpha: .4)
                                    : Colors.white,
                                width: 1.2,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          );
          final elapsed = ListenableSelector<String>(
            listenable: player.positionNotifier,
            selector: () => formatDuration(player.positionNotifier.value),
            builder: (context, elapsed, _) => Text(elapsed, style: timeStyle),
          );
          final duration = Text(
            formatDuration(meta.duration),
            style: timeStyle,
          );
          if (widget.inlineTimes) {
            return Row(
              children: [
                elapsed,
                const SizedBox(width: 6),
                Expanded(child: slider),
                const SizedBox(width: 6),
                duration,
              ],
            );
          }
          return Column(
            children: [
              slider,
              Padding(
                padding: EdgeInsets.symmetric(horizontal: compact ? 2 : 4),
                child: Row(children: [elapsed, const Spacer(), duration]),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Controls extends StatefulWidget {
  const _Controls({
    required this.player,
    required this.onQueue,
    this.bright = false,
    this.compactOverride = false,
    this.denseOverride = false,
  });

  final PlayerController player;
  final VoidCallback onQueue;
  final bool bright;
  final bool compactOverride;
  final bool denseOverride;

  @override
  State<_Controls> createState() => _ControlsState();
}

class _ControlsState extends State<_Controls> {
  late bool _isPlaying;
  late String _playbackModeLabel;
  late bool _isBuffering;

  @override
  void initState() {
    super.initState();
    _isPlaying = widget.player.isPlaying;
    _playbackModeLabel = widget.player.playbackModeLabel;
    _isBuffering = widget.player.isBuffering;
    widget.player.addListener(_onPlayerChanged);
  }

  @override
  void didUpdateWidget(covariant _Controls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.removeListener(_onPlayerChanged);
      _isPlaying = widget.player.isPlaying;
      _playbackModeLabel = widget.player.playbackModeLabel;
      _isBuffering = widget.player.isBuffering;
      widget.player.addListener(_onPlayerChanged);
    }
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerChanged);
    super.dispose();
  }

  void _onPlayerChanged() {
    final newIsPlaying = widget.player.isPlaying;
    final newPlaybackMode = widget.player.playbackModeLabel;
    final newIsBuffering = widget.player.isBuffering;

    if (newIsPlaying != _isPlaying ||
        newPlaybackMode != _playbackModeLabel ||
        newIsBuffering != _isBuffering) {
      setState(() {
        _isPlaying = newIsPlaying;
        _playbackModeLabel = newPlaybackMode;
        _isBuffering = newIsBuffering;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.bright
        ? Colors.white
        : Theme.of(context).colorScheme.onSurface;
    final size = MediaQuery.sizeOf(context);
    final isLandscape = size.width > size.height;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = widget.compactOverride || constraints.maxWidth < 360;
        final dense = widget.denseOverride;
        // 超大按钮仅在车机模式开启时使用，普通横屏用标准尺寸。
        final isCar = isLandscape && ThemeController.instance.carModeEnabled;
        final edgeButtonSize = dense
            ? 34.0
            : (isCar ? 52.0 : (compact ? 38.0 : 42.0));
        final edgeIconSize = dense
            ? 20.0
            : (isCar ? 30.0 : (compact ? 22.0 : 24.0));
        final skipButtonSize = dense
            ? 42.0
            : (isCar ? 64.0 : (compact ? 46.0 : 50.0));
        final skipIconSize = dense
            ? 31.0
            : (isCar ? 44.0 : (compact ? 35.0 : 39.0));
        final playButtonSize = dense
            ? 56.0
            : (isCar ? 86.0 : (compact ? 64.0 : 72.0));
        final playIconSize = dense
            ? 42.0
            : (isCar ? 58.0 : (compact ? 46.0 : 52.0));
        final gap = dense ? 3.0 : (isCar ? 18.0 : (compact ? 6.0 : 10.0));
        final playFill = widget.bright
            ? Colors.white
            : Theme.of(context).colorScheme.onSurface;
        final playInk = widget.bright
            ? const Color(0xFF111216)
            : Theme.of(context).colorScheme.surface;

        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox.square(
              dimension: edgeButtonSize,
              child: PlaybackModeButton(
                player: widget.player,
                color: color,
                iconSize: edgeIconSize,
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: skipButtonSize,
              child: IconButton(
                tooltip: '上一首',
                color: color,
                iconSize: skipIconSize,
                padding: EdgeInsets.zero,
                onPressed: widget.player.previous,
                icon: const Icon(Icons.skip_previous_rounded),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: playButtonSize,
              child: Material(
                color: playFill,
                shape: const CircleBorder(),
                child: IconButton(
                  tooltip: _isPlaying ? '暂停' : '播放',
                  color: playInk,
                  iconSize: playIconSize,
                  padding: EdgeInsets.zero,
                  onPressed: widget.player.togglePlay,
                  icon: _isBuffering
                      ? SizedBox.square(
                          dimension: playIconSize * .58,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.4,
                            color: playInk,
                          ),
                        )
                      : Icon(
                          _isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                        ),
                ),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: skipButtonSize,
              child: IconButton(
                tooltip: '下一首',
                color: color,
                iconSize: skipIconSize,
                padding: EdgeInsets.zero,
                onPressed: widget.player.next,
                icon: const Icon(Icons.skip_next_rounded),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: edgeButtonSize,
              child: IconButton(
                tooltip: '播放列表',
                color: color,
                iconSize: edgeIconSize,
                padding: EdgeInsets.zero,
                onPressed: widget.onQueue,
                icon: const Icon(Icons.queue_music_rounded),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _GlassIconButton extends StatelessWidget {
  const _GlassIconButton({
    required this.tooltip,
    required this.onPressed,
    required this.icon,
    this.size,
    this.iconColor = Colors.white,
  });

  final String tooltip;
  final VoidCallback? onPressed;
  final IconData icon;
  final Color iconColor;

  /// 传入后按钮按此边长渲染（手表等极小屏使用）；
  /// 为空时保持 IconButton 的默认尺寸与点击热区。
  final double? size;

  @override
  Widget build(BuildContext context) {
    final buttonSize = size ?? 40.0;
    final color = onPressed == null
        ? iconColor.withValues(alpha: .4)
        : iconColor;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: .075),
        shape: CircleBorder(
          side: BorderSide(color: Colors.white.withValues(alpha: .13)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          customBorder: const CircleBorder(),
          child: SizedBox.square(
            dimension: buttonSize,
            child: Icon(icon, size: buttonSize * .55, color: color),
          ),
        ),
      ),
    );
  }
}

class _CommentEntry extends StatelessWidget {
  const _CommentEntry({required this.player, required this.song});

  final PlayerController player;
  final Song song;

  @override
  Widget build(BuildContext context) {
    final showComments = supportsComments(song);
    return ListenableSelector<bool>(
      listenable: player,
      selector: () => player.playerGameEnabled,
      builder: (context, showGame, _) {
        if (!showComments && !showGame) {
          return const SizedBox.shrink();
        }
        return Align(
          alignment: Alignment.centerRight,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 评论按钮（与进度条右缘对齐）
              if (showComments)
                Tooltip(
                  message: '查看评论',
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      onTap: () => openCommentPage(context, song),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 6,
                        ),
                        child: Icon(
                          Icons.comment_outlined,
                          size: 22,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  ),
                ),

              if (showComments && showGame) const SizedBox(width: 4),

              // 音乐游戏按钮（默认关闭，可在右上角更多菜单或设置中开启）
              if (showGame)
                Tooltip(
                  message: '音乐游戏',
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      onTap: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RhythmGamePage(player: player),
                          ),
                        );
                      },
                      child: const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 6,
                        ),
                        child: Icon(
                          Icons.sports_esports_outlined,
                          size: 22,
                          color: Colors.white54,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
