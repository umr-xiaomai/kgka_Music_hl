import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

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

  /// 仅用于 Debug/测试观测绘制次数与模糊缓存命中，Release/Profile 中完全剥离。
  @visibleForTesting
  static VoidCallback? debugOnStaticPaint;

  @visibleForTesting
  static VoidCallback? debugOnActivePaint;

  @visibleForTesting
  static ValueChanged<int>? debugOnFirstLayoutLine;

  @visibleForTesting
  static VoidCallback? debugOnBlurCacheHit;

  @visibleForTesting
  static VoidCallback? debugOnBlurCacheCreate;

  @override
  State<BlurredLyricView> createState() => _BlurredLyricViewState();
}

class _BlurredLyricViewState extends State<BlurredLyricView>
    with
        TickerProviderStateMixin,
        LyricLayoutMixin,
        LyricScrollMixin,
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
  Float64List _prefixNormalY = Float64List(0);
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
  late Listenable _staticRepaintListenable;
  late Listenable _activeRepaintListenable;
  final _StyledTextPainterCache _textPainterCache = _StyledTextPainterCache();
  final _BlurredLineImageCache _blurCache = _BlurredLineImageCache();
  final _FadeShaderCache _fadeShaderCache = _FadeShaderCache();

  @override
  void initState() {
    super.initState();
    _rebuildRepaintListenables();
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

  void _rebuildRepaintListenables() {
    _staticRepaintListenable = Listenable.merge([
      controller.activeIndexNotifiter,
      scrollYNotifier,
      controller.isSelectingNotifier,
    ]);
    _activeRepaintListenable = Listenable.merge([
      controller.activeIndexNotifiter,
      activeHighlightWidthNotifier,
      scrollYNotifier,
      controller.isSelectingNotifier,
    ]);
  }

  @override
  void dispose() {
    _resume?.cancel();
    _unregisterStopSelection();
    _unregisterReset();
    _fling.dispose();
    scrollYNotifier.dispose();
    _blurCache.dispose();
    _textPainterCache.dispose();
    _fadeShaderCache.clear();
    final currentLayout = layout;
    layout = null;
    _disposeLayoutPainters(currentLayout, null);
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
      updateScrollY(
        animate: kIsWeb || defaultTargetPlatform != TargetPlatform.macOS,
      );
    }
  }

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
    var y = _prefixNormalY[clamped];
    if (active >= 0 && active < clamped) y += _activeDelta(l, active);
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
  void updateTotalHeight() {
    final l = layout;
    if (l == null || l.metrics.isEmpty) return super.updateTotalHeight();
    contentHeight =
        _prefixNormalY.last -
        l.style.lineGap +
        l.style.contentPadding.vertical +
        _activeDelta(l, controller.activeIndexNotifiter.value);
  }

  @override
  double calcActiveLineOffsetY() {
    final l = layout;
    final index = controller.activeIndexNotifiter.value;
    if (l == null || index < 0 || index >= l.metrics.length) {
      return super.calcActiveLineOffsetY();
    }
    final height = l.getLineHeight(true, index);
    final offset = math.max(
      -l.style.contentPadding.top,
      _prefixNormalY[index] +
          l.anchorOffsetY(index, true, height, style.activeAlignment) -
          l.activeAnchorPosition,
    );
    if (l.activeAnchorPosition >= l.selectionAnchorPosition) return offset;
    final anchor = l.anchorOffsetY(
      index,
      true,
      height,
      style.selectionAlignment,
    );
    return math.min(
      offset,
      contentHeight -
          style.contentPadding.vertical -
          l.selectionAnchorPosition -
          (height - anchor),
    );
  }

  @override
  void systemFontsDidChange() {
    if (layout != null) computeLyricLayout();
  }

  @override
  void computeLyricLayout() {
    final model = controller.lyricNotifier.value;
    if (model == null) return;
    final active = controller.activeIndexNotifiter.value;
    final result = LyricLayout.compute(LyricModel(lines: []), style, lyricSize);
    for (var i = 0; i < model.lines.length; i++) {
      final line = model.lines[i];
      result.metrics.add(
        i == active
            ? _measureFullLine(line, result)
            : _NormalLine.measure(line, result),
      );
    }
    controller.anchorPositionNotifier.value = result.selectionAnchorPosition;
    onLayoutChange(result);
  }

  @override
  void updateHighlightWidth() {
    // 播放页逐帧给出歌词时间。对每一帧启动 200ms 补间既让高亮滞后，
    // 又会在 Android/iOS/Windows 上每帧停掉并重建 AnimationController/CurvedAnimation。
    if (!mounted) return;
    final index = controller.activeIndexNotifiter.value;
    final l = layout;
    final words = l != null && index >= 0 && index < l.metrics.length
        ? _ensureLineLayout(l, index).words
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
    final prevLayout = this.layout;
    _blurCache.clear();
    _textPainterCache.clear();
    _prefixNormalY = _computePrefixNormalY(layout);
    super.onLayoutChange(layout);
    _disposeLayoutPainters(prevLayout, layout);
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
    if (widget.controller != oldWidget.controller) {
      _rebuildRepaintListenables();
    }
    if (widget.playing != oldWidget.playing) _scheduleResume();
    final styleChanged = !_stylesEquivalent(oldWidget.style, widget.style);
    final blurChanged =
        widget.maxBlurSigma != oldWidget.maxBlurSigma ||
        widget.blurStep != oldWidget.blurStep;
    if (styleChanged || blurChanged) {
      _blurCache.clear();
      _textPainterCache.clear();
      _captureSelectedAnchor();
      if (styleChanged) {
        computeLyricLayout();
      }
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

  void _handleAnchorIndexChange(int index) {
    // 先暂存锚点索引，待当帧 _lines 更新后再去重派发。
    _pendingAnchorIndex = index;
  }

  void _handleShowLineRectsChange(Map<int, Rect> rects) {
    _lines = rects;
    final index = _pendingAnchorIndex;
    _pendingAnchorIndex = null;
    if (index == null) return;
    final isSelecting = controller.isSelectingNotifier.value;
    final rect = _lines[index];
    final center = isSelecting ? rect?.center.dy : null;
    if (index == _lastAnchorIndex && center == _lastSelectedCenter) {
      return;
    }
    _lastAnchorIndex = index;
    _lastSelectedCenter = center;
    scheduleMicrotask(() {
      if (!mounted) return;
      controller.selectedIndexNotifier.value = index;
      final currentRect = _lines[index];
      if (currentRect != null && controller.isSelectingNotifier.value) {
        _lastSelectedCenter = currentRect.center.dy;
        widget.onSelectedCenterChanged?.call(currentRect.center.dy);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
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
              final currentLayout = layout;
              if (currentLayout == null) return const SizedBox.shrink();

              return buildLineSwitch((context, switchState) {
                // 静止的非当前模糊行与逐帧推进的当前高亮行拆分为独立 RepaintBoundary，
                // 两者通过 CustomPainter.repaint 直接驱动绘制，避免 60~120Hz 高亮或滚动
                // 期间逐帧触发 Widget.build/layout 与整视口 ShaderMask 重合。
                final staticLayer = RepaintBoundary(
                  child: CustomPaint(
                    painter: _StaticBlurredLinesPainter(
                      layout: currentLayout,
                      prefixNormalY: _prefixNormalY,
                      activeIndexListenable: controller.activeIndexNotifiter,
                      scrollYListenable: scrollYNotifier,
                      isSelectingListenable: controller.isSelectingNotifier,
                      repaint: _staticRepaintListenable,
                      switchState: switchState,
                      style: style,
                      maxBlurSigma: widget.maxBlurSigma,
                      blurStep: widget.blurStep,
                      devicePixelRatio: dpr,
                      blurCache: _blurCache,
                      textPainterCache: _textPainterCache,
                      fadeShaderCache: _fadeShaderCache,
                      onShowLineRectsChange: _handleShowLineRectsChange,
                      onAnchorIndexChange: _handleAnchorIndexChange,
                    ),
                    size: lyricSize,
                  ),
                );
                final activeLayer = RepaintBoundary(
                  child: CustomPaint(
                    painter: _ActiveLyricPainter(
                      layout: currentLayout,
                      prefixNormalY: _prefixNormalY,
                      activeIndexListenable: controller.activeIndexNotifiter,
                      activeHighlightWidthListenable:
                          activeHighlightWidthNotifier,
                      scrollYListenable: scrollYNotifier,
                      isSelectingListenable: controller.isSelectingNotifier,
                      repaint: _activeRepaintListenable,
                      switchState: switchState,
                      style: style,
                      textPainterCache: _textPainterCache,
                      fadeShaderCache: _fadeShaderCache,
                    ),
                    size: lyricSize,
                  ),
                );
                return Stack(
                  fit: StackFit.passthrough,
                  children: [staticLayer, activeLayer],
                );
              });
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

double _activeDelta(LyricLayout layout, int active) =>
    layout.getLineHeight(true, active) - layout.getLineHeight(false, active);

Float64List _computePrefixNormalY(LyricLayout layout) {
  final metrics = layout.metrics;
  final lineGap = layout.style.lineGap;
  final table = Float64List(metrics.length + 1);
  var y = 0.0;
  for (var i = 0; i < metrics.length; i++) {
    table[i] = y;
    y += layout.getLineHeight(false, i) + lineGap;
  }
  table[metrics.length] = y;
  return table;
}

// 只有当前句和淡出中的上一句需要遮罩及逐字信息，跳播也在滚动前完成排版。
LineMetrics _ensureLineLayout(LyricLayout layout, int index) {
  final previous = layout.metrics[index];
  if (previous is! _NormalLine) return previous;
  final measured = _measureFullLine(previous.line, layout);
  layout.metrics[index] = measured;
  _disposeMetric(previous);
  return measured;
}

LineMetrics _measureFullLine(LyricLine line, LyricLayout layout) =>
    LyricLayout.compute(
      LyricModel(lines: [line]),
      layout.style,
      layout.viewSize,
    ).metrics.single;

class _NormalLine extends LineMetrics {
  _NormalLine(
    LyricLine line,
    TextPainter main,
    TextPainter translation,
    this._style,
    this._maxWidth,
  ) : super(
        line: line,
        width: main.width,
        height: main.height,
        translationWidth: line.translation == null ? 0 : translation.width,
        translationHeight: line.translation == null ? 0 : translation.height,
        textPainter: main,
        translationTextPainter: translation,
        // 普通行只持有正文和译文，不创建两份额外的遮罩。
        activeWidth: 0,
        activeHeight: 0,
        activeTextPainter: main,
        textMaskPainter: main,
        activeMaskPainter: main,
        metrics: const [],
        activeMetrics: const [],
      );

  final LyricStyle _style;
  final double _maxWidth;

  // 静态行进入视口时只需放大后的尺寸来确定模糊和渐隐边界。
  late final Size _activeSize = _measureActiveSize();
  Size _measureActiveSize() {
    final painter = TextPainter(
      text: TextSpan(text: line.text, style: _style.activeStyle),
      textAlign: _style.lineTextAlign,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: _maxWidth);
    final size = painter.size;
    painter.dispose();
    return size;
  }

  @override
  double get activeWidth => _activeSize.width;

  @override
  double get activeHeight => _activeSize.height;

  factory _NormalLine.measure(LyricLine line, LyricLayout layout) {
    final style = layout.style;
    TextPainter measure(String? text, TextStyle textStyle) {
      final painter = TextPainter(
        textAlign: style.lineTextAlign,
        textDirection: TextDirection.ltr,
      );
      if (text != null) {
        painter.text = TextSpan(text: text, style: textStyle);
        painter.layout(maxWidth: layout.viewSize.width);
      }
      return painter;
    }

    return _NormalLine(
      line,
      measure(line.text, style.textStyle),
      measure(line.translation, style.translationStyle),
      style,
      layout.viewSize.width,
    );
  }
}

void _disposeLayoutPainters(LyricLayout? prev, LyricLayout? next) {
  if (prev == null || identical(prev, next)) return;
  for (final metric in prev.metrics) {
    _disposeMetric(metric);
  }
}

void _disposeMetric(LineMetrics metric) {
  metric.textPainter.dispose();
  if (metric is! _NormalLine) {
    metric.activeTextPainter.dispose();
    metric.textMaskPainter.dispose();
    metric.activeMaskPainter.dispose();
  }
  metric.translationTextPainter.dispose();
}

bool _stylesEquivalent(LyricStyle? a, LyricStyle? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.textStyle == b.textStyle &&
      a.activeStyle == b.activeStyle &&
      a.translationStyle == b.translationStyle &&
      a.lineTextAlign == b.lineTextAlign &&
      a.lineGap == b.lineGap &&
      a.contentAlignment == b.contentAlignment &&
      a.translationLineGap == b.translationLineGap &&
      a.contentPadding == b.contentPadding &&
      a.selectionAnchorPosition == b.selectionAnchorPosition &&
      a.activeAnchorPosition == b.activeAnchorPosition &&
      a.fadeRange == b.fadeRange &&
      a.scrollDuration == b.scrollDuration &&
      a.selectionAlignment == b.selectionAlignment &&
      a.activeAlignment == b.activeAlignment &&
      mapEquals(a.scrollDurations, b.scrollDurations) &&
      a.selectedColor == b.selectedColor &&
      a.selectedTranslationColor == b.selectedTranslationColor &&
      a.selectionAutoResumeDuration == b.selectionAutoResumeDuration &&
      a.activeAutoResumeDuration == b.activeAutoResumeDuration &&
      a.selectionAutoResumeMode == b.selectionAutoResumeMode &&
      a.activeHighlightColor == b.activeHighlightColor &&
      a.activeHighlightGradient == b.activeHighlightGradient &&
      a.activeHighlightExtraFadeWidth == b.activeHighlightExtraFadeWidth &&
      a.enableSwitchAnimation == b.enableSwitchAnimation &&
      a.switchEnterDuration == b.switchEnterDuration &&
      a.switchExitDuration == b.switchExitDuration &&
      a.switchEnterCurve == b.switchEnterCurve &&
      a.switchExitCurve == b.switchExitCurve &&
      a.scrollCurve == b.scrollCurve &&
      a.scrollAnimationBuilder == b.scrollAnimationBuilder &&
      a.translationActiveColor == b.translationActiveColor &&
      a.disableTouchEvent == b.disableTouchEvent &&
      a.activeLineOnly == b.activeLineOnly;
}

({double top, double bottom})? _resolveFadeFractions(
  FadeRange? fadeRange,
  double height,
) {
  if (fadeRange == null || height <= 0) return null;
  var top = fadeRange.top;
  var bottom = fadeRange.bottom;
  if (top > 1) top = top / height;
  if (bottom > 1) bottom = bottom / height;
  top = top.clamp(0.0, 1.0).toDouble();
  bottom = bottom.clamp(0.0, 1.0).toDouble();
  if (top <= 0 && bottom <= 0) return null;
  return (top: top, bottom: bottom);
}

class _FadeShaderCache {
  double _width = -1;
  double _height = -1;
  double _top = -1;
  double _bottom = -1;
  ui.Shader? _shader;
  final Paint _maskPaint = Paint()..blendMode = BlendMode.dstIn;

  Paint maskPaintFor(Size size, double top, double bottom) {
    if (_shader == null ||
        _width != size.width ||
        _height != size.height ||
        _top != top ||
        _bottom != bottom) {
      _width = size.width;
      _height = size.height;
      _top = top;
      _bottom = bottom;
      _shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: const [
          Colors.transparent,
          Colors.black,
          Colors.black,
          Colors.transparent,
        ],
        stops: [0.0, top, 1.0 - bottom, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
      _maskPaint.shader = _shader;
    }
    return _maskPaint;
  }

  void clear() {
    _shader = null;
    _maskPaint.shader = null;
    _width = -1;
    _height = -1;
    _top = -1;
    _bottom = -1;
  }
}

enum _TextPainterSlot {
  activeTranslation,
  selectedMain,
  selectedTranslation,
  switchEnterMain,
  switchEnterTranslation,
  switchExitMain,
  switchExitTranslation,
}

class _CachedStyledPainter {
  _CachedStyledPainter({
    required this.index,
    required this.sourcePainter,
    required this.colorValue,
    required this.maxWidth,
    required this.painter,
  });

  final int index;
  final TextPainter sourcePainter;
  final int colorValue;
  final double maxWidth;
  final TextPainter painter;
}

/// 缓存变色后的 TextPainter，避免每帧反复改写原 TextPainter.text 触发
/// SkParagraph / HarfBuzz 重复排版与原生 Paragraph 句柄抖动。
class _StyledTextPainterCache {
  final Map<_TextPainterSlot, _CachedStyledPainter> _slots = {};

  TextPainter obtain({
    required _TextPainterSlot slot,
    required int index,
    required TextPainter sourcePainter,
    required TextSpan sourceSpan,
    required Color color,
    required double maxWidth,
  }) {
    final colorValue = color.toARGB32();
    final existing = _slots[slot];
    if (existing != null &&
        existing.index == index &&
        // 同一预选句变为当前句时颜色不变，但字号和换行已变。
        identical(existing.sourcePainter, sourcePainter) &&
        existing.colorValue == colorValue &&
        existing.maxWidth == maxWidth) {
      return existing.painter;
    }
    existing?.painter.dispose();
    final painter = TextPainter(
      text: TextSpan(
        text: sourceSpan.text,
        style: sourceSpan.style!.copyWith(color: color),
      ),
      textAlign: sourcePainter.textAlign,
      textDirection: sourcePainter.textDirection,
    )..layout(maxWidth: maxWidth);
    _slots[slot] = _CachedStyledPainter(
      index: index,
      sourcePainter: sourcePainter,
      colorValue: colorValue,
      maxWidth: maxWidth,
      painter: painter,
    );
    return painter;
  }

  void clear() {
    for (final entry in _slots.values) {
      entry.painter.dispose();
    }
    _slots.clear();
  }

  void dispose() => clear();
}

class _CachedBlurredLine {
  _CachedBlurredLine({
    required this.image,
    required this.srcRect,
    required this.dstRect,
  });

  final ui.Image image;
  final Rect srcRect;
  final Rect dstRect;
}

/// 按 `(lineIndex, sigma)` 缓存高斯模糊后的行位图（带严格 LRU 与完整释放），
/// 消除 480ms 行滚动动画期间每帧对 6~10 行重复执行 GPU 模糊 saveLayer。
class _BlurredLineImageCache {
  static const int _maxEntries = 24;
  Duration? _lastCreationFrame;

  LyricLayout? _layout;
  LyricStyle? _style;
  int _dprKey = -1;
  double _viewWidth = -1;
  final LinkedHashMap<int, _CachedBlurredLine> _entries = LinkedHashMap();

  void _syncScope(
    LyricLayout layout,
    LyricStyle style,
    int dprKey,
    double viewWidth,
  ) {
    if (identical(_layout, layout) &&
        _stylesEquivalent(_style, style) &&
        _dprKey == dprKey &&
        _viewWidth == viewWidth) {
      return;
    }
    clear();
    _layout = layout;
    _style = style;
    _dprKey = dprKey;
    _viewWidth = viewWidth;
  }

  _CachedBlurredLine? obtain({
    required LyricLayout layout,
    required LyricStyle style,
    required int index,
    required double sigma,
    required double dpr,
    required double viewWidth,
    required Rect bounds,
    required void Function(Canvas canvas) drawContent,
  }) {
    final safeDpr = dpr.isFinite && dpr > 0 ? dpr : 1.0;
    final dprKey = (safeDpr * 100).round();
    _syncScope(layout, style, dprKey, viewWidth);

    final sigmaKey = (sigma * 100).round();
    final cacheKey = (index << 16) ^ (sigmaKey & 0xFFFF);
    final existing = _entries.remove(cacheKey);
    if (existing != null) {
      _entries[cacheKey] = existing;
      assert(() {
        BlurredLyricView.debugOnBlurCacheHit?.call();
        return true;
      }());
      return existing;
    }

    final pw = (bounds.width * safeDpr).ceil();
    final ph = (bounds.height * safeDpr).ceil();
    if (pw <= 0 || ph <= 0 || pw > 4096 || ph > 2048) {
      return null;
    }

    // Android 换行时多行同时改变模糊半径。分帧生成位图，其余行本帧仍实时绘制。
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      final frame = WidgetsBinding.instance.currentSystemFrameTimeStamp;
      if (frame == _lastCreationFrame) return null;
      _lastCreationFrame = frame;
    }

    ui.Picture? picture;
    try {
      final recorder = ui.PictureRecorder();
      final recordCanvas = Canvas(recorder);
      recordCanvas.scale(safeDpr, safeDpr);
      recordCanvas.translate(-bounds.left, -bounds.top);
      recordCanvas.saveLayer(bounds, _LyricDrawHelper.blurPaintFor(sigma));
      drawContent(recordCanvas);
      recordCanvas.restore();
      picture = recorder.endRecording();
      final image = picture.toImageSync(pw, ph);
      assert(() {
        BlurredLyricView.debugOnBlurCacheCreate?.call();
        return true;
      }());
      picture.dispose();
      picture = null;

      while (_entries.length >= _maxEntries) {
        final oldestKey = _entries.keys.first;
        final evicted = _entries.remove(oldestKey);
        evicted?.image.dispose();
      }

      final created = _CachedBlurredLine(
        image: image,
        srcRect: Rect.fromLTWH(0, 0, pw.toDouble(), ph.toDouble()),
        dstRect: Rect.fromLTWH(
          bounds.left,
          bounds.top,
          pw / safeDpr,
          ph / safeDpr,
        ),
      );
      _entries[cacheKey] = created;
      return created;
    } catch (_) {
      picture?.dispose();
      return null;
    }
  }

  void clear() {
    for (final entry in _entries.values) {
      entry.image.dispose();
    }
    _entries.clear();
    _layout = null;
    _style = null;
    _dprKey = -1;
    _viewWidth = -1;
  }

  void dispose() => clear();
}

class _LyricDrawHelper {
  static final Paint _layerPaint = Paint();
  static final Paint _indicatorPaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.85);
  static final Paint _blurImagePaint = Paint()
    ..filterQuality = FilterQuality.low;
  static final Map<int, Paint> _blurPaintCache = {};

  static Paint blurPaintFor(double sigma) {
    final key = (sigma * 100).round();
    return _blurPaintCache.putIfAbsent(
      key,
      () =>
          Paint()
            ..imageFilter = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
    );
  }

  static double calcContentAlignOffset(
    LyricLayout layout,
    double contentWidth,
    double containerWidth,
  ) {
    switch (layout.style.contentAlignment) {
      case CrossAxisAlignment.start:
        return 0;
      case CrossAxisAlignment.end:
        return containerWidth - contentWidth;
      case CrossAxisAlignment.center:
        return (containerWidth - contentWidth) / 2;
      default:
        return 0;
    }
  }

  static double handleSwitchAnimation(
    Canvas canvas,
    LyricLayout layout,
    LineMetrics metric,
    int index,
    LyricLineSwitchState switchState,
    TextPainter painter,
  ) {
    if (layout.style.enableSwitchAnimation != true) return 0;
    double calcTranslateX(double contentWidth) {
      if (layout.style.contentAlignment == CrossAxisAlignment.center) {
        return contentWidth / 2;
      }
      if (layout.style.contentAlignment == CrossAxisAlignment.end) {
        return contentWidth;
      }
      return 0.0;
    }

    final transX = calcTranslateX(painter.width);
    if (index == switchState.enterIndex) {
      final enterAnimationValue = switchState.enterAnimationValue;
      final fromHeight = metric.height;
      final toHeight = metric.activeHeight;
      if (toHeight > 0) {
        final transY = toHeight;
        canvas.translate(transX, transY);
        canvas.scale(
          1 - ((toHeight - fromHeight) / toHeight) * (1 - enterAnimationValue),
        );
        canvas.translate(-transX, -transY);
      }
    }
    if (index == switchState.exitIndex) {
      final exitAnimationValue = switchState.exitAnimationValue;
      final fromHeight = metric.activeHeight;
      final toHeight = metric.height;
      if (fromHeight > 0) {
        canvas.translate(transX, 0.0);
        final scale =
            ((fromHeight - toHeight) / fromHeight) * (1 - exitAnimationValue);
        canvas.scale(1 + scale);
        canvas.translate(-transX, 0.0);
        return toHeight * scale;
      }
    }
    return 0;
  }

  static bool _maskRgbMatches(TextPainter maskPainter, Color highlightColor) {
    final span = maskPainter.text;
    if (span is! TextSpan) return false;
    final maskColor = span.style?.color;
    if (maskColor == null) return false;
    return (maskColor.toARGB32() & 0x00FFFFFF) ==
        (highlightColor.toARGB32() & 0x00FFFFFF);
  }

  static void _noopAnchorIndex(int _) {}
  static void _noopShowLineRects(Map<int, Rect> _) {}

  static void drawHighlight(
    Canvas canvas,
    Size size,
    LyricLayout layout,
    LyricStyle style,
    int playIndex,
    LyricLineSwitchState switchState,
    bool isSelecting,
    TextPainter maskPainter,
    List<ui.LineMetrics> metrics, {
    double highlightTotalWidth = 0,
    double animationOpacity = 1.0,
  }) {
    if (highlightTotalWidth < 0 || animationOpacity <= 0 || metrics.isEmpty) {
      return;
    }
    final activeHighlightColor = layout.style.activeHighlightColor;
    final activeHighlightGradient = layout.style.activeHighlightGradient;
    if (activeHighlightColor == null && activeHighlightGradient == null) {
      return;
    }

    final extraFadeWidth = style.activeHighlightExtraFadeWidth;
    final highlightFullMode = highlightTotalWidth == double.infinity;

    // 稳态纯色逐字高亮快路径：直接裁剪已排版好的不透明 maskPainter 绘制，
    // 消除每帧双层 saveLayer(BlendMode.dstIn) 与 LinearGradient Shader 分配。
    if (activeHighlightGradient == null &&
        activeHighlightColor != null &&
        extraFadeWidth <= 0 &&
        _maskRgbMatches(maskPainter, activeHighlightColor)) {
      final effectiveAlpha = (activeHighlightColor.a * animationOpacity).clamp(
        0.0,
        1.0,
      );
      if (effectiveAlpha <= 0) return;

      const pad = 2.0;
      var accWidth = 0.0;
      double? prevBottom;
      final clipRects = <Rect>[];
      Rect? unionBounds;

      for (final line in metrics) {
        var top = line.baseline - line.ascent;
        final bottom = line.baseline + line.descent;
        if (prevBottom != null && top < prevBottom) {
          top = prevBottom;
        }
        if (bottom <= top) {
          accWidth += line.width;
          if (!highlightFullMode && highlightTotalWidth <= accWidth) break;
          continue;
        }

        if (highlightFullMode) {
          final rect = Rect.fromLTRB(
            line.left - pad,
            top,
            line.left + line.width,
            bottom,
          );
          clipRects.add(rect);
          unionBounds = unionBounds == null
              ? rect
              : unionBounds.expandToInclude(rect);
          prevBottom = bottom;
          accWidth += line.width;
          continue;
        }

        final fadeEnd = highlightTotalWidth - accWidth;
        if (fadeEnd <= 0) break;
        final clampedEnd = fadeEnd.clamp(0.0, line.width);
        if (clampedEnd > 0) {
          final rect = Rect.fromLTRB(
            line.left - pad,
            top,
            line.left + clampedEnd,
            bottom,
          );
          clipRects.add(rect);
          unionBounds = unionBounds == null
              ? rect
              : unionBounds.expandToInclude(rect);
        }
        prevBottom = bottom;
        accWidth += line.width;
        if (highlightTotalWidth <= accWidth) break;
      }

      if (clipRects.isEmpty || unionBounds == null) return;

      if (effectiveAlpha >= 1.0) {
        for (final rect in clipRects) {
          canvas.save();
          canvas.clipRect(rect);
          maskPainter.paint(canvas, Offset.zero);
          canvas.restore();
        }
      } else {
        final alphaByte = (effectiveAlpha * 255).round().clamp(0, 255);
        canvas.saveLayer(
          unionBounds,
          Paint()..color = Color.fromARGB(alphaByte, 255, 255, 255),
        );
        for (final rect in clipRects) {
          canvas.save();
          canvas.clipRect(rect);
          maskPainter.paint(canvas, Offset.zero);
          canvas.restore();
        }
        canvas.restore();
      }
      return;
    }

    // 渐变或尾端羽化高亮委托回 flutter_lyric 原实现，保持全部自定义样式兼容。
    LyricPainter(
      layout: layout,
      playIndex: playIndex,
      scrollY: 0,
      onAnchorIndexChange: _noopAnchorIndex,
      activeHighlightWidth: highlightTotalWidth,
      switchState: switchState,
      isSelecting: isSelecting,
      onShowLineRectsChange: _noopShowLineRects,
      style: style,
    ).drawHighlight(
      canvas,
      size,
      maskPainter,
      metrics,
      highlightTotalWidth: highlightTotalWidth,
      animationOpacity: animationOpacity,
    );
  }

  static void drawLineContent({
    required Canvas canvas,
    required LyricLayout layout,
    required LyricStyle style,
    required LineMetrics metric,
    required Size size,
    required int index,
    required int playIndex,
    required double activeHighlightWidth,
    required LyricLineSwitchState switchState,
    required bool isSelecting,
    required bool isInAnchorArea,
    required _StyledTextPainterCache textPainterCache,
  }) {
    final isActive = playIndex == index;
    final layoutStyle = layout.style;

    final basePainter = isActive
        ? metric.activeTextPainter
        : metric.textPainter;
    final oldSpan = basePainter.text! as TextSpan;

    var highlightOpacity = 1.0;
    Color? animatedMainColor;
    if (style.enableSwitchAnimation) {
      final normalColor = layoutStyle.textStyle.color;
      final activeColor = layoutStyle.activeStyle.color;
      if (index == switchState.enterIndex) {
        animatedMainColor = Color.lerp(
          normalColor,
          activeColor,
          switchState.enterAnimationValue,
        );
        highlightOpacity = switchState.enterAnimationValue;
      } else if (index == switchState.exitIndex) {
        animatedMainColor = Color.lerp(
          activeColor,
          normalColor,
          switchState.exitAnimationValue,
        );
        highlightOpacity = 1.0 - switchState.exitAnimationValue;
      }
    }

    final targetColor = (isSelecting && isInAnchorArea)
        ? layoutStyle.selectedColor
        : (animatedMainColor ?? oldSpan.style!.color!);
    final TextPainter mainPainter;
    if (targetColor == oldSpan.style!.color) {
      mainPainter = basePainter;
    } else {
      final slot = (isSelecting && isInAnchorArea)
          ? _TextPainterSlot.selectedMain
          : (index == switchState.enterIndex
                ? _TextPainterSlot.switchEnterMain
                : _TextPainterSlot.switchExitMain);
      mainPainter = textPainterCache.obtain(
        slot: slot,
        index: index,
        sourcePainter: basePainter,
        sourceSpan: oldSpan,
        color: targetColor,
        maxWidth: layout.viewSize.width,
      );
    }

    canvas.save();
    canvas.translate(
      calcContentAlignOffset(layout, basePainter.width, size.width),
      0,
    );
    final switchOffset = handleSwitchAnimation(
      canvas,
      layout,
      metric,
      index,
      switchState,
      basePainter,
    );
    mainPainter.paint(canvas, Offset.zero);
    if (isActive) {
      drawHighlight(
        canvas,
        size,
        layout,
        style,
        playIndex,
        switchState,
        isSelecting,
        metric.activeMaskPainter,
        metric.activeMetrics,
        highlightTotalWidth: metric.words?.isNotEmpty == true
            ? activeHighlightWidth
            : double.infinity,
        animationOpacity: highlightOpacity,
      );
    } else if (index == switchState.exitIndex &&
        switchState.exitAnimationValue < 1 &&
        style.enableSwitchAnimation) {
      drawHighlight(
        canvas,
        size,
        layout,
        style,
        playIndex,
        switchState,
        isSelecting,
        metric.textMaskPainter,
        metric.metrics,
        highlightTotalWidth: double.infinity,
        animationOpacity: highlightOpacity,
      );
    }
    canvas.restore();

    final mainHeight = isActive ? metric.activeHeight : metric.height;
    if (metric.line.translation?.isNotEmpty == true) {
      final baseTransPainter = metric.translationTextPainter;
      final tOldSpan = baseTransPainter.text! as TextSpan;

      Color? animatedTranslationColor;
      if (style.enableSwitchAnimation) {
        final normalTransColor =
            tOldSpan.style!.color ?? layoutStyle.translationStyle.color;
        final activeTransColor =
            layoutStyle.translationActiveColor ?? normalTransColor;
        if (index == switchState.enterIndex) {
          animatedTranslationColor = Color.lerp(
            normalTransColor,
            activeTransColor,
            switchState.enterAnimationValue,
          );
        } else if (index == switchState.exitIndex) {
          animatedTranslationColor = Color.lerp(
            activeTransColor,
            normalTransColor,
            switchState.exitAnimationValue,
          );
        }
      }

      final tBaseColor = isActive
          ? (layoutStyle.translationActiveColor ?? tOldSpan.style!.color)
          : tOldSpan.style!.color;
      final tTargetColor = (isSelecting && isInAnchorArea)
          ? layoutStyle.selectedTranslationColor
          : (animatedTranslationColor ?? tBaseColor!);

      final TextPainter transPainter;
      if (tTargetColor == tOldSpan.style!.color) {
        transPainter = baseTransPainter;
      } else {
        final slot = (isSelecting && isInAnchorArea)
            ? _TextPainterSlot.selectedTranslation
            : (isActive
                  ? (animatedTranslationColor != null &&
                            switchState.enterAnimationValue < 1.0
                        ? _TextPainterSlot.switchEnterTranslation
                        : _TextPainterSlot.activeTranslation)
                  : _TextPainterSlot.switchExitTranslation);
        transPainter = textPainterCache.obtain(
          slot: slot,
          index: index,
          sourcePainter: baseTransPainter,
          sourceSpan: tOldSpan,
          color: tTargetColor,
          maxWidth: layout.viewSize.width,
        );
      }

      canvas.save();
      canvas.translate(
        calcContentAlignOffset(layout, baseTransPainter.width, size.width),
        switchOffset,
      );
      try {
        transPainter.paint(
          canvas,
          Offset(0, mainHeight + layoutStyle.translationLineGap),
        );
      } catch (_) {
        // 避免系统字体变更触发 assert(debugSize == size)。
      }
      canvas.restore();
    }
  }

  static void drawSelectionIndicator(
    Canvas canvas,
    LyricLayout layout,
    int index,
  ) {
    final height = layout.getLineHeight(true, index);
    final indicatorHeight = math.min(height * 0.48, 18.0);
    final indicatorTop = (height - indicatorHeight) / 2;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(-11, indicatorTop, 3, indicatorHeight),
        const Radius.circular(2),
      ),
      _indicatorPaint,
    );
  }
}

class _VisibleStaticLine {
  const _VisibleStaticLine({
    required this.index,
    required this.y,
    required this.topBound,
    required this.bottomBound,
    required this.isInAnchorArea,
  });

  final int index;
  final double y;
  final double topBound;
  final double bottomBound;
  final bool isInAnchorArea;
}

class _StaticBlurredLinesPainter extends CustomPainter {
  _StaticBlurredLinesPainter({
    required this.layout,
    required this.prefixNormalY,
    required this.activeIndexListenable,
    required this.scrollYListenable,
    required this.isSelectingListenable,
    required Listenable repaint,
    required this.switchState,
    required this.style,
    required this.maxBlurSigma,
    required this.blurStep,
    required this.devicePixelRatio,
    required this.blurCache,
    required this.textPainterCache,
    required this.fadeShaderCache,
    required this.onShowLineRectsChange,
    required this.onAnchorIndexChange,
  }) : super(repaint: repaint);

  final LyricLayout layout;
  final Float64List prefixNormalY;
  final ValueListenable<int> activeIndexListenable;
  final ValueListenable<double> scrollYListenable;
  final ValueListenable<bool> isSelectingListenable;
  final LyricLineSwitchState switchState;
  final LyricStyle style;
  final double maxBlurSigma;
  final double blurStep;
  final double devicePixelRatio;
  final _BlurredLineImageCache blurCache;
  final _StyledTextPainterCache textPainterCache;
  final _FadeShaderCache fadeShaderCache;
  final void Function(Map<int, Rect>) onShowLineRectsChange;
  final void Function(int) onAnchorIndexChange;

  void _paintSingleLine(
    Canvas canvas,
    Size size,
    _VisibleStaticLine item,
    int playIndex,
    bool isSelecting,
  ) {
    final index = item.index;
    final metric = layout.metrics[index];
    final distance = (index - playIndex).abs();
    final shouldStaySharp = distance <= 1 || isSelecting || maxBlurSigma <= 0;

    void paintRaw(
      Canvas target, {
      required bool selecting,
      required bool inAnchor,
    }) {
      _LyricDrawHelper.drawLineContent(
        canvas: target,
        layout: layout,
        style: style,
        metric: metric,
        size: size,
        index: index,
        playIndex: playIndex,
        activeHighlightWidth: 0,
        switchState: switchState,
        isSelecting: selecting,
        isInAnchorArea: inAnchor,
        textPainterCache: textPainterCache,
      );
    }

    canvas.save();
    canvas.translate(0, item.y);

    if (shouldStaySharp) {
      paintRaw(canvas, selecting: isSelecting, inAnchor: item.isInAnchorArea);
      canvas.restore();
      return;
    }

    final sigma = math.min(maxBlurSigma, blurStep * (distance - 1)).toDouble();
    if (sigma <= 0) {
      paintRaw(canvas, selecting: isSelecting, inAnchor: item.isInAnchorArea);
      canvas.restore();
      return;
    }

    final isExiting =
        style.enableSwitchAnimation &&
        index == switchState.exitIndex &&
        switchState.exitAnimationValue < 1.0;

    final pad = math.max(12.0, (sigma * 3.0).ceilToDouble());
    final mainOffsetX = _LyricDrawHelper.calcContentAlignOffset(
      layout,
      metric.textPainter.width,
      size.width,
    );
    final hasTranslation = metric.line.translation?.isNotEmpty == true;
    final transOffsetX = hasTranslation
        ? _LyricDrawHelper.calcContentAlignOffset(
            layout,
            metric.translationTextPainter.width,
            size.width,
          )
        : mainOffsetX;
    final minX = math.min(mainOffsetX, transOffsetX);
    final maxX = math.max(
      mainOffsetX + math.max(metric.width, metric.activeWidth),
      hasTranslation
          ? transOffsetX + metric.translationWidth
          : mainOffsetX + metric.width,
    );
    final totalHeight =
        math.max(metric.height, metric.activeHeight) +
        (hasTranslation
            ? layout.style.translationLineGap + metric.translationHeight
            : 0.0);
    final bounds = Rect.fromLTRB(
      (minX - pad).floorToDouble(),
      -pad,
      (maxX + pad).ceilToDouble(),
      (totalHeight + pad).ceilToDouble(),
    );

    if (!isExiting) {
      final cached = blurCache.obtain(
        layout: layout,
        style: style,
        index: index,
        sigma: sigma,
        dpr: devicePixelRatio,
        viewWidth: size.width,
        bounds: bounds,
        drawContent: (recordCanvas) =>
            paintRaw(recordCanvas, selecting: false, inAnchor: false),
      );
      if (cached != null) {
        canvas.drawImageRect(
          cached.image,
          cached.srcRect,
          cached.dstRect,
          _LyricDrawHelper._blurImagePaint,
        );
        canvas.restore();
        return;
      }
    }

    canvas.saveLayer(bounds, _LyricDrawHelper.blurPaintFor(sigma));
    paintRaw(canvas, selecting: isSelecting, inAnchor: item.isInAnchorArea);
    canvas.restore();
    canvas.restore();
  }

  @override
  void paint(Canvas canvas, Size size) {
    assert(() {
      BlurredLyricView.debugOnStaticPaint?.call();
      return true;
    }());
    final layoutStyle = layout.style;
    final lineGap = layoutStyle.lineGap;
    final metrics = layout.metrics;
    final playIndex = activeIndexListenable.value;
    final scrollY = scrollYListenable.value;
    final isSelecting = isSelectingListenable.value;

    final viewportRect = Rect.fromLTRB(
      -layoutStyle.contentPadding.left,
      0,
      size.width + layoutStyle.contentPadding.right,
      size.height,
    );
    final selectionPosition = layout.selectionAnchorPosition;
    final halfLineGap = lineGap / 2;
    final contentHorizontal = layoutStyle.contentPadding.horizontal;
    final activeLineOnly = style.activeLineOnly;

    // 前缀表按普通行高累加。只有当前行之后的坐标需要补上字号变化。
    final delta = _activeDelta(layout, playIndex);
    double top(int index) =>
        prefixNormalY[index] + (index > playIndex ? delta : 0);
    var low = 0;
    var high = metrics.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (top(mid + 1) < scrollY) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    assert(() {
      BlurredLyricView.debugOnFirstLayoutLine?.call(low);
      return true;
    }());
    var totalTranslateY = top(low) - scrollY;
    var selectedIndex = -1;
    final showLineRects = <int, Rect>{};
    final visibleLines = <_VisibleStaticLine>[];

    for (var i = low; i < metrics.length; i++) {
      final isActive = i == playIndex;
      final lineHeight = layout.getLineHeight(isActive, i);
      final lineY = totalTranslateY;
      totalTranslateY += lineHeight;
      if ((totalTranslateY + halfLineGap) >= selectionPosition &&
          selectedIndex == -1) {
        selectedIndex = i;
        onAnchorIndexChange(i);
      }
      if (lineY >= size.height) {
        break;
      }
      if (totalTranslateY > 0) {
        if (i == switchState.exitIndex && switchState.exitAnimationValue < 1) {
          _ensureLineLayout(layout, i);
        }
        showLineRects[i] = Rect.fromLTWH(
          0,
          lineY,
          size.width + contentHorizontal,
          lineHeight,
        );
        if (!activeLineOnly && !isActive) {
          final distance = (i - playIndex).abs();
          final hasBlur = !isSelecting && maxBlurSigma > 0 && distance > 1;
          final sigma = hasBlur
              ? math.min(maxBlurSigma, blurStep * (distance - 1)).toDouble()
              : 0.0;
          final pad = sigma > 0
              ? math.max(12.0, (sigma * 3.0).ceilToDouble())
              : 4.0;
          final maxHeight = math.max(lineHeight, layout.getLineHeight(true, i));
          visibleLines.add(
            _VisibleStaticLine(
              index: i,
              y: lineY,
              topBound: lineY - pad,
              bottomBound: lineY + maxHeight + pad,
              isInAnchorArea: selectedIndex == i,
            ),
          );
        }
      }
      totalTranslateY += lineGap;
    }

    if (visibleLines.isEmpty) {
      onShowLineRectsChange(showLineRects);
      return;
    }

    final fade = _resolveFadeFractions(style.fadeRange, size.height);
    if (fade == null) {
      canvas.save();
      canvas.clipRect(viewportRect);
      for (final item in visibleLines) {
        _paintSingleLine(canvas, size, item, playIndex, isSelecting);
      }
      canvas.restore();
      onShowLineRectsChange(showLineRects);
      return;
    }

    final fadeTopPx = fade.top * size.height;
    final fadeBottomPx = fade.bottom * size.height;
    final midBottom = size.height - fadeBottomPx;
    final maskPaint = fadeShaderCache.maskPaintFor(size, fade.top, fade.bottom);

    if (fadeTopPx >= midBottom) {
      canvas.save();
      canvas.clipRect(viewportRect);
      canvas.saveLayer(viewportRect, _LyricDrawHelper._layerPaint);
      for (final item in visibleLines) {
        _paintSingleLine(canvas, size, item, playIndex, isSelecting);
      }
      canvas.drawRect(viewportRect, maskPaint);
      canvas.restore();
      canvas.restore();
      onShowLineRectsChange(showLineRects);
      return;
    }

    // 中间主体区域（alpha 恒为 1.0）直接绘制，零 saveLayer；
    // 仅顶部/底部渐隐细条在有行相交时启用对应条带大小的 saveLayer。
    final midRect = Rect.fromLTRB(
      viewportRect.left,
      fadeTopPx,
      viewportRect.right,
      midBottom,
    );
    var hasTop = false;
    var hasMid = false;
    var hasBottom = false;
    for (final item in visibleLines) {
      if (fadeTopPx > 0 && item.topBound < fadeTopPx) hasTop = true;
      if (item.bottomBound > fadeTopPx && item.topBound < midBottom) {
        hasMid = true;
      }
      if (fadeBottomPx > 0 && item.bottomBound > midBottom) hasBottom = true;
    }

    if (hasMid) {
      canvas.save();
      canvas.clipRect(midRect);
      for (final item in visibleLines) {
        if (item.bottomBound > fadeTopPx && item.topBound < midBottom) {
          _paintSingleLine(canvas, size, item, playIndex, isSelecting);
        }
      }
      canvas.restore();
    }

    if (hasTop) {
      final topRect = Rect.fromLTRB(
        viewportRect.left,
        0,
        viewportRect.right,
        fadeTopPx,
      );
      canvas.save();
      canvas.clipRect(topRect);
      canvas.saveLayer(topRect, _LyricDrawHelper._layerPaint);
      for (final item in visibleLines) {
        if (item.topBound < fadeTopPx) {
          _paintSingleLine(canvas, size, item, playIndex, isSelecting);
        }
      }
      canvas.drawRect(topRect, maskPaint);
      canvas.restore();
      canvas.restore();
    }

    if (hasBottom) {
      final bottomRect = Rect.fromLTRB(
        viewportRect.left,
        midBottom,
        viewportRect.right,
        size.height,
      );
      canvas.save();
      canvas.clipRect(bottomRect);
      canvas.saveLayer(bottomRect, _LyricDrawHelper._layerPaint);
      for (final item in visibleLines) {
        if (item.bottomBound > midBottom) {
          _paintSingleLine(canvas, size, item, playIndex, isSelecting);
        }
      }
      canvas.drawRect(bottomRect, maskPaint);
      canvas.restore();
      canvas.restore();
    }

    onShowLineRectsChange(showLineRects);
  }

  @override
  bool shouldRepaint(covariant _StaticBlurredLinesPainter oldDelegate) {
    if (!identical(oldDelegate.layout, layout) ||
        !_stylesEquivalent(oldDelegate.style, style) ||
        oldDelegate.maxBlurSigma != maxBlurSigma ||
        oldDelegate.blurStep != blurStep ||
        oldDelegate.devicePixelRatio != devicePixelRatio) {
      return true;
    }
    if (!style.enableSwitchAnimation) {
      return false;
    }
    // 静态层仅绘制非当前行，只关心 exit 动画进展。
    final oldExit = oldDelegate.switchState;
    return oldExit.exitIndex != switchState.exitIndex ||
        oldExit.exitAnimationValue != switchState.exitAnimationValue;
  }
}

class _ActiveLyricPainter extends LyricPainter {
  _ActiveLyricPainter({
    required super.layout,
    required this.prefixNormalY,
    required this.activeIndexListenable,
    required this.activeHighlightWidthListenable,
    required this.scrollYListenable,
    required this.isSelectingListenable,
    required Listenable repaint,
    required super.switchState,
    required super.style,
    required this.textPainterCache,
    required this.fadeShaderCache,
  }) : _repaint = repaint,
       super(
         playIndex: activeIndexListenable.value,
         scrollY: scrollYListenable.value,
         activeHighlightWidth: activeHighlightWidthListenable.value,
         isSelecting: isSelectingListenable.value,
         onAnchorIndexChange: _noopAnchorIndex,
         onShowLineRectsChange: _noopShowLineRects,
       );

  static void _noopAnchorIndex(int _) {}
  static void _noopShowLineRects(Map<int, Rect> _) {}

  final Listenable _repaint;
  final Float64List prefixNormalY;
  final ValueListenable<int> activeIndexListenable;
  final ValueListenable<double> activeHighlightWidthListenable;
  final ValueListenable<double> scrollYListenable;
  final ValueListenable<bool> isSelectingListenable;
  final _StyledTextPainterCache textPainterCache;
  final _FadeShaderCache fadeShaderCache;

  @override
  int get playIndex => activeIndexListenable.value;

  @override
  double get scrollY => scrollYListenable.value;

  @override
  double get activeHighlightWidth => activeHighlightWidthListenable.value;

  @override
  bool get isSelecting => isSelectingListenable.value;

  @override
  void addListener(VoidCallback listener) => _repaint.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _repaint.removeListener(listener);

  @override
  void drawLine(
    Canvas canvas,
    LineMetrics metric,
    Size size,
    int index,
    bool isInAnchorArea,
  ) {
    final currentPlayIndex = playIndex;
    final selecting = isSelecting;
    if (selecting && index == currentPlayIndex) {
      _LyricDrawHelper.drawSelectionIndicator(canvas, layout, index);
    }
    final keepProgress =
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.macOS &&
        index == currentPlayIndex &&
        metric.words?.isNotEmpty == true;
    _LyricDrawHelper.drawLineContent(
      canvas: canvas,
      layout: layout,
      style: style,
      metric: metric,
      size: size,
      index: index,
      playIndex: currentPlayIndex,
      activeHighlightWidth: activeHighlightWidth,
      switchState: switchState,
      isSelecting: selecting,
      isInAnchorArea: isInAnchorArea && !keepProgress,
      textPainterCache: textPainterCache,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    assert(() {
      BlurredLyricView.debugOnActivePaint?.call();
      return true;
    }());
    final metrics = layout.metrics;
    final currentPlayIndex = playIndex;
    if (currentPlayIndex < 0 || currentPlayIndex >= metrics.length) return;

    final currentScrollY = scrollY;
    final lineY = currentPlayIndex < prefixNormalY.length
        ? prefixNormalY[currentPlayIndex] - currentScrollY
        : _fallbackLineY(currentPlayIndex, currentScrollY);
    final activeLineHeight = layout.getLineHeight(true, currentPlayIndex);
    if (lineY >= size.height || lineY + activeLineHeight <= 0) {
      return;
    }

    final layoutStyle = layout.style;
    final lineGap = layoutStyle.lineGap;
    final halfLineGap = lineGap / 2;
    final selectionPosition = layout.selectionAnchorPosition;
    final isInAnchorArea =
        (currentPlayIndex == 0 || (lineY - halfLineGap) < selectionPosition) &&
        (lineY + activeLineHeight + halfLineGap) >= selectionPosition;
    final metric = metrics[currentPlayIndex];

    final viewportRect = Rect.fromLTRB(
      -layoutStyle.contentPadding.left,
      0,
      size.width + layoutStyle.contentPadding.right,
      size.height,
    );

    void paintActive(Canvas targetCanvas) {
      targetCanvas.save();
      targetCanvas.translate(0, lineY);
      drawLine(targetCanvas, metric, size, currentPlayIndex, isInAnchorArea);
      targetCanvas.restore();
    }

    final fade = _resolveFadeFractions(style.fadeRange, size.height);
    if (fade != null) {
      final fadeTopPx = fade.top * size.height;
      final fadeBottomPx = fade.bottom * size.height;
      final activeTop = lineY - 2.0;
      final activeBottom = lineY + activeLineHeight + 2.0;
      if (activeTop < fadeTopPx || activeBottom > size.height - fadeBottomPx) {
        final fadeBounds = Rect.fromLTRB(
          viewportRect.left,
          math.max(0.0, activeTop),
          viewportRect.right,
          math.min(size.height, activeBottom),
        );
        if (!fadeBounds.isEmpty) {
          canvas.save();
          canvas.clipRect(viewportRect);
          canvas.saveLayer(fadeBounds, _LyricDrawHelper._layerPaint);
          paintActive(canvas);
          canvas.drawRect(
            fadeBounds,
            fadeShaderCache.maskPaintFor(size, fade.top, fade.bottom),
          );
          canvas.restore();
          canvas.restore();
          return;
        }
      }
    }

    canvas.save();
    canvas.clipRect(viewportRect);
    paintActive(canvas);
    canvas.restore();
  }

  double _fallbackLineY(int playIndex, double scrollY) {
    final lineGap = layout.style.lineGap;
    var y = -scrollY;
    for (var i = 0; i < playIndex; i++) {
      y += layout.getLineHeight(false, i) + lineGap;
    }
    return y;
  }

  @override
  bool shouldRepaint(covariant _ActiveLyricPainter oldDelegate) {
    if (!identical(oldDelegate.layout, layout) ||
        !identical(oldDelegate.prefixNormalY, prefixNormalY) ||
        !_stylesEquivalent(oldDelegate.style, style)) {
      return true;
    }
    if (!style.enableSwitchAnimation) {
      return false;
    }
    final oldEnter = oldDelegate.switchState;
    return oldEnter.enterIndex != switchState.enterIndex ||
        oldEnter.enterAnimationValue != switchState.enterAnimationValue;
  }
}
