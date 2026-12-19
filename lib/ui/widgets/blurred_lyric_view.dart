import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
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
    this.onSelectedCenterChanged,
    this.width,
    this.height,
    this.style,
    this.maxBlurSigma = 6.0,
    this.blurStep = 1.4,
  });

  final LyricController controller;
  final bool playing;
  final VoidCallback? onEmptyTap;

  /// 相对歌词视口的实际行中心，包含换行和译文高度。
  final ValueChanged<double>? onSelectedCenterChanged;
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
  int? _pendingAnchorIndex;
  int? _lastAnchorIndex;
  double? _lastSelectedCenter;
  Timer? _resume;
  bool _dragging = false;
  int _dragGeneration = 0;
  int? _pinnedSelectedIndex;
  Duration? _pinnedSelectedTime;
  late final AnimationController _fling;
  late final VoidCallback _unregisterStopSelection;
  late final VoidCallback _unregisterReset;

  @override
  void initState() {
    super.initState();
    controller.isSelectingNotifier.addListener(_refreshSelection);
    _unregisterStopSelection = controller.registerEvent(
      LyricEvent.stopSelection,
      (_) => _abortSelection(updateScroll: true),
    );
    _unregisterReset = controller.registerEvent(
      LyricEvent.reset,
      (_) => _abortSelection(updateScroll: false),
    );
    _fling = AnimationController.unbounded(vsync: this)
      ..addListener(() {
        if (controller.isSelectingNotifier.value) {
          _moveTo(_fling.value);
        }
      });
  }

  @override
  void dispose() {
    _resume?.cancel();
    controller.isSelectingNotifier.removeListener(_refreshSelection);
    _unregisterStopSelection();
    _unregisterReset();
    _fling.dispose();
    scrollYNotifier.dispose();
    super.dispose();
  }

  void _abortSelection({required bool updateScroll}) {
    _dragGeneration++;
    _fling.stop();
    _resume?.cancel();
    _dragging = false;
    dragScrollY = null;
    _pinnedSelectedIndex = null;
    _pinnedSelectedTime = null;
    _pendingAnchorIndex = null;
    _lastAnchorIndex = null;
    _lastSelectedCenter = null;
    if (!updateScroll) {
      _lines = const {};
    }
    controller.isSelectingNotifier.value = false;
    if (updateScroll) {
      updateScrollY(animate: kIsWeb || defaultTargetPlatform != TargetPlatform.macOS);
    }
  }

  void _refreshSelection() => setState(() {});

  void _scheduleResume() {
    _resume?.cancel();
    if (widget.playing &&
        controller.isSelectingNotifier.value &&
        !_dragging &&
        !_fling.isAnimating) {
      final gen = _dragGeneration;
      _resume = Timer(style.activeAutoResumeDuration, () {
        if (mounted && gen == _dragGeneration) {
          controller.stopSelection();
        }
      });
    }
  }

  double _clampScrollOffset(LyricLayout l, double offset) {
    final active = controller.activeIndexNotifiter.value;
    final last = l.metrics.length - 1;
    // 首尾两句也要能移到选中线，短歌词同样适用。
    final min = l.getLineHeight(active == 0, 0) / 2 - l.selectionAnchorPosition;
    final max =
        contentHeight -
        style.contentPadding.vertical -
        l.getLineHeight(active == last, last) / 2 -
        l.selectionAnchorPosition;
    return offset.clamp(min, math.max(min, max));
  }

  double _scrollOffsetForLine(LyricLayout l, int index) {
    final active = controller.activeIndexNotifiter.value;
    final clamped = index.clamp(0, l.metrics.length - 1);
    var y = 0.0;
    for (var i = 0; i < clamped; i++) {
      y += l.getLineHeight(i == active, i) + style.lineGap;
    }
    final lineHeight = l.getLineHeight(clamped == active, clamped);
    y += l.anchorOffsetY(
      clamped,
      clamped == active,
      lineHeight,
      style.selectionAlignment,
    );
    return y - l.selectionAnchorPosition;
  }

  int? _resolvePinnedIndex(LyricLayout l) {
    final metrics = l.metrics;
    if (metrics.isEmpty) return null;
    final pinnedTime = _pinnedSelectedTime;
    if (pinnedTime != null) {
      var best = 0;
      var bestDiff = (metrics[0].line.start - pinnedTime).abs();
      for (var i = 1; i < metrics.length; i++) {
        final diff = (metrics[i].line.start - pinnedTime).abs();
        if (diff < bestDiff) {
          best = i;
          bestDiff = diff;
        }
      }
      return best;
    }
    final idx = _pinnedSelectedIndex ?? controller.selectedIndexNotifier.value;
    if (idx < 0 || idx >= metrics.length) {
      return idx.clamp(0, metrics.length - 1);
    }
    return idx;
  }

  void _captureSelectedAnchor() {
    if (!controller.isSelectingNotifier.value) return;
    final idx = controller.selectedIndexNotifier.value;
    final lines = controller.lyricNotifier.value?.lines;
    if (lines == null || lines.isEmpty) return;
    final clamped = idx.clamp(0, lines.length - 1);
    _pinnedSelectedIndex = clamped;
    _pinnedSelectedTime = lines[clamped].start;
  }

  void _moveTo(double offset) {
    final l = layout;
    if (l == null || l.metrics.isEmpty) return;
    dragScrollY = _clampScrollOffset(l, offset);
    updateScrollY(animate: false);
    if (offset != dragScrollY && _fling.isAnimating) {
      _fling.stop();
      _scheduleResume();
    }
  }

  void _tap(TapUpDetails tap) {
    final l = layout;
    if (l == null || l.metrics.isEmpty) {
      widget.onEmptyTap?.call();
      return;
    }
    final x = tap.localPosition.dx;
    final y = tap.localPosition.dy;
    final activeIndex = controller.activeIndexNotifiter.value;
    final padLeft = style.contentPadding.left;
    final verticalPad = math.min(style.lineGap * 0.25, 6.0);
    for (final entry in _lines.entries) {
      final index = entry.key;
      if (index < 0 || index >= l.metrics.length) continue;
      if (y < entry.value.top - verticalPad ||
          y > entry.value.bottom + verticalPad) {
        continue;
      }
      final metric = l.metrics[index];
      final textWidth = math.max(
        index == activeIndex ? metric.activeWidth : metric.width,
        metric.translationWidth,
      );
      if (textWidth <= 0) continue;
      final double textLeft;
      if (style.contentAlignment == CrossAxisAlignment.center) {
        textLeft = padLeft + (lyricSize.width - textWidth) / 2;
      } else if (style.contentAlignment == CrossAxisAlignment.end) {
        textLeft = padLeft + (lyricSize.width - textWidth);
      } else {
        textLeft = padLeft;
      }
      // 仅命中歌词文字热区时触发跳转；点击右侧空白或边缘稳定切换底部控件。
      final hitLeft = math.max(0.0, textLeft - 12);
      final hitRight = math.min(
        padLeft + lyricSize.width,
        textLeft + textWidth + 16,
      );
      if (x >= hitLeft && x <= hitRight) {
        controller.notifyEvent(LyricEvent.tapLine, index);
        return;
      }
    }
    widget.onEmptyTap?.call();
  }

  @override
  void updateHighlightWidth() {
    // 播放页逐帧给出歌词时间。对每一帧启动 200ms 补间既让高亮滞后，
    // 又会在 Android/iOS/Windows 上每帧停掉并重建 AnimationController/CurvedAnimation。
    if (!mounted) return;
    final index = controller.activeIndexNotifiter.value;
    final metrics = layout?.metrics;
    final words = metrics != null && index >= 0 && index < metrics.length
        ? metrics[index].words
        : null;
    if (words == null || words.isEmpty) {
      activeHighlightWidthNotifier.value = 0;
      return;
    }
    final time =
        controller.progressNotifier.value +
        Duration(milliseconds: controller.lyricOffset);
    var width = 0.0;
    for (final metric in words) {
      final word = metric.word;
      if (time < word.start) continue;
      final end = word.end;
      if (end == null || time >= end) {
        width += metric.highlightWidth;
      } else {
        width +=
            metric.highlightWidth *
            (time - word.start).inMicroseconds /
            (end - word.start).inMicroseconds;
      }
    }
    final last = words.last.word;
    if (last.end != null && time >= last.end!) {
      width += style.activeHighlightExtraFadeWidth;
    }
    activeHighlightWidthNotifier.value = width;
  }

  @override
  void onLayoutChange(LyricLayout layout) {
    super.onLayoutChange(layout);
    updateHighlightWidth();
    if (controller.isSelectingNotifier.value && layout.metrics.isNotEmpty) {
      final targetIndex = _resolvePinnedIndex(layout);
      if (targetIndex != null) {
        dragScrollY = _clampScrollOffset(
          layout,
          _scrollOffsetForLine(layout, targetIndex),
        );
        controller.selectedIndexNotifier.value = targetIndex;
      } else if (dragScrollY != null) {
        dragScrollY = _clampScrollOffset(layout, dragScrollY!);
      }
      _pinnedSelectedIndex = null;
      _pinnedSelectedTime = null;
    } else {
      dragScrollY = null;
    }
    updateScrollY(animate: false);
  }

  @override
  void didUpdateWidget(covariant BlurredLyricView oldWidget) {
    if (widget.playing != oldWidget.playing) _scheduleResume();
    if (widget.style != oldWidget.style ||
        widget.maxBlurSigma != oldWidget.maxBlurSigma ||
        widget.blurStep != oldWidget.blurStep) {
      _captureSelectedAnchor();
      onStyleChange();
    }
    super.didUpdateWidget(oldWidget);
  }

  // macOS 的鼠标滚轮和部分触控板发送离散滚动事件，不经过拖动手势。
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dy == 0 ||
        _dragging ||
        (layout?.metrics.isEmpty ?? true)) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted) return;
      _dragGeneration++;
      _fling.stop();
      controller.isSelectingNotifier.value = true;
      _moveTo(scrollY + event.scrollDelta.dy);
      _scheduleResume();
    });
  }

  @override
  Widget build(BuildContext context) {
    final gestures = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: _tap,
      onVerticalDragDown: (_) {
        _fling.stop();
        _resume?.cancel();
      },
      onVerticalDragStart: (_) {
        _dragGeneration++;
        _dragging = true;
        controller.isSelectingNotifier.value = true;
        _moveTo(scrollY);
      },
      onVerticalDragUpdate: (d) {
        if (!_dragging) return;
        _moveTo(scrollY - d.delta.dy);
      },
      onVerticalDragCancel: () {
        // 点空白也会先触发 dragDown 并取消计时，即使没进入拖动也要恢复计时。
        _dragging = false;
        _scheduleResume();
      },
      onVerticalDragEnd: (d) {
        if (!_dragging) return;
        _dragging = false;
        final gen = _dragGeneration;
        _fling
            .animateWith(
              ClampingScrollSimulation(
                position: scrollY,
                velocity: -d.velocity.pixelsPerSecond.dy,
              ),
            )
            .then((_) {
              if (mounted && gen == _dragGeneration) {
                _scheduleResume();
              }
            });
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
              void handleAnchorIndexChange(int index) {
                // LyricPainter.paint 先触发 onAnchorIndexChange 再触发
                // onShowLineRectsChange；先暂存索引，待当帧 _lines 更新后再去重派发。
                _pendingAnchorIndex = index;
              }

              void handleShowLineRectsChange(Map<int, Rect> rects) {
                _lines = rects;
                final index = _pendingAnchorIndex;
                _pendingAnchorIndex = null;
                if (index == null) return;
                final isSelecting = controller.isSelectingNotifier.value;
                final rect = _lines[index];
                final center = isSelecting ? rect?.center.dy : null;
                if (index == _lastAnchorIndex &&
                    center == _lastSelectedCenter) {
                  return;
                }
                _lastAnchorIndex = index;
                _lastSelectedCenter = center;
                scheduleMicrotask(() {
                  if (!mounted) return;
                  controller.selectedIndexNotifier.value = index;
                  final currentRect = _lines[index];
                  if (currentRect != null &&
                      controller.isSelectingNotifier.value) {
                    _lastSelectedCenter = currentRect.center.dy;
                    widget.onSelectedCenterChanged?.call(
                      currentRect.center.dy,
                    );
                  }
                });
              }

              Widget result = buildLineSwitch((context, switchState) {
                return ValueListenableBuilder<int>(
                  valueListenable: controller.activeIndexNotifiter,
                  builder: (context, playIndex, _) {
                    return ValueListenableBuilder<double>(
                      valueListenable: scrollYNotifier,
                      builder: (context, scrollY, _) {
                        final isSelecting =
                            controller.isSelectingNotifier.value;
                        // 将静止的非当前模糊行与逐帧更新的当前高亮行拆分为两个独立
                        // RepaintBoundary：演唱期间 60~120Hz 高亮推进不再每帧重算
                        // 6~12 行高斯模糊 saveLayer。
                        final staticLayer = RepaintBoundary(
                          child: CustomPaint(
                            painter: _StaticBlurredLinesPainter(
                              layout: layout!,
                              playIndex: playIndex,
                              scrollY: scrollY,
                              switchState: switchState,
                              isSelecting: isSelecting,
                              style: style,
                              maxBlurSigma: widget.maxBlurSigma,
                              blurStep: widget.blurStep,
                              onShowLineRectsChange: handleShowLineRectsChange,
                              onAnchorIndexChange: handleAnchorIndexChange,
                            ),
                            size: lyricSize,
                          ),
                        );
                        return Stack(
                          fit: StackFit.passthrough,
                          children: [
                            staticLayer,
                            RepaintBoundary(
                              child: buildActiveHighlightWidth((double value) {
                                return CustomPaint(
                                  painter: _BlurredLyricPainter(
                                    layout: layout!,
                                    onShowLineRectsChange: (_) {},
                                    style: style,
                                    playIndex: playIndex,
                                    activeHighlightWidth: value,
                                    isSelecting: isSelecting,
                                    scrollY: scrollY,
                                    onAnchorIndexChange: (_) {},
                                    switchState: switchState,
                                    maxBlurSigma: widget.maxBlurSigma,
                                    blurStep: widget.blurStep,
                                    paintActiveOnly: true,
                                  ),
                                  size: lyricSize,
                                );
                              }),
                            ),
                          ],
                        );
                      },
                    );
                  },
                );
              });
              result = wrapMaskIfNeed(result);
              return result;
            },
          ),
        ),
      ),
    );
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
      return Listener(onPointerSignal: _onPointerSignal, child: gestures);
    }
    return gestures;
  }
}

