import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import '../../services/cover_service.dart';
import 'artwork.dart';

/// 只在播放控件中使用过渡，普通歌曲列表仍使用轻量封面。
class CrossfadeArtwork extends StatelessWidget {
  const CrossfadeArtwork({
    super.key,
    required this.song,
    required this.size,
    this.previewPixels,
    this.borderRadius = 8,
    this.icon = Icons.music_note_rounded,
    this.outgoingWrapper,
  });

  final Song song;
  final double size;

  /// 过渡组件监听主题更新，在构建每层时读取当前的背景解码尺寸。
  final ValueGetter<int>? previewPixels;

  final double borderRadius;
  final IconData icon;

  /// 旋转容器可用旧角度包裹淡出层。同曲补图时无需补偿旋转。
  final Widget Function(Widget child)? outgoingWrapper;

  @override
  Widget build(BuildContext context) {
    return ArtworkTransition(
      song: song,
      outgoingWrapper: outgoingWrapper,
      builder: (url) => Artwork(
        url: url,
        size: size,
        previewPixels: previewPixels?.call(),
        borderRadius: borderRadius,
        icon: icon,
      ),
    );
  }
}

/// 封面和背景共用切歌、异步补图与减少动态效果的处理。
class ArtworkTransition extends StatefulWidget {
  const ArtworkTransition({
    super.key,
    required this.song,
    required this.builder,
    this.fit = StackFit.loose,
    this.outgoingWrapper,
  });

  final Song song;
  final Widget Function(String? url) builder;
  final StackFit fit;
  final Widget Function(Widget child)? outgoingWrapper;

  @override
  State<ArtworkTransition> createState() => _ArtworkTransitionState();
}

class _ArtworkTransitionState extends State<ArtworkTransition>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 300);
  // 切歌时可能有较重的解码帧，限制单帧推进量，避免整个过渡被跳过。
  static const _maxFrameStep = Duration(milliseconds: 33);
  late final Ticker _ticker;
  final _progress = ValueNotifier<double>(1);
  Duration _elapsed = Duration.zero;
  Duration? _lastTick;
  ThemeController? _theme;
  bool _reduceMotion = false;
  bool _switchingSong = false;
  String? _current;
  String? _previous;
  int _request = 0;

  bool get _animate =>
      !_reduceMotion && (_theme?.coverCrossfadeEnabled ?? true);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _bindTheme();
    _current = CoverService.instance.resolveSync(widget.song);
    _resolveCover();
  }

  void _bindTheme() {
    final theme = ThemeController.maybeInstance;
    if (identical(theme, _theme)) return;
    _theme?.removeListener(_onThemeChanged);
    _theme = theme;
    _theme?.addListener(_onThemeChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (!_animate && _ticker.isActive) _finish();
  }

  void _onThemeChanged() {
    // 模糊半径改变时也要重建背景，即使没有切歌。
    setState(() {
      if (!_animate && _ticker.isActive) _finish();
    });
  }

  @override
  void dispose() {
    _theme?.removeListener(_onThemeChanged);
    _ticker.dispose();
    _progress.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ArtworkTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    _bindTheme();
    final old = oldWidget.song;
    final song = widget.song;
    final switching =
        old.source != song.source ||
        old.albumAudioId != song.albumAudioId ||
        old.hash != song.hash ||
        old.id != song.id;
    if (!switching && old.coverUrl == song.coverUrl) return;
    _show(CoverService.instance.resolveSync(song), switching: switching);
    _resolveCover();
  }

  void _resolveCover() {
    // 即使新歌自带封面，也先让旧请求失效，覆盖同一 ID 跨来源及 A → B → A。
    final request = ++_request;
    final covers = CoverService.instance;
    if (_current != null || covers.isKnownMissingCover(widget.song)) return;
    unawaited(
      covers.resolveForPlayback(widget.song).then((url) {
        if (!mounted || request != _request || url == null || url.isEmpty) {
          return;
        }
        setState(() => _show(url, switching: false));
      }),
    );
  }

  void _show(String? url, {required bool switching}) {
    if (_current == url) return;
    _previous = _current;
    _current = url;
    _switchingSong = switching;
    if (!_animate) {
      _finish();
      return;
    }
    _elapsed = Duration.zero;
    _lastTick = null;
    _progress.value = 0;
    if (!_ticker.isActive) _ticker.start();
  }

  void _finish() {
    _ticker.stop();
    _previous = null;
    _lastTick = null;
    _progress.value = 1;
  }

  void _onTick(Duration elapsed) {
    final delta = elapsed - (_lastTick ?? elapsed);
    _lastTick = elapsed;
    _elapsed += delta > _maxFrameStep ? _maxFrameStep : delta;
    if (_elapsed >= _duration) {
      setState(_finish);
      return;
    }
    _progress.value = Curves.easeOutCubic.transform(
      _elapsed.inMicroseconds / _duration.inMicroseconds,
    );
  }

  @override
  Widget build(BuildContext context) {
    final previous = _previous;
    final current = _current;
    final incoming = widget.builder(current);
    Widget? outgoing;
    if (previous != null) {
      final child = widget.builder(previous);
      outgoing = _switchingSong
          ? widget.outgoingWrapper?.call(child) ?? child
          : child;
    }
    // 按 URL 保留图层身份，避免新图复用旧的烘焙状态而再触发一次淡入。
    // 每帧仅更新透明度，不重复构造图片、解析封面或启动烘焙。
    return ValueListenableBuilder<double>(
      valueListenable: _progress,
      builder: (context, t, _) => Stack(
        fit: widget.fit,
        alignment: Alignment.center,
        children: [
          if (outgoing != null)
            Opacity(
              key: ValueKey<String?>(previous),
              opacity: 1 - t,
              child: outgoing,
            ),
          Opacity(key: ValueKey<String?>(current), opacity: t, child: incoming),
        ],
      ),
    );
  }
}
