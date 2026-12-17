import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart' hide LineMetrics;
import 'package:flutter_lyric/core/lyric_controller.dart';
import 'package:flutter_lyric/core/lyric_model.dart';
import 'package:flutter_lyric/core/lyric_style.dart';
import 'package:flutter_lyric/core/lyric_styles.dart';
import 'package:flutter_lyric/render/lyric_layout.dart';
import 'package:flutter_lyric/render/lyric_painter.dart';
import 'package:flutter_lyric/widgets/mixins/lyric_layout_mixin.dart';
import 'package:flutter_lyric/widgets/mixins/lyric_line_highlight.dart';
import 'package:flutter_lyric/widgets/mixins/lyric_line_switch_mixin.dart';
import 'package:flutter_lyric/widgets/mixins/lyric_mask_mixin.dart';
import 'package:flutter_lyric/widgets/mixins/lyric_scroll_mixin.dart';

/// 在 flutter_lyric 的基础上给非当前行增加随距离递增的高斯模糊。
class BlurredLyricView extends StatefulWidget {
  const BlurredLyricView({
    super.key,
    required this.controller,
    this.playing = true,
    this.onEmptyTap,
    this.width,
    this.height,
    this.style,
    this.maxBlurSigma = 6.0,
    this.blurStep = 1.4,
  });

  final LyricController controller;
  final bool playing;
  final VoidCallback? onEmptyTap;
  final double? width;
  final double? height;
  final LyricStyle? style;

  /// 距离当前行最远时的最大模糊强度。
  final double maxBlurSigma;

  /// 每远离当前行一行时增加的模糊强度。
  final double blurStep;

  @override
  State<BlurredLyricView> createState() => _BlurredLyricViewState();
}

class _BlurredLyricViewState extends State<BlurredLyricView>
    with
        TickerProviderStateMixin,
        LyricLayoutMixin,
        LyricScrollMixin,
        LyricMaskMixin,
        LyricLineHightlightMixin,
        LyricLineSwitchMixin {
  @override
  LyricController get controller => widget.controller;

  @override
  LyricStyle get style => widget.style ?? LyricStyles.default1;

  @override
  LyricLayout? layout;

  @override
  Size lyricSize = Size.zero;

  @override
  final scrollYNotifier = ValueNotifier<double>(0.0);

  // flutter_lyric 默认无条件定时回弹。这里让暂停阅读和播放跟随独立。
  @override
  double? dragScrollY;
  Map<int, Rect> _lines = const {};
  Timer? _resume;
  bool _dragging = false;
  late final AnimationController _fling;
  late final VoidCallback _unregister;

  @override
  void initState() {
    super.initState();
    controller.isSelectingNotifier.addListener(_refreshSelection);
    _unregister = controller.registerEvent(LyricEvent.stopSelection, (_) {
      _fling.stop();
      _resume?.cancel();
      _dragging = false;
      dragScrollY = null;
      controller.isSelectingNotifier.value = false;
      updateScrollY();
    });
    _fling = AnimationController.unbounded(vsync: this)
      ..addListener(() => _moveTo(_fling.value));
  }

  @override
  void dispose() {
    _resume?.cancel();
    controller.isSelectingNotifier.removeListener(_refreshSelection);
    _unregister();
    _fling.dispose();
    scrollYNotifier.dispose();
    super.dispose();
  }

  void _refreshSelection() => setState(() {});

  void _scheduleResume() {
    _resume?.cancel();
    if (widget.playing &&
        controller.isSelectingNotifier.value &&
        !_dragging &&
        !_fling.isAnimating) {
      _resume = Timer(style.activeAutoResumeDuration, controller.stopSelection);
    }
  }

  void _moveTo(double offset) {
    final l = layout;
    if (l == null || l.metrics.isEmpty) return;
    final active = controller.activeIndexNotifiter.value;
    final last = l.metrics.length - 1;
    // 首尾两句也要能移到选中线，短歌词同样适用。
    final min = l.getLineHeight(active == 0, 0) / 2 - l.selectionAnchorPosition;
    final max =
        contentHeight -
        style.contentPadding.vertical -
        l.getLineHeight(active == last, last) / 2 -
        l.selectionAnchorPosition;
    dragScrollY = offset.clamp(min, math.max(min, max));
    updateScrollY(animate: false);
    if (offset != dragScrollY && _fling.isAnimating) {
      _fling.stop();
      _scheduleResume();
    }
  }

  void _tap(TapUpDetails tap) {
    final y = tap.localPosition.dy;
    for (final entry in _lines.entries) {
      if (y >= entry.value.top - style.lineGap / 2 &&
          y < entry.value.bottom + style.lineGap / 2) {
        controller.notifyEvent(LyricEvent.tapLine, entry.key);
        return;
      }
    }
    widget.onEmptyTap?.call();
  }

  @override
  void onLayoutChange(LyricLayout layout) {
    super.onLayoutChange(layout);
    updateHighlightWidth();
    updateScrollY(animate: false);
  }

  @override
  void didUpdateWidget(covariant BlurredLyricView oldWidget) {
    if (widget.playing != oldWidget.playing) _scheduleResume();
    if (widget.style != oldWidget.style ||
        widget.maxBlurSigma != oldWidget.maxBlurSigma ||
        widget.blurStep != oldWidget.blurStep) {
      onStyleChange();
    }
    super.didUpdateWidget(oldWidget);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: _tap,
      onVerticalDragDown: (_) {
        _fling.stop();
        _resume?.cancel();
      },
      onVerticalDragStart: (_) {
        _dragging = true;
        controller.isSelectingNotifier.value = true;
        _moveTo(scrollY);
      },
      onVerticalDragUpdate: (d) => _moveTo(scrollY - d.delta.dy),
      onVerticalDragCancel: () {
        _dragging = false;
        _scheduleResume();
      },
      onVerticalDragEnd: (d) {
        _dragging = false;
        _fling
            .animateWith(
              ClampingScrollSimulation(
                position: scrollY,
                velocity: -d.velocity.pixelsPerSecond.dy,
              ),
            )
            .then((_) => _scheduleResume());
      },
      child: SizedBox(
        width: widget.width ?? double.infinity,
        height: widget.height ?? double.infinity,
        child: Padding(
          padding: style.contentPadding.copyWith(top: 0, bottom: 0),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = Size(constraints.maxWidth, constraints.maxHeight);
              if (size.width != lyricSize.width ||
                  size.height != lyricSize.height) {
                lyricSize = size;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) computeLyricLayout();
                });
              }
              if (layout == null) return const SizedBox.shrink();
              Widget result = buildLineSwitch((context, switchState) {
                return buildActiveHighlightWidth((double value) {
                  return ValueListenableBuilder(
                    valueListenable: scrollYNotifier,
                    builder: (context, double scrollY, child) {
                      return CustomPaint(
                        painter: _BlurredLyricPainter(
                          layout: layout!,
                          onShowLineRectsChange: (rects) {
                            _lines = rects;
                          },
                          style: style,
                          playIndex: controller.activeIndexNotifiter.value,
                          activeHighlightWidth: value,
                          isSelecting: controller.isSelectingNotifier.value,
                          scrollY: scrollY,
                          onAnchorIndexChange: (index) {
                            scheduleMicrotask(() {
                              if (mounted) {
                                controller.selectedIndexNotifier.value = index;
                              }
                            });
                          },
                          switchState: switchState,
                          maxBlurSigma: widget.maxBlurSigma,
                          blurStep: widget.blurStep,
                        ),
                        size: lyricSize,
                      );
                    },
                  );
                });
              });
              result = wrapMaskIfNeed(result);
              return result;
            },
          ),
        ),
      ),
    );
  }
}

