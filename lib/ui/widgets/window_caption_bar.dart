import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../services/app_events.dart';

import '../../services/caption_service.dart';

/// 窗口顶部的透明标题栏。
///
/// 它替换掉被下沉掉的那条原生 caption：高度与原生完全一致（由原生按系统
/// 度量算出，见 [CaptionMetrics]），背景透明，让应用自己的极光/背景图透上来。
///
/// 为什么不画成一条实色
/// ==================
///
/// 画实色只是把「一条黑带」换成「一条更协调的带」，仍然是一条与内容割裂的
/// 横条。透明 + 露出应用背景，这条带才是「窗口的一部分」，而不是贴在窗口
/// 之上的附件。
///
/// 与内容的边界
/// ============
///
/// 本控件**只负责画**，不参与布局占位。它在 App 根部被放进 [Stack] 的最上层，
/// 而「内容整体下移」是通过给子树注入 `MediaQuery.padding.top` 完成的
/// （见 `main.dart` 的 `MediaQuery` 注入）。两者必须用同一个高度，否则会重叠
/// 或留缝——所以两边都只从 [CaptionMetrics] 取值。
class WindowCaptionBar extends StatefulWidget {
  const WindowCaptionBar({
    super.key,
    required this.metrics,
    required this.service,
  });

  final CaptionMetrics metrics;
  final CaptionService service;

  @override
  State<WindowCaptionBar> createState() => _WindowCaptionBarState();
}

class _WindowCaptionBarState extends State<WindowCaptionBar>
    with WidgetsBindingObserver {
  /// 当前是否最大化。决定「最大化」按钮画的是方框还是还原图标。
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    // 注册观察者：窗口尺寸变化（最大化、还原、贴边吸附、Win+↑）
    // 都会触发 didChangeMetrics，那里再向原生确认一次状态。
    WidgetsBinding.instance.addObserver(this);
    widget.service.onMaximizedChanged = _handleMaximizedChanged;
    _syncMaximized();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 只清理自己的回调：service 是 App 级单例，别的消费者可能还在用。
    if (widget.service.onMaximizedChanged == _handleMaximizedChanged) {
      widget.service.onMaximizedChanged = null;
    }
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    // 兜底路径之一：不依赖原生推送。
    //
    // 为什么需要兜底：原生侧在 WM_SIZE 里推 onMaximizedChanged，这条链路
    // 依赖跨引擎的方法通道；而窗口尺寸变化在 Dart 侧本身就有可靠通知
    // （didChangeMetrics），拿它作为触发点再去问一次真实状态，就不会出现
    // 「窗口已经最大化了、图标还停在最大化之前」的失同步。
    _syncMaximized();
  }

  /// 向原生查询当前最大化状态并同步到本地。
  Future<void> _syncMaximized() async {
    final value = await widget.service.queryMaximized();
    _applyMaximized(value);
  }

  void _handleMaximizedChanged(bool maximized) {
    _applyMaximized(maximized);
  }

  void _applyMaximized(bool maximized) {
    if (!mounted || maximized == _maximized) return;
    setState(() => _maximized = maximized);
  }

  /// 点「最大化 / 还原」。
  ///
  /// 先发命令，再回读真实状态：命令是异步的（PostMessage 到窗口过程），
  /// 不能假设「点了就立刻变成相反状态」，回读才是唯一可靠的事实来源。
  Future<void> _toggleMaximize() async {
    await widget.service.toggleMaximize();
    // 给窗口过程处理 SC_MAXIMIZE / SC_RESTORE 留出一帧以上。
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await _syncMaximized();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final themeDark = Theme.of(context).brightness == Brightness.dark;
    final metrics = widget.metrics;
    final service = widget.service;

    // 播放页始终是深色封面背景：浅色主题下按钮若沿用 onSurfaceVariant，
    // 盖上来后几乎看不见。播放页在最上层时切成浅色前景。
    return ValueListenableBuilder<bool>(
      valueListenable: AppEvents.playerPageOnTop,
      builder: (context, playerOnTop, _) {
        final isDark = themeDark || playerOnTop;
        final foreground =
            playerOnTop ? Colors.white : colorScheme.onSurfaceVariant;
        return SizedBox(
          height: metrics.height,
          child: Row(
            children: [
          // 左侧留白同时承担两个职责：拖动窗口、双击最大化/还原。
          //
          // 它必须真的接收手势（不能用 IgnorePointer 盖掉），否则这块区域
          // 就点不动了；但又不能吃掉下面页面的事件——它只覆盖顶栏那一条，
          // 而顶栏那一条本来就已经从内容里让出去了（见 main.dart 注入的
          // padding.top），下面没有任何内容被它遮住。
            Expanded(
              child: _DragArea(
                height: metrics.height,
                service: service,
              ),
            ),
          _WindowButton(
            icon: Icons.remove_rounded,
            width: metrics.buttonWidth,
            height: metrics.height,
            hoverColor: isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.06),
            foreground: foreground,
            onTap: service.minimize,
          ),
          _WindowButton(
            // 最大化时换成「还原」图标，与系统按钮的行为一致。
            icon: _maximized
                ? Icons.filter_none_rounded
                : Icons.crop_square_rounded,
            width: metrics.buttonWidth,
            height: metrics.height,
            hoverColor: isDark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.black.withValues(alpha: 0.06),
            foreground: foreground,
            onTap: _toggleMaximize,
          ),
          _WindowButton(
            icon: Icons.close_rounded,
            width: metrics.buttonWidth,
            height: metrics.height,
            // 关闭按钮的悬停色是红色：这是 Windows 的通用约定，
            // 不遵循反而会让用户犹豫。
            hoverColor: const Color(0xFFC42B1C),
            foreground: foreground,
            // 悬停到红色底上必须转成白字，否则深色主题下几乎看不见。
            hoverForeground: Colors.white,
            onTap: service.close,
          ),
        ],
      ),
    );
      },
    );
  }
}