class _StaticBlurredLinesPainter extends CustomPainter {
  _StaticBlurredLinesPainter({
    required this.layout,
    required this.playIndex,
    required this.scrollY,
    required this.onAnchorIndexChange,
    required this.switchState,
    required this.isSelecting,
    required this.onShowLineRectsChange,
    required this.style,
    required this.maxBlurSigma,
    required this.blurStep,
  });

  final LyricLayout layout;
  final int playIndex;
  final double scrollY;
  final void Function(int) onAnchorIndexChange;
  final LyricLineSwitchState switchState;
  final bool isSelecting;
  final void Function(Map<int, Rect>) onShowLineRectsChange;
  final LyricStyle style;
  final double maxBlurSigma;
  final double blurStep;

  @override
  void paint(Canvas canvas, Size size) {
    final delegate = _BlurredLyricPainter(
      layout: layout,
      playIndex: playIndex,
      scrollY: scrollY,
      onAnchorIndexChange: onAnchorIndexChange,
      activeHighlightWidth: 0,
      switchState: switchState,
      isSelecting: isSelecting,
      onShowLineRectsChange: onShowLineRectsChange,
      style: style,
      maxBlurSigma: maxBlurSigma,
      blurStep: blurStep,
      paintNonActiveOnly: true,
    );
    delegate.paint(canvas, size);
  }

