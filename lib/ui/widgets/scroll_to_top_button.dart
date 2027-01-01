import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/theme_controller.dart';

/// 悬浮液态玻璃圆形按钮。
///
/// 歌单页「定位当前歌曲」等悬浮操作与「返回顶部」共用同一套样式：
/// 44 圆钮、半透明玻璃底、细白描边、柔和投影，图标使用主题主色。
class FloatingGlassButton extends StatefulWidget {
  const FloatingGlassButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.size = 44.0,
    this.iconSize = 24.0,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final double size;
  final double iconSize;

  @override
  State<FloatingGlassButton> createState() => _FloatingGlassButtonState();
}

class _FloatingGlassButtonState extends State<FloatingGlassButton> {
  bool _isPressed = false;
  ThemeController? _themeController;
  bool _useBlur = false;

  @override
  void initState() {
    super.initState();
    _syncThemeController();
  }

  void _syncThemeController() {
    final current = ThemeController.maybeInstance;
    if (!identical(_themeController, current)) {
      _themeController?.removeListener(_onThemeChanged);
      _themeController = current;
      _themeController?.addListener(_onThemeChanged);
    }
    _useBlur = _themeController?.liquidGlassEnabled ?? false;
  }

  void _onThemeChanged() {
    final next = _themeController?.liquidGlassEnabled ?? false;
    if (next == _useBlur || !mounted) return;
    setState(() {
      _useBlur = next;
    });
  }

  @override
  void dispose() {
    _themeController?.removeListener(_onThemeChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _syncThemeController();
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final enabled = widget.onTap != null;
    final useBlur = _useBlur;

    final bgColor = isDark
        ? colorScheme.surfaceContainerHighest.withValues(
            alpha: useBlur ? .55 : .88,
          )
        : Colors.white.withValues(alpha: useBlur ? .85 : .94);
    final borderColor = isDark
        ? Colors.white.withValues(alpha: .18)
        : Colors.white.withValues(alpha: .92);

    final innerSurface = DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: bgColor,
        border: Border.all(color: borderColor, width: 1.0),
      ),
      child: Center(
        child: Icon(
          widget.icon,
          size: widget.iconSize,
          color: enabled
              ? colorScheme.primary
              : colorScheme.primary.withValues(alpha: .55),
        ),
      ),
    );

    return RepaintBoundary(
      child: AnimatedScale(
        scale: _isPressed ? 0.92 : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        child: Tooltip(
          message: widget.tooltip,
          child: GestureDetector(
            onTapDown: enabled
                ? (_) => setState(() => _isPressed = true)
                : null,
            onTapUp: enabled ? (_) => setState(() => _isPressed = false) : null,
            onTapCancel: enabled
                ? () => setState(() => _isPressed = false)
                : null,
            onTap: widget.onTap,
            behavior: HitTestBehavior.opaque,
            child: Container(
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: isDark
                        ? Colors.black.withValues(alpha: .38)
                        : const Color(0x18000000),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: ClipOval(
                child: useBlur
                    ? BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
                        child: innerSurface,
                      )
                    : innerSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 全局通用的液态玻璃快速返回顶部按钮。
///
/// 监听绑定的 [ScrollController]，当滚动距离超过 [threshold] 时平滑浮现，
/// 点击后以平滑曲线滚回顶部，并在滚回顶部后自动淡出消失。
class ScrollToTopButton extends StatefulWidget {
  const ScrollToTopButton({
    super.key,
    required this.controller,
    this.threshold = 320.0,
    this.animationDuration = const Duration(milliseconds: 220),
    this.scrollDuration = const Duration(milliseconds: 380),
    this.scrollCurve = Curves.easeOutCubic,
    this.onScrollToTop,
    this.size = 44.0,
  });

  /// 绑定的滚动控制器。
  final ScrollController controller;

  /// 触发显示的滚动距离阈值（像素）。
  final double threshold;

  /// 按钮淡入淡出与缩放的动画时长。
  final Duration animationDuration;

  /// 回滚到顶部的动画时长。
  final Duration scrollDuration;

  /// 回滚到顶部的动画曲线。
  final Curve scrollCurve;

  /// 点击滚回顶部时的额外回调。
  final VoidCallback? onScrollToTop;

  /// 按钮直径大小。
  final double size;

  @override
  State<ScrollToTopButton> createState() => _ScrollToTopButtonState();
}

class _ScrollToTopButtonState extends State<ScrollToTopButton> {
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkScroll();
    });
  }

  @override
  void didUpdateWidget(covariant ScrollToTopButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      oldWidget.controller.removeListener(_onScroll);
      widget.controller.addListener(_onScroll);
      _checkScroll();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onScroll);
    super.dispose();
  }

  void _onScroll() {
    _checkScroll();
  }

  void _checkScroll() {
    if (!mounted || !widget.controller.hasClients) return;
    final shouldShow = widget.controller.offset >= widget.threshold;
    if (shouldShow != _visible) {
      setState(() => _visible = shouldShow);
    }
  }

  void _scrollToTop() {
    HapticFeedback.lightImpact();
    widget.onScrollToTop?.call();
    if (widget.controller.hasClients) {
      widget.controller.animateTo(
        0.0,
        duration: widget.scrollDuration,
        curve: widget.scrollCurve,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedScale(
      scale: _visible ? 1.0 : 0.6,
      duration: widget.animationDuration,
      curve: Curves.easeOutCubic,
      child: AnimatedOpacity(
        opacity: _visible ? 1.0 : 0.0,
        duration: widget.animationDuration,
        curve: Curves.easeOutCubic,
        child: IgnorePointer(
          ignoring: !_visible,
          child: FloatingGlassButton(
            icon: Icons.keyboard_arrow_up_rounded,
            iconSize: 26,
            size: widget.size,
            tooltip: '返回顶部',
            onTap: _scrollToTop,
          ),
        ),
      ),
    );
  }
}