/// 顶栏空白区域：拖动移动窗口、双击最大化/还原。
///
/// 为什么拖动要「按下后超过阈值再发」而不是按下就发：用户很可能只是想
/// 双击最大化，或者按下后发现点错了想松开。按下即发会让每一次误触都把
/// 窗口拽走。
class _DragArea extends StatefulWidget {
  const _DragArea({required this.height, required this.service});

  final double height;
  final CaptionService service;

  @override
  State<_DragArea> createState() => _DragAreaState();
}

class _DragAreaState extends State<_DragArea> {
  /// 判定「想拖动」的最小移动距离（逻辑像素）。
  ///
  /// 取 kTouchSlop 同量级：太小会被鼠标抖动误触发，太大会让拖动显得迟钝。
  static const double _dragThreshold = 4;

  Offset? _pressPosition;
  bool _dragStarted = false;

  void _handlePointerDown(PointerDownEvent event) {
    // 只有左键才开始拖拽。右键/中键在顶栏上按下后移动 ≥ 阈值也会触发
    // startDragMove()，让窗口莫名其妙跟着走。
    if (event.buttons != kPrimaryMouseButton) {
      _pressPosition = null;
      _dragStarted = false;
      return;
    }
    _pressPosition = event.position;
    _dragStarted = false;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_dragStarted) return;
    final start = _pressPosition;
    if (start == null) return;
    if ((event.position - start).distance < _dragThreshold) return;

    _dragStarted = true;
    // 只负责发起；之后的移动由 Windows 自己的窗口移动循环处理。
    widget.service.startDragMove();
  }

  void _handlePointerUp(PointerUpEvent event) {
    _pressPosition = null;
    _dragStarted = false;
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    _pressPosition = null;
    _dragStarted = false;
  }

  void _handleDoubleTap() {
    widget.service.toggleMaximize();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: _handlePointerCancel,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: _handleDoubleTap,
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _WindowButton extends StatefulWidget {
  const _WindowButton({
    required this.icon,
    required this.width,
    required this.height,
    required this.hoverColor,
    required this.foreground,
    required this.onTap,
    this.hoverForeground,
  });

  final IconData icon;
  final double width;
  final double height;
  final Color hoverColor;
  final Color foreground;
  final Color? hoverForeground;
  final VoidCallback onTap;

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final hovering = _hovered || _pressed;
    final color = hovering
        ? (widget.hoverForeground ?? widget.foreground)
        : widget.foreground;

    return MouseRegion(
      cursor: SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapCancel: () => setState(() => _pressed = false),
        onTapUp: (_) => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: Container(
          width: widget.width,
          height: widget.height,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: hovering ? widget.hoverColor : Colors.transparent,
            borderRadius: BorderRadius.zero,
          ),
          child: Icon(
            widget.icon,
            // 图标略小于原生（原生是 10px 描边字形，这里是 16px 图标）：
            // 顶栏变透明后，过大的图标会显得比内容更抢眼。
            size: 16,
            color: color,
          ),
        ),
      ),
    );
  }
}
