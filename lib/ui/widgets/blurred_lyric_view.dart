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
    this.isTapJumpPending,
    this.onTapJumpConsumed,
    this.isSnapPending,
    this.onSnapConsumed,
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

  /// True between a tap-a-line / pill tap and the seek landing.
  /// Only widens animation eligibility and suppresses the
  /// snap-back-to-old-line scroll on stopSelection; it never
  /// touches progress/active-index state.
  final bool Function()? isTapJumpPending;
  final VoidCallback? onTapJumpConsumed;

  /// True for the synchronous progress sync when the lyric page
  /// becomes visible: the active index may jump from a stale line
  /// straight to the current one, and that change must land at the
  /// anchor instantly instead of scrolling top-to-bottom through
  /// every line in between.
  final bool Function()? isSnapPending;
  final VoidCallback? onSnapConsumed;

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

  /// 仅用于测试观测每行本帧实际使用的模糊 sigma。
  static void Function(int index, double sigma)? debugOnBlurSigma;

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
  Object? _layoutModel;
  int? _pendingAnchorIndex;
  int? _lastAnchorIndex;
  double? _lastSelectedCenter;
  Timer? _resume;
  bool _dragging = false;
  int _dragGeneration = 0;
  int? _pinnedSelectedIndex;
  Duration? _pinnedSelectedTime;
  late final AnimationController _fling;
  late final AnimationController _wave;
  _WaveParams? _waveParams;
  // The wave itself drives scrollY from the offset captured
  // BEFORE the index change to the target offset. Previously a
  // Timer + the mixin's scroll tween did it, and any intervening
  // stopSelection/layout recompute could snap scrollY straight to
  // the target (tap jump looked instant, with a ghost frame).
  double _waveScrollStartY = 0;
  double _waveScrollDelta = 0;
  int _lastActiveIndex = -1;
  int? _snapEnterIndex;
  late final VoidCallback _unregisterStopSelection;
  late final VoidCallback _unregisterReset;
  late Listenable _staticRepaintListenable;
  late Listenable _activeRepaintListenable;
  final _StyledTextPainterCache _textPainterCache = _StyledTextPainterCache();

  // 每行最近一次作为当前行时的高亮宽度（实例级）：活动层每帧只写
  // 自己的 index，静态层随后绘制离场行时读它自己那条，不会被新当前
  // 行覆盖；切歌/重置时清空。
  final Map<int, double> _lastHighlightWidths = {};
  // 递增标记，防止 reset 基线同步的微任务覆盖更晚的状态。
  int _resetGeneration = 0;
  // reset 事件发出后，loadLyricModel 会在同一同步调用栈里先按旧进度更新一次
  // activeIndex、随后才同步真实进度；这一窗口内的行号变化都不是换句，必须
  // 直接落位，不能播换句波浪。微任务开始时解除。
  bool _resetSyncPending = false;
  final _BlurredLineImageCache _blurCache = _BlurredLineImageCache();
  final _FadeShaderCache _fadeShaderCache = _FadeShaderCache();

  @override
  void initState() {
    super.initState();
    // _wave/_fling must exist before _rebuildRepaintListenables(),
    // which merges _wave into the repaint listenables.
    _wave = AnimationController(vsync: this)
      ..addListener(_driveWaveScroll)
      ..addStatusListener(_onWaveStatus);
    // 视图挂载时当前行往往已经就位（不会触发 activeIndex 变化回调），
    // 先以当前行作为 prev 基线，保证随后第一次自然换句能走波浪。
    _lastActiveIndex = controller.activeIndexNotifiter.value;
    _fling = AnimationController.unbounded(vsync: this)
      ..addListener(() {
        if (controller.isSelectingNotifier.value) {
          _moveTo(_fling.value);
        }
      });
    _rebuildRepaintListenables();
    _unregisterStopSelection = controller.registerEvent(
      LyricEvent.stopSelection,
      (_) => _abortSelection(updateScroll: true),
    );
    _unregisterReset = controller.registerEvent(LyricEvent.reset, (_) {
      // 切歌/重载歌词：清空高亮宽度、无条件取消波浪并复位行号，
      // 避免旧波浪按旧目标继续滚、以及新曲首句被当成跨行跳转。
      _lastHighlightWidths.clear();
      _clearWave();
      _snapEnterIndex = null;
      _resetSyncPending = true;
      // 基线留到微任务里同步：loadLyricModel 会在 reset 事件后立刻更新
      // activeIndex（若新旧值相同不会触发回调），以最终值作为下一次
      // 换句的 prev，避免首句因 prev=-1 或旧行号而不走波浪。
      final resetGen = ++_resetGeneration;
      scheduleMicrotask(() {
        if (!mounted || resetGen != _resetGeneration) return;
        _resetSyncPending = false;
        _lastActiveIndex = controller.activeIndexNotifiter.value;
      });
      widget.onTapJumpConsumed?.call();
      _abortSelection(updateScroll: false);
    });
  }

  void _rebuildRepaintListenables() {
    _staticRepaintListenable = Listenable.merge([
      controller.activeIndexNotifiter,
      scrollYNotifier,
      controller.isSelectingNotifier,
      _wave,
    ]);
    _activeRepaintListenable = Listenable.merge([
      controller.activeIndexNotifiter,
      activeHighlightWidthNotifier,
      scrollYNotifier,
      controller.isSelectingNotifier,
      _wave,
    ]);
  }

  @override
  void dispose() {
    _resume?.cancel();
    _wave.dispose();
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

  void _cancelWave() {
    _wave.stop();
    _waveParams = null;
    _waveScrollDelta = 0;
  }

  /// 取消波浪并触发一次重建：两个 painter 的 waveParams/switchState 只在
  /// buildLineSwitch 重建时才替换；只改字段而不 rebuild 会让 painter 继续拿着
  /// 旧 waveParams，并把行位置冻结在取消瞬间的波浪偏移上。
  void _clearWave() {
    final hadWave = _waveParams != null;
    _cancelWave();
    if (hadWave && mounted) setState(() {});
  }

  void _onWaveStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || !mounted) return;
    // 波浪结束即释放编排参数，让 switchState / 缓存路径回到稳态；同时按当前
    // 布局再对齐一次目标，纠正波浪中途高度/排版变化留下的终点误差。
    _clearWave();
    // 动画中间态位图只在波浪期间使用；结束后释放，避免常驻内存。
    // 稳态缓存 _entries 完整保留（切句后稳态行仍直接命中）。
    _blurCache.clearAnimated();
    if (!controller.isSelectingNotifier.value && dragScrollY == null) {
      updateScrollY(animate: false);
    }
  }

  void _driveWaveScroll() {
    final wave = _waveParams;
    if (wave == null || _waveScrollDelta == 0) return;
    if (controller.isSelectingNotifier.value) return;
    final elapsedMs = _wave.value * wave.totalMs;
    final pGlobal = ((elapsedMs - wave.scrollStartMs) / wave.scrollMs).clamp(
      0.0,
      1.0,
    );
    scrollY =
        _waveScrollStartY +
        _waveScrollDelta * style.scrollCurve.transform(pGlobal);
  }

  /// Salt-style two-phase line change: on a sequential switch the next
  /// line first de-blurs in place (switchEnterDuration) while the list
  /// stays still, only then does the scroll start. Lower lines lag
  /// behind via the wave params so the top moves first and the rest
  /// are pulled up after it.
  @override
  void playIndexListener() {
    if (!mounted) return;
    final index = controller.activeIndexNotifiter.value;
    final prev = _lastActiveIndex;
    _lastActiveIndex = index;
    if (widget.isSnapPending?.call() ?? false) {
      widget.onSnapConsumed?.call();
      _clearWave();
      _snapEnterIndex = index;
      // Land on the current line at the anchor right away; no
      // wave scroll, no switch grow/de-blur replay.
      updateScrollY(animate: false);
      return;
    }
    if (_resetSyncPending) {
      // 切歌/重载歌词过程中的同步索引变化（可能是旧进度对应的中间行，
      // 随后立即被真实进度覆盖）：直接落位，不播换句波浪，也不消耗 snap。
      // 必须记录 _snapEnterIndex：否则 flutter_lyric mixin 自身仍会对这次
      // activeIndex 变化播放 460ms enter 动画（把落位行按 ratio 缩小、带模糊
      // 再长大变清晰），导致切歌/重载后当前句没有立即以放大清晰态呈现。
      _clearWave();
      _snapEnterIndex = index;
      updateScrollY(animate: false);
      return;
    }
    _snapEnterIndex = null;
    final sequential = index == prev + 1;
    // Sequential switch AND tap-a-line / seek jumps both get the
    // Salt choreography (enter de-blurs + grows, exit highlight
    // cancels + shrinks, top-first wave scroll). A jump starts
    // scrolling almost immediately instead of after the sequential
    // de-blur hold, and its wave amplitude is capped so a far jump
    // does not stretch line spacing by the whole scroll delta.
    // 浏览/拖动期间不采纳 tapJump：用户已经主动接管视口，seek 落地不能把
    // 位置抢走。pending 只要消费一次（无论是否采纳）都不再留到下一次。
    final tapJumpRequested = widget.isTapJumpPending?.call() ?? false;
    final tapJump =
        tapJumpRequested &&
        !controller.isSelectingNotifier.value &&
        dragScrollY == null;
    final animated =
        style.enableSwitchAnimation &&
        prev >= 0 &&
        index != prev &&
        layout != null &&
        (tapJump ||
            (!controller.isSelectingNotifier.value && dragScrollY == null));
    if (tapJumpRequested) widget.onTapJumpConsumed?.call();
    if (!animated) {
      _clearWave();
      super.playIndexListener();
      return;
    }
    // 波浪与 LyricScrollMixin 的滚动补间只能有一个驱动 scrollY：
    // 先把可能还在跑的补间停掉（updateScrollY(animate:false) 会停
    // 控制器并把 scrollY 设到新目标），再恢复当前偏移，让波浪
    // 从原位开始缓动。
    final waveStartY = scrollY;
    updateScrollY(animate: false);
    scrollY = waveStartY;
    final deblur = style.switchEnterDuration;
    final delta = calcActiveLineOffsetY() - scrollY;
    if (delta.abs() < 0.1) {
      _clearWave();
      super.playIndexListener();
      return;
    }
    // Capture the offset as it is right now (before any scroll
    // update for the new index); _driveWaveScroll eases from
    // here to the target, so a tap jump scrolls smoothly like a
    // normal line change instead of snapping to the tapped line.
    _waveScrollStartY = scrollY;
    _waveScrollDelta = delta;
    final jumpDistance = (index - prev).abs();
    _waveParams = _WaveParams(
      exitIndex: prev,
      delta: sequential ? delta : delta.sign * math.min(delta.abs(), 140.0),
      enterBlurSigma: _blurSigmaForDistance(
        jumpDistance,
        widget.blurStep,
        widget.maxBlurSigma,
      ),
      exitBlurSigma: _blurSigmaForDistance(
        jumpDistance,
        widget.blurStep,
        widget.maxBlurSigma,
      ),
      enterAlpha: _blurAlphaForDistance(jumpDistance),
      exitAlpha: _blurAlphaForDistance(jumpDistance),
      deblurMs: sequential ? deblur.inMilliseconds : 350,
      // Match the real scroll animation duration for this delta
      // (scrollDurationMap scales it up for far tap jumps), so
      // wave lag and scroll stay in sync and jumps ease smoothly
      // instead of snapping in the sequential 650ms.
      scrollMs: calculateAnimationConfig(delta.abs()).duration.inMilliseconds,
      scrollStartMs: sequential ? 260 : 60,
    );
    _wave.duration = Duration(milliseconds: _waveParams!.totalMs);
    _wave.forward(from: 0);
    // painter 的 waveParams/switchState 只在重建时替换：波浪启动即重建一次，
    // 保证首帧就用新的编排参数绘制。
    if (mounted) setState(() {});
    // No Timer/updateScrollY: _driveWaveScroll moves scrollY
    // itself, in sync with the wave lag and de-blur/grow phases.
  }

  void _abortSelection({required bool updateScroll}) {
    // Tap-a-line: stopSelection() runs before the seek lands.
    // Preserve a running wave, and while a tap jump is pending
    // do NOT scroll back to the old active line first (that
    // double-scroll was the stiff/snap feel); the wave scrolls
    // directly from the current (possibly browsed) position to
    // the tapped line when the seek lands.
    final preserveWave =
        (_waveParams != null && _wave.isAnimating) ||
        (widget.isTapJumpPending?.call() ?? false);
    if (!preserveWave) _clearWave();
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
    if (updateScroll && !preserveWave) {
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
    final last = l.metrics.length - 1;
    // 首尾两句也要能移到选中线，短歌词同样适用。
    final min = _fixedLineHeight(l, 0) / 2 - l.selectionAnchorPosition;
    final max =
        contentHeight -
        style.contentPadding.vertical -
        _fixedLineHeight(l, last) / 2 -
        l.selectionAnchorPosition;
    return offset.clamp(min, math.max(min, max));
  }

  double _scrollOffsetForLine(LyricLayout l, int index) {
    final active = controller.activeIndexNotifiter.value;
    final clamped = index.clamp(0, l.metrics.length - 1);
    var y = _prefixNormalY[clamped];
    if (active >= 0 && active < clamped) y += _activeDelta(l, active);
    final lineHeight =
        _fixedLineHeight(l, clamped) +
        (clamped == active
            ? (1 - _fontRatio(l)) * l.metrics[clamped].activeHeight
            : 0);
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
      // Text hot zone only: the drawn glyphs (main line scaled to
      // its on-screen size, plus translation), honoring content
      // alignment. A tap on the blank area right of a short line
      // must fall through to onEmptyTap (toggle controls / resume
      // following), not seek to that line.
      final ratio = index == activeIndex ? 1.0 : _fontRatio(l);
      final drawnMainWidth = metric.activeWidth * ratio;
      if (drawnMainWidth <= 0 && metric.translationWidth <= 0) continue;
      final mainLeft =
          padLeft +
          _LyricDrawHelper.calcContentAlignOffset(
            l,
            metric.activeWidth,
            lyricSize.width,
          );
      // 换句缩放的锚点：start 在左缘、center 在文字中心、end 在右缘；
      // 非当前行缩小后实际绘制左缘要按锚点反推，否则热区整体偏左。
      final shrunk = metric.activeWidth - drawnMainWidth;
      final visualLeft = switch (l.style.contentAlignment) {
        CrossAxisAlignment.center => mainLeft + shrunk / 2,
        CrossAxisAlignment.end => mainLeft + shrunk,
        _ => mainLeft,
      };
      var hotLeft = visualLeft;
      var hotRight = visualLeft + drawnMainWidth;
      if (metric.translationWidth > 0) {
        final transLeft =
            padLeft +
            _LyricDrawHelper.calcContentAlignOffset(
              l,
              metric.translationWidth,
              lyricSize.width,
            );
        hotLeft = math.min(hotLeft, transLeft);
        hotRight = math.max(hotRight, transLeft + metric.translationWidth);
      }
      if (x >= hotLeft && x <= hotRight) {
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
    return _calcOffsetForLayout(l, index);
  }

  double _calcOffsetForLayout(LyricLayout l, int index) {
    final height =
        _fixedLineHeight(l, index) +
        (1 - _fontRatio(l)) * l.metrics[index].activeHeight;
    // No top clamp: at song start the first line must sit at the
    // anchor (43% down, Salt-style) with empty space above, not
    // piled at the top with every following line stacked below.
    // Negative scroll offset is fine (drag clamp already allows it).
    final offset =
        _prefixNormalY[index] +
        l.anchorOffsetY(index, true, height, style.activeAlignment) -
        l.activeAnchorPosition;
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

  /// 高度变化当帧使用的临时复用布局（不写 this.layout、不改任何外部
  /// ValueNotifier，避免在 build 阶段触发其他 ListenableBuilder setState）。
  /// 只有满足高度复用条件（宽度/样式/模型不变）才返回非空。
  LyricLayout? _heightOnlyFrameLayout() {
    final prev = layout;
    final model = controller.lyricNotifier.value;
    if (prev == null || model == null) return null;
    if (!identical(_layoutModel, model) ||
        prev.viewSize.width != lyricSize.width ||
        !_stylesEquivalent(prev.style, style)) {
      return null;
    }
    final result = LyricLayout.compute(LyricModel(lines: []), style, lyricSize);
    result.metrics.addAll(prev.metrics);
    return result;
  }

  @override
  void systemFontsDidChange() {
    if (layout != null) {
      // 字体变化不改变 viewSize，高度复用短路会吞掉这次刷新；
      // 置空模型强制全量重排。
      _layoutModel = null;
      computeLyricLayout();
    }
  }

  @override
  void computeLyricLayout() {
    final model = controller.lyricNotifier.value;
    if (model == null) return;
    // Line metrics depend only on width (wrapping), never
    // on height. The fullscreen height-collapse resizes this view
    // every swipe frame; re-measuring every line and clearing the
    // blur/text caches per frame was the frame-drop source. On a
    // height-only change reuse the measured metrics verbatim and
    // only refresh viewSize/anchors (anchor is a height fraction).
    final prev = layout;
    if (prev != null &&
        identical(_layoutModel, model) &&
        prev.viewSize.width == lyricSize.width &&
        _stylesEquivalent(prev.style, style)) {
      if (prev.viewSize.height == lyricSize.height) return;
      final result = LyricLayout.compute(
        LyricModel(lines: []),
        style,
        lyricSize,
      );
      result.metrics.addAll(prev.metrics);
      controller.anchorPositionNotifier.value = result.selectionAnchorPosition;
      onLayoutChange(result);
      return;
    }
    _layoutModel = model;
    _lastHighlightWidths.clear();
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
    // Metrics reused verbatim (height-only resize): blur bitmaps,
    // text painters and prefix offsets are all still valid.
    final metricsReused =
        prevLayout != null &&
        prevLayout.metrics.length == layout.metrics.length &&
        (layout.metrics.isEmpty ||
            identical(prevLayout.metrics.first, layout.metrics.first));
    if (!metricsReused) {
      _blurCache.clear();
      _textPainterCache.clear();
      _prefixNormalY = _computePrefixNormalY(layout);
    }
    super.onLayoutChange(layout);
    if (!metricsReused) _disposeLayoutPainters(prevLayout, layout);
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
    // A layout recompute mid-switch (or while a tap jump is
    // pending) must not snap scrollY to the new active line;
    // the wave is easing it there from the captured offset.
    final waveRunning = _waveParams != null && _wave.isAnimating;
    if (!waveRunning && !(widget.isTapJumpPending?.call() ?? false)) {
      updateScrollY(animate: false);
    }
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
      widget.onTapJumpConsumed?.call();
      _clearWave();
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
        // 用户开始拖动即接管视口：取消尚未落地的点按跳转动画意图与当前波浪。
        widget.onTapJumpConsumed?.call();
        _clearWave();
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
              var frameLayout = layout;
              if (size.width != lyricSize.width ||
                  size.height != lyricSize.height) {
                lyricSize = size;
                // 纯高度变化可零测量复用行高：当帧即用新锚点布局绘制并对齐当前行，
                // 避免 postFrame 更新 layout 导致文字比画布高度晚一帧。
                // 正式 layout 与 anchorPositionNotifier 仍在 postFrame 同步，
                // 使外部监听者（如底部控件）在非 build 阶段收到更新。
                final localLayout = _heightOnlyFrameLayout();
                if (localLayout != null) {
                  frameLayout = localLayout;
                  final waveRunning = _waveParams != null && _wave.isAnimating;
                  if (!waveRunning &&
                      !controller.isSelectingNotifier.value &&
                      !(widget.isTapJumpPending?.call() ?? false)) {
                    final index = controller.activeIndexNotifiter.value;
                    if (index >= 0 && index < localLayout.metrics.length) {
                      final target = _calcOffsetForLayout(localLayout, index);
                      if ((scrollY - target).abs() > 0.05) scrollY = target;
                    }
                  }
                }
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) computeLyricLayout();
                });
              }
              final currentLayout = frameLayout;
              if (currentLayout == null) return const SizedBox.shrink();

              return buildLineSwitch((context, rawSwitchState) {
                // After a visibility snap the mixin's enter/exit
                // animation would replay grow/de-blur for the
                // landed line; present it already settled.
                //
                // When our wave is active it is the single source of
                // truth for BOTH indices and progress: the mixin's
                // _enterIndex restarts at -1 whenever this widget is
                // remounted (e.g. re-entering the lyric page whose
                // activeIndex was synced before mount), so on the
                // first switch after entry the mixin reports
                // exitIndex = -1 and skips the exit animation. That
                // mismatch used to null out _choreo for the whole
                // switch and break enter/exit blur + shrink.
                final playIndexNow = controller.activeIndexNotifiter.value;
                final wave = _waveParams;
                final LyricLineSwitchState switchState;
                if (wave != null && wave.exitIndex != playIndexNow) {
                  final c = wave.choreo(_wave.value, style.scrollCurve);
                  switchState = LyricLineSwitchState(
                    exitAnimationValue: c.exitShrink,
                    enterAnimationValue: c.enterGrow,
                    exitIndex: wave.exitIndex,
                    enterIndex: playIndexNow,
                  );
                } else if (_snapEnterIndex != null &&
                    rawSwitchState.enterIndex == _snapEnterIndex) {
                  switchState = LyricLineSwitchState(
                    exitAnimationValue: 1,
                    enterAnimationValue: 1,
                    exitIndex: -1,
                    enterIndex: rawSwitchState.enterIndex,
                  );
                } else if (rawSwitchState.enterIndex != playIndexNow) {
                  // The mixin has not seen the current activeIndex change
                  // yet (e.g. widget remounted on entering the lyric page
                  // after progress was already synced). Its enterIndex is
                  // still -1, which makes handleSwitchAnimation treat the
                  // current line as a non-current line (scale = ratio, so
                  // the active line is drawn shrunk until the first switch).
                  switchState = LyricLineSwitchState(
                    exitAnimationValue: 1,
                    enterAnimationValue: 1,
                    exitIndex: rawSwitchState.exitIndex == playIndexNow
                        ? -1
                        : rawSwitchState.exitIndex,
                    enterIndex: playIndexNow,
                  );
                } else {
                  switchState = rawSwitchState;
                }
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
                      waveParams: _waveParams,
                      waveAnimation: _wave,
                      style: style,
                      maxBlurSigma: widget.maxBlurSigma,
                      blurStep: widget.blurStep,
                      devicePixelRatio: dpr,
                      blurCache: _blurCache,
                      textPainterCache: _textPainterCache,
                      highlightWidths: _lastHighlightWidths,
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
                      waveParams: _waveParams,
                      waveAnimation: _wave,
                      blurStep: widget.blurStep,
                      maxBlurSigma: widget.maxBlurSigma,
                      style: style,
                      devicePixelRatio: dpr,
                      textPainterCache: _textPainterCache,
                      highlightWidths: _lastHighlightWidths,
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

/// Unified font size (Salt-like): every line is laid out and
/// wrapped at ONE base size (activeStyle, a bit larger than textStyle),
/// and non-current lines are drawn scaled down by _fontRatio
/// (textStyle fontSize / activeStyle fontSize).
/// Slot height is uniform and never changes during a switch: base
/// slot = drawn non-current height (lineGap unchanged).
/// The current line's drawn excess over its slot is
/// (1-ratio)*activeHeight (~3.7px per wrapped line, portrait),
/// center-anchored in handleSwitchAnimation so at most half of it
/// reaches into the lineGap on either side: no overlap, and no
/// dynamic slot-height logic (the overlap/flash source).
double _fontRatio(LyricLayout layout) {
  final activeFont = layout.style.activeStyle.fontSize ?? 0;
  final normalFont = layout.style.textStyle.fontSize ?? 0;
  return (activeFont > 0 && normalFont > 0)
      ? (normalFont / activeFont).clamp(0.1, 1.0)
      : 1.0;
}

double _fixedLineHeight(LyricLayout layout, int index) {
  final metric = layout.metrics[index];
  // metric.height 就是非当前行的实际绘制高度（activeHeight * ratio），
  // 槽高与 getLineHeight(false, i) 完全一致，lineOffsetY 与实际绘制对齐。
  final main = metric.height;
  if (metric.translationHeight == 0) return main;
  return main + metric.translationHeight + layout.style.translationLineGap;
}

double _activeDelta(LyricLayout layout, int active) => 0;

Float64List _computePrefixNormalY(LyricLayout layout) {
  final metrics = layout.metrics;
  final lineGap = layout.style.lineGap;
  final table = Float64List(metrics.length + 1);
  var y = 0.0;
  for (var i = 0; i < metrics.length; i++) {
    table[i] = y;
    y += _fixedLineHeight(layout, i) + lineGap;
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

LineMetrics _measureFullLine(LyricLine line, LyricLayout layout) {
  final measured = LyricLayout.compute(
    LyricModel(lines: [line]),
    layout.style,
    layout.viewSize,
  ).metrics.single;
  // Same drawn-size basis as _NormalLine so getLineHeight(false, i)
  // (and thus lineOffsetY / getLineHeight) never changes when a
  // line is upgraded to full metrics; activeHeight is untouched.
  final ratio = _fontRatio(layout);
  return measured.copyWith(
    width: measured.activeWidth * ratio,
    height: measured.activeHeight * ratio,
  );
}

class _NormalLine extends LineMetrics {
  _NormalLine(
    LyricLine line,
    TextPainter main,
    TextPainter translation,
    double ratio,
  ) : super(
        line: line,
        // 只持有 active 尺寸（普通色）这一份 TextPainter，也不做
        // 第二次测量：普通行（height/width）直接取绘制尺寸
        // active * ratio，与 _fixedLineHeight 和完整行完全一致。
        width: main.width * ratio,
        height: main.height * ratio,
        translationWidth: line.translation == null ? 0 : translation.width,
        translationHeight: line.translation == null ? 0 : translation.height,
        textPainter: main,
        translationTextPainter: translation,
        activeWidth: main.width,
        activeHeight: main.height,
        activeTextPainter: main,
        textMaskPainter: main,
        activeMaskPainter: main,
        metrics: const [],
        activeMetrics: const [],
      );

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
      // Pre-wrap at active size (normal color): growing to
      // current never adds a line; drawn scaled down.
      measure(
        line.text,
        style.activeStyle.copyWith(color: style.textStyle.color),
      ),
      measure(line.translation, style.translationStyle),
      _fontRatio(layout),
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
  // _NormalLine aliases its single painter into every slot; never
  // dispose the same TextPainter twice.
  final disposed = <TextPainter>{};
  void disposeOnce(TextPainter painter) {
    if (disposed.add(painter)) painter.dispose();
  }

  disposeOnce(metric.textPainter);
  disposeOnce(metric.activeTextPainter);
  if (metric is! _NormalLine) {
    disposeOnce(metric.textMaskPainter);
    disposeOnce(metric.activeMaskPainter);
  }
  disposeOnce(metric.translationTextPainter);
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
      // Smoothstep (zero slope at both ends of each fade zone)
      // instead of two linear segments: the old 0 -> .38 -> 1
      // ramp had slope kinks at the midpoint and at the fade
      // boundary, and glyphs crossing the boundary showed a
      // visible horizontal cut/dashed line (Mach band + the
      // strip clip edge). Alpha now eases in from the viewport
      // edge and flattens to 1 before the mid region, so there
      // is no hard alpha step anywhere.
      double smooth(double t) {
        final v = t * t * (3 - 2 * t);
        // v^1.2 (was v^2, too heavy; smoother than plain 1.0): plain
        // smoothstep left a glyph sliver visible as a dashed line
        // (alpha ~.16 a quarter in); 1.5 keeps the edge sliver
        // faint, flattens to 1 with zero slope at the boundary,
        // and lines near the edge stay readable like Salt.
        return math.pow(v, 1.2).toDouble();
      }

      final colors = <Color>[];
      final stops = <double>[];
      void addStop(double stop, double alpha) {
        if (stops.isNotEmpty && stop <= stops.last) return;
        stops.add(stop.clamp(0.0, 1.0));
        colors.add(Colors.black.withValues(alpha: alpha.clamp(0.0, 1.0)));
      }

      if (top > 0) {
        for (var i = 0; i <= 12; i++) {
          final t = i / 12;
          addStop(top * t, smooth(t));
        }
      } else {
        addStop(0, 1);
      }
      addStop(1 - bottom, 1);
      if (bottom > 0) {
        for (var i = 1; i <= 12; i++) {
          final t = i / 12;
          addStop(1 - bottom + bottom * t, 1 - smooth(t));
        }
      }
      _shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: colors,
        stops: stops,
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
  // 每个 (slot, index) 一条：同一 slot 在视口内多行间来回失配时
  // 不再反复 dispose/新建 TextPainter（长歌已播行每帧重排）。
  static const int _maxEntries = 128;
  final Map<(_TextPainterSlot, int), _CachedStyledPainter> _entries = {};

  TextPainter obtain({
    required _TextPainterSlot slot,
    required int index,
    required TextPainter sourcePainter,
    required TextSpan sourceSpan,
    required Color color,
    required double maxWidth,
  }) {
    final colorValue = color.toARGB32();
    final key = (slot, index);
    final existing = _entries.remove(key);
    if (existing != null &&
        // 同一预选句变为当前句时颜色不变，但字号和换行已变。
        identical(existing.sourcePainter, sourcePainter) &&
        existing.colorValue == colorValue &&
        existing.maxWidth == maxWidth) {
      _entries[key] = existing; // 命中后移到队尾（LRU）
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
    _entries[key] = _CachedStyledPainter(
      index: index,
      sourcePainter: sourcePainter,
      colorValue: colorValue,
      maxWidth: maxWidth,
      painter: painter,
    );
    while (_entries.length > _maxEntries) {
      final oldestKey = _entries.keys.first;
      _entries.remove(oldestKey)?.painter.dispose();
    }
    return painter;
  }

  void clear() {
    for (final entry in _entries.values) {
      entry.painter.dispose();
    }
    _entries.clear();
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
  static const int _maxEntries = 48;
  // 动画中间态（0.1 档位）单独一个 LRU：不挤占稳态 48 条，
  // 切句结束后稳态缓存仍完整。
  static const int _maxAnimEntries = 48;
  Duration? _lastCreationFrame;

  LyricLayout? _layout;
  LyricStyle? _style;
  int _dprKey = -1;
  double _viewWidth = -1;
  final LinkedHashMap<int, _CachedBlurredLine> _entries = LinkedHashMap();
  final LinkedHashMap<int, _CachedBlurredLine> _animEntries = LinkedHashMap();

  void _syncScope(
    LyricLayout layout,
    LyricStyle style,
    int dprKey,
    double viewWidth,
  ) {
    // Style is rebuilt (copyWith) on every player-page build, so
    // identical() almost always misses: the whole blur cache was
    // cleared on any parent rebuild, and lines flipped between
    // cached bitmaps and direct blur for a frame (occasional
    // slight flicker). Compare by value instead.
    // A height-only resize creates a new LyricLayout wrapping
    // the SAME metrics; keying on layout identity cleared every
    // blurred bitmap each swipe frame. Compare metrics identity
    // (first entry + length, same rule as onLayoutChange) instead
    // of only comparing length.
    final sameMetrics =
        _layout != null &&
        _layout!.metrics.length == layout.metrics.length &&
        (layout.metrics.isEmpty ||
            identical(_layout!.metrics.first, layout.metrics.first));
    if (sameMetrics &&
        _stylesEquivalent(_style, style) &&
        _dprKey == dprKey &&
        _viewWidth == viewWidth) {
      _layout = layout;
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
    bool animated = false,
  }) {
    final safeDpr = dpr.isFinite && dpr > 0 ? dpr : 1.0;
    final dprKey = (safeDpr * 100).round();
    _syncScope(layout, style, dprKey, viewWidth);

    // Steady lines quantize to 0.05 steps; animated lines quantize
    // to 0.1 steps in their own LRU. Callers also draw the realtime
    // fallback with this exact qSigma, so a cache miss never changes
    // the drawn blur amount (no per-frame flicker between quantized
    // cached bitmaps and exact-sigma live blurs).
    final qSigma = animated
        ? (sigma * 10).round() / 10
        : (sigma * 20).round() / 20;
    final sigmaKey = (qSigma * 100).round();
    final cacheKey = (index << 16) ^ (sigmaKey & 0xFFFF);
    final entries = animated ? _animEntries : _entries;
    final maxEntries = animated ? _maxAnimEntries : _maxEntries;
    final existing = entries.remove(cacheKey);
    if (existing != null) {
      entries[cacheKey] = existing;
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
      recordCanvas.saveLayer(bounds, _LyricDrawHelper.blurPaintFor(qSigma));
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

      while (entries.length >= maxEntries) {
        final oldestKey = entries.keys.first;
        final evicted = entries.remove(oldestKey);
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
      entries[cacheKey] = created;
      return created;
    } catch (_) {
      picture?.dispose();
      return null;
    }
  }

  /// 只释放动画中间态位图，保留稳态位图缓存。
  void clearAnimated() {
    for (final entry in _animEntries.values) {
      entry.image.dispose();
    }
    _animEntries.clear();
  }

  void clear() {
    for (final entry in _entries.values) {
      entry.image.dispose();
    }
    _entries.clear();
    clearAnimated();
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
  static final Map<int, Paint> _blurPaintCache = {};

  static const int _maxCachedPaints = 256;

  /// 动画中间态会产生大量 sigma/alpha 组合：带上限的 LRU，命中后移到
  /// 队尾，超限淘汰最旧，避免 static 缓存无限增长。
  static Paint _boundedPaint(
    Map<int, Paint> cache,
    int key,
    Paint Function() create,
  ) {
    final hit = cache.remove(key);
    if (hit != null) {
      cache[key] = hit;
      return hit;
    }
    final paint = create();
    cache[key] = paint;
    while (cache.length > _maxCachedPaints) {
      cache.remove(cache.keys.first);
    }
    return paint;
  }

  static Paint blurPaintFor(double sigma) {
    // 0.01 steps: blur must change gradually every frame, 0.25
    // steps were visible as sudden jumps.
    final q = (sigma * 100).round() / 100;
    final key = (q * 100).round();
    return _boundedPaint(
      _blurPaintCache,
      key,
      () => Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: q, sigmaY: q),
    );
  }

  static final Map<int, Paint> _alphaPaintCache = {};

  /// Modulating paint for drawing a cached blurred bitmap at the
  /// line's depth alpha.
  static Paint alphaPaintFor(double alpha) {
    final a = (alpha.clamp(0.0, 1.0) * 100).round();
    return _alphaPaintCache.putIfAbsent(
      a,
      () => Paint()
        ..filterQuality = FilterQuality.low
        ..color = Color.fromRGBO(255, 255, 255, a / 100),
    );
  }

  static final Map<int, Paint> _blurAlphaPaintCache = {};

  /// Blur+alpha paint with quantized sigma/alpha, reused across frames
  /// instead of allocating a Paint + ImageFilter every frame.
  static Paint blurAlphaPaintFor(double sigma, double alpha) {
    final q = (sigma * 100).round() / 100;
    final a = (alpha.clamp(0.0, 1.0) * 100).round() / 100;
    // alpha 满档 100 不能与下一档 sigma 的 0 档撞键：按 101 进制编码。
    final key = (q * 100).round() * 101 + (a * 100).round();
    return _boundedPaint(
      _blurAlphaPaintCache,
      key,
      () => Paint()
        ..imageFilter = ui.ImageFilter.blur(sigmaX: q, sigmaY: q)
        ..color = Color.fromRGBO(255, 255, 255, a),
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
    bool isActive,
    LyricLineSwitchState switchState,
    TextPainter painter, [
    _SwitchChoreo? choreo,
  ]) {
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
    // Lines are laid out at the active size; non-current lines draw
    // scaled by _fontRatio even when the switch animation itself is
    // disabled (e.g. macOS), matching their slot height.
    if (layout.style.enableSwitchAnimation != true) {
      final activeHeight = metric.activeHeight;
      if (activeHeight <= 0) return 0;
      final ratio = _fontRatio(layout);
      final scale = isActive ? 1.0 : ratio;
      final drawnHeight = activeHeight * scale;
      final slotMainHeight = activeHeight * ratio;
      final yShift = -(drawnHeight - slotMainHeight) / 2;
      canvas.translate(transX, yShift);
      canvas.scale(scale);
      canvas.translate(-transX, 0.0);
      return yShift + drawnHeight - activeHeight;
    }
    // Unified layout size, visual scale only. Non-current
    // lines draw at ratio (the normal text size); the
    // current line draws at 1.0, i.e. 10% larger, center-anchored
    // so its small excess over the slot splits into the lineGap
    // above and below instead of pushing into the next row.
    final activeHeight = metric.activeHeight;
    if (activeHeight <= 0) return 0;
    final ratio = _fontRatio(layout);
    final double scale;
    if (index == switchState.enterIndex) {
      final grow = choreo?.enterGrow ?? switchState.enterAnimationValue;
      scale = ratio + (1 - ratio) * grow.clamp(0.0, 1.0);
    } else if (index == switchState.exitIndex) {
      final shrink = choreo?.exitShrink ?? switchState.exitAnimationValue;
      scale = 1 - (1 - ratio) * shrink.clamp(0.0, 1.0);
    } else {
      scale = ratio;
    }
    final drawnHeight = activeHeight * scale;
    final slotMainHeight = activeHeight * ratio;
    final yShift = -(drawnHeight - slotMainHeight) / 2;
    canvas.translate(transX, yShift);
    canvas.scale(scale);
    canvas.translate(-transX, 0.0);
    // Translation follows the drawn main-text bottom.
    return yShift + drawnHeight - activeHeight;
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
    required Map<int, double> highlightWidths,
    _SwitchChoreo? choreo,
  }) {
    final isActive = playIndex == index;
    final layoutStyle = layout.style;

    // While shrinking, the exit line paints its active-size layout
    // scaled by font ratio inside its fixed slot (see
    // handleSwitchAnimation); no cross-fade to the normal layout,
    // which ghosted both wraps on top of each other.
    final isExitSwitching =
        style.enableSwitchAnimation &&
        index == switchState.exitIndex &&
        metric is! _NormalLine;
    // Always the active-size layout (pre-wrapped); non-current
    // lines are scaled down in handleSwitchAnimation.
    final basePainter = metric.activeTextPainter;
    final oldSpan = basePainter.text! as TextSpan;

    var highlightOpacity = 1.0;
    Color? animatedMainColor;
    if (style.enableSwitchAnimation) {
      final normalColor = layoutStyle.textStyle.color;
      final activeColor = layoutStyle.activeStyle.color;
      if (index == switchState.enterIndex) {
        // Brighten as it de-blurs; karaoke highlight only fades in
        // while it grows during the scroll.
        final brighten = choreo == null
            ? switchState.enterAnimationValue
            : math.max(choreo.enterDeblur, choreo.enterGrow);
        animatedMainColor = Color.lerp(normalColor, activeColor, brighten);
        // Highlight fades in as the line clears, not only once it
        // grows during the scroll: waiting for grow left the whole
        // entering line at dim base alpha (.42->.55) for ~half the
        // switch, which read as a translucent mask over the lyrics.
        highlightOpacity = choreo == null
            ? switchState.enterAnimationValue
            : math.max(choreo.enterDeblur, choreo.enterGrow);
      } else if (index == switchState.exitIndex) {
        // Highlight cancels first; color follows the shrink.
        animatedMainColor = Color.lerp(
          activeColor,
          normalColor,
          choreo?.exitShrink ?? switchState.exitAnimationValue,
        );
        highlightOpacity =
            1.0 - (choreo?.exitHighlight ?? switchState.exitAnimationValue);
      }
    }
    // 非当前行始终使用普通颜色；关闭换句动画（如 macOS）时也不能沿用
    // activeTextPainter 自带的高亮色，否则旧当前行升级成完整 metric 后
    // 离开当前句会一直比其他普通行亮。
    if (animatedMainColor == null && !isActive) {
      animatedMainColor = layoutStyle.textStyle.color;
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
      // Plain lines reaching here are full metrics (former active);
      // _NormalLine painters already carry the normal color.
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
      isActive,
      switchState,
      basePainter,
      choreo,
    );
    mainPainter.paint(canvas, Offset.zero);
    if (isActive) {
      highlightWidths[index] = metric.words?.isNotEmpty == true
          ? activeHighlightWidth
          : double.infinity;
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
        highlightOpacity > 0 &&
        style.enableSwitchAnimation) {
      drawHighlight(
        canvas,
        size,
        layout,
        style,
        playIndex,
        switchState,
        isSelecting,
        isExitSwitching ? metric.activeMaskPainter : metric.textMaskPainter,
        isExitSwitching ? metric.activeMetrics : metric.metrics,
        highlightTotalWidth: highlightWidths[index] ?? double.infinity,
        animationOpacity: highlightOpacity,
      );
    }
    canvas.restore();

    final mainHeight = metric.activeHeight;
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
            choreo == null
                ? switchState.enterAnimationValue
                : math.max(choreo.enterDeblur, choreo.enterGrow),
          );
        } else if (index == switchState.exitIndex) {
          animatedTranslationColor = Color.lerp(
            activeTransColor,
            normalTransColor,
            choreo?.exitShrink ?? switchState.exitAnimationValue,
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

/// Timeline for one sequential line switch: de-blur in place, then
/// scroll; lines above move first and the block below is pulled
/// up together with a slight lag (see [_WaveParams.delayMsFor]).
/// Spacing stretches while the wave passes and recovers at the end;
/// lag is monotonic in line index, so lines never overlap.
/// Phase values for one sequential switch, all 0..1, choreographed
/// as: exit highlight cancels first, then exit shrinks while the
/// enter line de-blurs at normal size, then the list scrolls up
/// while the enter line grows to active size.
class _SwitchChoreo {
  const _SwitchChoreo({
    required this.exitHighlight,
    required this.exitShrink,
    required this.enterDeblur,
    required this.enterGrow,
  });
  final double exitHighlight;
  final double exitShrink;
  final double enterDeblur;
  final double enterGrow;
}

class _WaveParams {
  const _WaveParams({
    required this.exitIndex,
    required this.delta,
    required this.deblurMs,
    required this.scrollMs,
    this.scrollStartMs = 260,
    this.enterBlurSigma = 0,
    this.exitBlurSigma = 0,
    this.enterAlpha = 1,
    this.exitAlpha = 1,
  });

  final int exitIndex;
  final double delta;
  final int deblurMs;
  // Blur the enter line had before the switch / the exit line
  // ends with, by jump distance: a far tap jump must de-blur
  // from its real (heavier) sigma, not the adjacent-line sigma,
  // or it pops clearer in one frame.
  final double enterBlurSigma;
  final double exitBlurSigma;
  // Depth alpha the enter line starts from / exit line ends at
  // (far tap jumps start/end faint, sequential switches are 1).
  final double enterAlpha;
  final double exitAlpha;
  final int scrollMs;
  final int scrollStartMs;

  // Wave shape (Salt comparison): lines below the current one
  // move together as a group with only a slight lag, not one by
  // one. The old linear 80ms/line stagger spread the lines below
  // over 160-560ms, so each started visibly after the one above.
  // Delay is now a saturating curve of signed rank (negative =
  // leading side above the exit line, positive = trailing side
  // below): above lines still lead (-58/-88/-104/-112ms), the
  // enter line lags 40ms, and everything below it clusters at
  // 56-90ms so the block below scrolls up together. Still
  // monotonic in rank, so spacing only stretches, never overlaps.
  static const int maxDelayMs = 90;

  static double delayMsFor(int signedRank) {
    if (signedRank < 0) {
      return -120.0 * (1 - math.exp(signedRank / 1.5));
    }
    if (signedRank == 0) return 0;
    return 40.0 + 50.0 * (1 - math.exp(-(signedRank - 1) / 2.5));
  }

  // Phase timeline (ms from switch start):
  //   0-250   exit highlight cancels (white -> base), size unchanged
  //   200-600 exit shrinks to normal size/color, blur ramps in
  //   0-600   enter de-blurs in place at normal size
  //   400-    list scrolls up; enter grows with its scroll progress
  static const int highlightMs = 190;
  static const int shrinkStartMs = 150;
  static const int shrinkMs = 320;

  int get totalMs => scrollStartMs + scrollMs + maxDelayMs;

  /// 0..1 focus shift exit->enter for far-line blur. Before the
  /// switch every line's sigma came from its distance to the exit
  /// line; the instant playIndex increments that distance jumps by
  /// one for ALL far lines, so their sigma stepped in one frame
  /// (the far-line flash). Cross-fading old/new sigma over the
  /// whole switch makes it continuous.
  double focusProgress(double progress) {
    final t = progress * totalMs;
    final raw = (t / (scrollStartMs + scrollMs)).clamp(0.0, 1.0);
    return Curves.easeInOutCubic.transform(raw);
  }

  _SwitchChoreo choreo(double progress, Curve scrollCurve) {
    final t = progress * totalMs;
    double phase(int start, int dur, Curve curve) =>
        curve.transform(((t - start) / dur).clamp(0.0, 1.0));
    final growRaw = ((t - scrollStartMs - delayMsFor(1)) / scrollMs).clamp(
      0.0,
      1.0,
    );
    return _SwitchChoreo(
      exitHighlight: phase(0, highlightMs, Curves.easeOutCubic),
      exitShrink: phase(shrinkStartMs, shrinkMs, Curves.easeInOutCubic),
      enterDeblur: phase(0, deblurMs, Curves.easeInOutCubic),
      enterGrow: scrollCurve.transform(growRaw),
    );
  }
}

/// Salt-like depth blur: sigma grows sub-linearly with distance
/// (adjacent line only lightly blurred and still readable, far
/// lines much softer) instead of the old linear step capped at
/// distance 3, where every far line had identical blur. Sigma =
/// blurStep * distance^0.82, capped at maxBlurSigma * 1.35 (only
/// far lines with low alpha reach the cap).
double _blurSigmaForDistance(
  int distance,
  double blurStep,
  double maxBlurSigma,
) {
  if (distance <= 0 || blurStep <= 0 || maxBlurSigma <= 0) return 0;
  return math
      .min(maxBlurSigma * 1.35, blurStep * math.pow(distance, 0.82))
      .toDouble();
}

/// Opacity falloff with distance, the other half of Salt's depth:
/// adjacent line full strength, then 0.78 / 0.62 / 0.52 / 0.44,
/// far lines fading into the background instead of all sitting at
/// the same brightness with only blur to separate them.
double _blurAlphaForDistance(int distance) {
  if (distance <= 1) return 1;
  return 1 / (1 + 0.28 * math.pow(distance - 1, 1.15));
}

double _waveOffset(
  _WaveParams? wave,
  double progress,
  int index,
  Curve scrollCurve,
) {
  if (wave == null || progress <= 0 || progress >= 1) return 0;
  // Order: lines ABOVE the current line move first (negative delay
  // = lead, they start before the global scroll), then the current
  // (exit) line with the scroll, then lines below are pulled up
  // after it (positive delay = lag). Offset is monotonic in index,
  // so spacing only stretches, never overlaps.
  final rank = index - wave.exitIndex;
  // Backward jump (delta < 0, tapping a line above): the stagger
  // order must reverse -- lines below move down first and pull
  // the ones above after them. Keeping the forward order made
  // offsets decrease with index, compressing spacing into the
  // overlap/ghost seen on tap jumps. Either way the offset is
  // monotonic in index, so spacing only stretches.
  // 前导延迟不得早于动画起点（t=0）之前：点击跳转的 scrollStartMs 只有 60ms，
  // 负延迟若超过它会让部分上方行在 progress=0 之后立刻产生非零偏移（首帧跳变）。
  final delayMs = math
      .max(
        _WaveParams.delayMsFor(wave.delta >= 0 ? rank : -rank),
        -wave.scrollStartMs.toDouble(),
      )
      .toDouble();
  final elapsedMs = progress * wave.totalMs;
  final pGlobal = ((elapsedMs - wave.scrollStartMs) / wave.scrollMs).clamp(
    0.0,
    1.0,
  );
  final pLine = ((elapsedMs - wave.scrollStartMs - delayMs) / wave.scrollMs)
      .clamp(0.0, 1.0);
  return wave.delta *
      (scrollCurve.transform(pGlobal) - scrollCurve.transform(pLine));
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
    required this.waveParams,
    required this.waveAnimation,
    required this.style,
    required this.maxBlurSigma,
    required this.blurStep,
    required this.devicePixelRatio,
    required this.blurCache,
    required this.textPainterCache,
    required this.highlightWidths,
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
  final _WaveParams? waveParams;
  final Animation<double> waveAnimation;
  final LyricStyle style;
  final double maxBlurSigma;
  final double blurStep;
  final double devicePixelRatio;
  final _BlurredLineImageCache blurCache;
  final _StyledTextPainterCache textPainterCache;
  final Map<int, double> highlightWidths;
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
    final shouldStaySharp = distance == 0 || isSelecting || maxBlurSigma <= 0;

    final choreo =
        (waveParams != null &&
            switchState.enterIndex == playIndex &&
            switchState.exitIndex == waveParams!.exitIndex)
        ? waveParams!.choreo(waveAnimation.value, style.scrollCurve)
        : null;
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
        highlightWidths: highlightWidths,
        choreo: choreo,
      );
    }

    canvas.save();
    canvas.translate(0, item.y);

    if (shouldStaySharp) {
      paintRaw(canvas, selecting: isSelecting, inAnchor: item.isInAnchorArea);
      canvas.restore();
      return;
    }

    // During a wave the exiting line stays driven by exitShrink for
    // the whole switch (not only until exitShrink hits 1, which used
    // to switch its sigma formula mid-flight and drop blur sharply).
    final isExitWaveLine = choreo != null && index == waveParams!.exitIndex;
    final isExitingLine =
        isExitWaveLine ||
        (choreo == null &&
            style.enableSwitchAnimation &&
            index == switchState.exitIndex &&
            switchState.exitAnimationValue < 1.0);
    // Exit blur ramps in with the shrink (after highlight cancel),
    // not while the highlight is still cancelling. exitBlurSigma /
    // exitAlpha equal the post-switch steady values for the new
    // distance, so the line hands off seamlessly when the wave ends.
    var sigma = isExitWaveLine
        ? waveParams!.exitBlurSigma * choreo.exitShrink
        : isExitingLine
        ? (waveParams != null && waveParams!.exitBlurSigma > 0
                  ? waveParams!.exitBlurSigma
                  : blurStep) *
              switchState.exitAnimationValue
        : _blurSigmaForDistance(distance, blurStep, maxBlurSigma);
    if (sigma <= 0.05) {
      assert(() {
        BlurredLyricView.debugOnBlurSigma?.call(index, sigma);
        return true;
      }());
      paintRaw(canvas, selecting: isSelecting, inAnchor: item.isInAnchorArea);
      canvas.restore();
      return;
    }

    // Depth alpha: far lines fade with distance (Salt-like).
    // Exit line fades toward its end alpha with the shrink;
    // far lines interpolate old->new alpha with sigma below.
    var lineAlpha = isExitWaveLine
        ? 1 - (1 - waveParams!.exitAlpha) * choreo.exitShrink.clamp(0.0, 1.0)
        : isExitingLine
        ? 1 -
              (1 - (waveParams?.exitAlpha ?? 1)) *
                  switchState.exitAnimationValue.clamp(0.0, 1.0)
        : _blurAlphaForDistance(distance);

    final isExiting = isExitingLine;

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
    final ratio = _fontRatio(layout);
    final drawnScale = isExitingLine
        ? 1 -
              (1 - ratio) *
                  (choreo?.exitShrink ?? switchState.exitAnimationValue).clamp(
                    0.0,
                    1.0,
                  )
        : ratio;
    final totalHeight =
        metric.activeHeight * drawnScale +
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
      Rect boundsFor(double sig) {
        final pd = math.max(12.0, (sig * 3.0).ceilToDouble());
        return Rect.fromLTRB(
          (minX - pd).floorToDouble(),
          -pd,
          (maxX + pd).ceilToDouble(),
          (totalHeight + pd).ceilToDouble(),
        );
      }

      _CachedBlurredLine? obtainSigma(double sig, {bool animated = false}) =>
          blurCache.obtain(
            layout: layout,
            style: style,
            index: index,
            sigma: sig,
            dpr: devicePixelRatio,
            viewWidth: size.width,
            bounds: boundsFor(sig),
            drawContent: (recordCanvas) =>
                paintRaw(recordCanvas, selecting: false, inAnchor: false),
            animated: animated,
          );

      // Far-line blur during a sequential switch: sigma used to
      // step instantly when playIndex incremented (distance changes
      // by one for every far line in the same frame) -> flash.
      // Cross-fading old/new bitmaps (srcOver old at 1-p, plus
      // new at p) leaked the background through the text by
      // (1-a*(1-p)) instead of (1-a), so every far line looked
      // veiled/masked during the switch. Instead interpolate sigma
      // itself and draw ONE bitmap at full alpha: brightness/alpha
      // stay exact (single draw, no overlay).
      final focusP = choreo == null
          ? 1.0
          : waveParams!.focusProgress(waveAnimation.value);
      final animating = choreo != null && focusP < 1.0;
      if (animating) {
        final oldDistance = (index - waveParams!.exitIndex).abs();
        final sigmaOld = _blurSigmaForDistance(
          oldDistance,
          blurStep,
          maxBlurSigma,
        );
        if ((sigmaOld - sigma).abs() > 0.01) {
          sigma = sigmaOld + (sigma - sigmaOld) * focusP;
        }
        final alphaOld = _blurAlphaForDistance(oldDistance);
        if ((alphaOld - lineAlpha).abs() > 0.01) {
          lineAlpha = alphaOld + (lineAlpha - alphaOld) * focusP;
        }
      }
      // Quantize once and use the SAME sigma for both the cached
      // bitmap and the live fallback below, so misses never draw a
      // different blur level from cache hits.
      final qSigma = animating
          ? (sigma * 10).round() / 10
          : (sigma * 20).round() / 20;
      final cached = obtainSigma(qSigma, animated: animating);
      sigma = qSigma;
      assert(() {
        BlurredLyricView.debugOnBlurSigma?.call(index, sigma);
        return true;
      }());
      if (sigma <= 0.05) {
        paintRaw(canvas, selecting: isSelecting, inAnchor: item.isInAnchorArea);
        canvas.restore();
        return;
      }
      if (cached != null) {
        canvas.drawImageRect(
          cached.image,
          cached.srcRect,
          cached.dstRect,
          _LyricDrawHelper.alphaPaintFor(lineAlpha),
        );
        canvas.restore();
        return;
      }
    }

    // Full alpha always: the exit line's old 1.0->0.8 layer-alpha
    // dip (on top of highlight cancel + color lerp + blur) made it
    // look covered by a translucent mask during the switch.
    assert(() {
      BlurredLyricView.debugOnBlurSigma?.call(index, sigma);
      return true;
    }());
    final layerPaint = _LyricDrawHelper.blurAlphaPaintFor(sigma, lineAlpha);
    canvas.saveLayer(bounds, layerPaint);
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

    double top(int index) => prefixNormalY[index];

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
    if (low > 0) low -= 1;
    var totalTranslateY = top(low) - scrollY;
    var selectedIndex = -1;
    final showLineRects = <int, Rect>{};
    final visibleLines = <_VisibleStaticLine>[];

    for (var i = low; i < metrics.length; i++) {
      final isActive = i == playIndex;
      final lineHeight = _fixedLineHeight(layout, i);
      final accumulateHeight = lineHeight;
      final lineY = totalTranslateY;
      totalTranslateY += accumulateHeight;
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
          // 当前行上报放大后的高度（与 lineOffsetY /
          // _scrollOffsetForLine 的居中基准一致），非当前行用固定槽高。
          i == playIndex
              ? lineHeight + (1 - _fontRatio(layout)) * metrics[i].activeHeight
              : lineHeight,
        );
        if (!activeLineOnly && !isActive) {
          final distance = (i - playIndex).abs();
          // Top-first wave: each line below the exiting one starts
          // scrolling 35ms after the line above it, pulled up after
          // the top of the list.
          final waveLag = _waveOffset(
            waveParams,
            waveAnimation.value,
            i,
            style.scrollCurve,
          );
          final hasBlur = !isSelecting && maxBlurSigma > 0 && distance > 0;
          final sigma = hasBlur
              ? _blurSigmaForDistance(distance, blurStep, maxBlurSigma)
              : 0.0;
          final pad = sigma > 0
              ? math.max(12.0, (sigma * 3.0).ceilToDouble())
              : 4.0;
          final maxHeight = lineHeight;
          visibleLines.add(
            _VisibleStaticLine(
              index: i,
              y: lineY + waveLag,
              topBound: lineY + waveLag - pad,
              bottomBound: lineY + waveLag + maxHeight + pad,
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

    // Snap the strip boundaries to the physical pixel grid.
    // fadeTopPx is 96 logical px; at a fractional device-pixel
    // boundary the top strip's bottom edge and the mid clip's
    // top edge both anti-alias over the same row, double-drawing
    // glyphs there as a brighter dashed horizontal line.
    double snapPx(double v) => devicePixelRatio > 0
        ? (v * devicePixelRatio).round() / devicePixelRatio
        : v;
    final fadeTopPx = snapPx(fade.top * size.height);
    final fadeBottomPx = snapPx(fade.bottom * size.height);
    final midBottom = snapPx(size.height - fadeBottomPx);
    final maskPaint = fadeShaderCache.maskPaintFor(
      size,
      size.height > 0 ? fadeTopPx / size.height : fade.top,
      size.height > 0 ? fadeBottomPx / size.height : fade.bottom,
    );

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
      if (fadeTopPx > 0 && item.topBound < fadeTopPx && item.bottomBound > 0) {
        hasTop = true;
      }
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
        if (item.topBound < fadeTopPx && item.bottomBound > 0) {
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
        !identical(oldDelegate.waveParams, waveParams) ||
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
    required this.waveParams,
    required this.waveAnimation,
    required this.blurStep,
    required this.maxBlurSigma,
    required super.style,
    required this.devicePixelRatio,
    required this.textPainterCache,
    required this.highlightWidths,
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
  final Map<int, double> highlightWidths;
  final _FadeShaderCache fadeShaderCache;
  final _WaveParams? waveParams;
  final Animation<double> waveAnimation;
  final double blurStep;
  final double maxBlurSigma;
  final double devicePixelRatio;
  _SwitchChoreo? _choreo;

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
      highlightWidths: highlightWidths,
      choreo: _choreo,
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
    var lineY = currentPlayIndex < prefixNormalY.length
        ? prefixNormalY[currentPlayIndex] - currentScrollY
        : _fallbackLineY(currentPlayIndex, currentScrollY);
    // Lag slightly behind the top of the list during the wave scroll.
    final enterValue = switchState.enterAnimationValue;
    _choreo =
        (waveParams != null &&
            switchState.enterIndex == currentPlayIndex &&
            switchState.exitIndex == waveParams!.exitIndex)
        ? waveParams!.choreo(waveAnimation.value, style.scrollCurve)
        : null;
    final switching =
        style.enableSwitchAnimation &&
        switchState.exitIndex >= 0 &&
        switchState.enterIndex == currentPlayIndex &&
        (_choreo != null
            ? waveAnimation.value < 1.0
            : enterValue < 1.0 || switchState.exitAnimationValue < 1.0);
    lineY += _waveOffset(
      waveParams,
      waveAnimation.value,
      currentPlayIndex,
      style.scrollCurve,
    );
    final activeLineHeight = _fixedLineHeight(layout, currentPlayIndex);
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
      // De-blur in place first: start at the same sigma the line had
      // as the blurred next line and clear to sharp over the enter
      // animation, before the scroll carries it to the center.
      final deblur = _choreo?.enterDeblur ?? enterValue;
      // maxBlurSigma <= 0 表示模糊被关闭（如横屏）：此时不能把 enterBlurSigma==0
      // 回退到 blurStep，否则关闭模糊后当前句仍每次换句先模糊再清晰。
      final baseSigma =
          (_choreo != null &&
              waveParams != null &&
              waveParams!.enterBlurSigma > 0)
          ? waveParams!.enterBlurSigma
          : blurStep;
      final sigma = switching && maxBlurSigma > 0
          ? baseSigma * (1 - deblur)
          : 0.0;
      targetCanvas.save();
      if (sigma > 0.05) {
        final pad = math.max(12.0, sigma * 3);
        targetCanvas.saveLayer(
          Rect.fromLTWH(
            -pad,
            lineY - pad,
            size.width + pad * 2,
            activeLineHeight + pad * 2,
          ),
          // Alpha rises from the line's depth alpha to 1 with
          // the de-blur (sequential enter starts at 1, no dip).
          _LyricDrawHelper.blurAlphaPaintFor(
            sigma,
            switching
                ? (waveParams?.enterAlpha ?? 1) +
                      (1 - (waveParams?.enterAlpha ?? 1)) * deblur
                : 1.0,
          ),
        );
      }
      targetCanvas.translate(0, lineY);
      drawLine(targetCanvas, metric, size, currentPlayIndex, isInAnchorArea);
      if (sigma > 0.05) targetCanvas.restore();
      targetCanvas.restore();
    }

    final fade = _resolveFadeFractions(style.fadeRange, size.height);
    if (fade != null) {
      // Same physical-pixel snapping as the static layer so both
      // layers share one fade boundary (no seam between layers).
      double snapPx(double v) => devicePixelRatio > 0
          ? (v * devicePixelRatio).round() / devicePixelRatio
          : v;
      final fadeTopPx = snapPx(fade.top * size.height);
      final fadeBottomPx = snapPx(fade.bottom * size.height);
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
            fadeShaderCache.maskPaintFor(
              size,
              size.height > 0 ? fadeTopPx / size.height : fade.top,
              size.height > 0 ? fadeBottomPx / size.height : fade.bottom,
            ),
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
      y += _fixedLineHeight(layout, i) + lineGap;
    }
    return y;
  }

  @override
  bool shouldRepaint(covariant _ActiveLyricPainter oldDelegate) {
    if (!identical(oldDelegate.layout, layout) ||
        !identical(oldDelegate.prefixNormalY, prefixNormalY) ||
        !identical(oldDelegate.waveParams, waveParams) ||
        oldDelegate.blurStep != blurStep ||
        oldDelegate.maxBlurSigma != maxBlurSigma ||
        oldDelegate.devicePixelRatio != devicePixelRatio ||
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