  @override
  bool shouldRepaint(covariant _StaticBlurredLinesPainter oldDelegate) {
    return oldDelegate.layout != layout ||
        oldDelegate.style != style ||
        oldDelegate.playIndex != playIndex ||
        oldDelegate.scrollY != scrollY ||
        oldDelegate.switchState != switchState ||
        oldDelegate.isSelecting != isSelecting ||
        oldDelegate.maxBlurSigma != maxBlurSigma ||
        oldDelegate.blurStep != blurStep;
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
    this.paintActiveOnly = false,
    this.paintNonActiveOnly = false,
  });

  final double maxBlurSigma;
  final double blurStep;
  final bool paintActiveOnly;
  final bool paintNonActiveOnly;
  bool _inPaint = false;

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
  void paint(Canvas canvas, Size size) {
    _inPaint = true;
    try {
      super.paint(canvas, size);
    } finally {
      _inPaint = false;
    }
  }

  @override
  void drawLine(
    Canvas canvas,
    LineMetrics metric,
    Size size,
    int index,
    bool isInAnchorArea,
  ) {
    if (_inPaint) {
      if (paintActiveOnly && index != playIndex) return;
      if (paintNonActiveOnly && index == playIndex) return;
    }
    final distance = (index - playIndex).abs();
    // 浏览时取消远端模糊，采用无痕展示；仅用轻量化左侧竖条标记实际播放行，避免多余横线。
    if (isSelecting && index == playIndex) {
      final height = layout.getLineHeight(true, index);
      final indicatorHeight = math.min(height * 0.48, 18.0);
      final indicatorTop = (height - indicatorHeight) / 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(-11, indicatorTop, 3, indicatorHeight),
          const Radius.circular(2),
        ),
        Paint()..color = Colors.white.withValues(alpha: 0.85),
      );
    }
    final shouldStaySharp = distance <= 1 || isSelecting;
    if (shouldStaySharp || maxBlurSigma <= 0) {
      // 选中行的纯白底色会盖住当前行尚未唱到的文字；当前行已有定位竖条。
      final keepProgress = !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.macOS &&
          index == playIndex &&
          metric.words?.isNotEmpty == true;
      super.drawLine(canvas, metric, size, index, isInAnchorArea && !keepProgress);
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
        oldDelegate.blurStep != blurStep ||
        oldDelegate.paintActiveOnly != paintActiveOnly ||
        oldDelegate.paintNonActiveOnly != paintNonActiveOnly;
  }
}