class _BlurredLyricPainter extends LyricPainter {
  _BlurredLyricPainter({
    required super.layout,
    required super.playIndex,
    required super.scrollY,
    required super.onAnchorIndexChange,
    required super.activeHighlightWidth,
    required super.switchState,
    required super.isSelecting,
    required super.onShowLineRectsChange,
    required super.style,
    required this.maxBlurSigma,
    required this.blurStep,
  });

  final double maxBlurSigma;
  final double blurStep;

  /// 按模糊强度缓存 Paint（sigma 离散取值很少），避免每帧为每一行
  /// 重新分配 ImageFilter 与 Paint 对象。
  static final Map<int, Paint> _blurPaintCache = {};

  static Paint _blurPaintFor(double sigma) {
    final key = (sigma * 100).round();
    return _blurPaintCache.putIfAbsent(
      key,
      () =>
          Paint()..imageFilter = ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
    );
  }

  @override
  void drawLine(
    Canvas canvas,
    LineMetrics metric,
    Size size,
    int index,
    bool isInAnchorArea,
  ) {
    final distance = (index - playIndex).abs();
    // 浏览时取消远端模糊。圆点标记实际播放行，短线标记待跳转行。
    if (isSelecting) {
      final paint = Paint()..color = Colors.white;
      final height = layout.getLineHeight(index == playIndex, index);
      if (index == playIndex) {
        canvas.drawCircle(Offset(-10, height / 2), 3, paint);
      }
      if (isInAnchorArea) {
        canvas.drawRect(
          Rect.fromLTWH(0, height + 3, size.width, 1),
          paint..color = Colors.white38,
        );
      }
    }
    final shouldStaySharp = distance <= 1 || isSelecting;
    if (shouldStaySharp || maxBlurSigma <= 0) {
      super.drawLine(canvas, metric, size, index, isInAnchorArea);
      return;
    }

    final sigma = math.min(maxBlurSigma, blurStep * (distance - 1)).toDouble();
    if (sigma <= 0) {
      super.drawLine(canvas, metric, size, index, isInAnchorArea);
      return;
    }

    // 明确给出图层边界：不传 bounds 时 saveLayer 会按整个歌词视口大小
    // 创建离屏层，可见的十几行模糊歌词每帧就是十几个全屏图层，极易掉帧。
    // 只包住当前行文字 + 模糊扩散留白，效果不变但离屏层缩小到行尺寸。
    final lineWidth = math.max(metric.width, metric.activeWidth);
    final lineHeight =
        math.max(metric.height, metric.activeHeight) + metric.translationHeight;
    const pad = 12.0;
    final bounds = Rect.fromLTWH(
      -pad,
      -pad,
      lineWidth + pad * 2,
      lineHeight + pad * 2,
    );
    canvas.saveLayer(bounds, _blurPaintFor(sigma));
    super.drawLine(canvas, metric, size, index, isInAnchorArea);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _BlurredLyricPainter oldDelegate) {
    return super.shouldRepaint(oldDelegate) ||
        oldDelegate.isSelecting != isSelecting ||
        oldDelegate.maxBlurSigma != maxBlurSigma ||
        oldDelegate.blurStep != blurStep;
  }
}
