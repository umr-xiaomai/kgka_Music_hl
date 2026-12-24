import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../services/macos_system_service.dart';

/// 透明标题栏与 Flutter 共享窗口顶部。让所有路由的 AppBar、SliverAppBar
/// 和 SafeArea 都避开原生窗口按钮，背景仍能延伸到标题栏下方。
class MacosWindowFrame extends StatelessWidget {
  const MacosWindowFrame({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!MacosSystemService.isMacOS) return child;
    final media = MediaQuery.of(context);
    const height = 32.0;
    final top = media.padding.top < height ? height : media.padding.top;
    return MediaQuery(
      data: media.copyWith(
        padding: media.padding.copyWith(top: top),
        viewPadding: media.viewPadding.copyWith(
          top: media.viewPadding.top < top ? top : media.viewPadding.top,
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          child,
          const Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: height,
            child: MacosWindowDragArea(),
          ),
        ],
      ),
    );
  }
}

class MacosWindowDragArea extends StatefulWidget {
  const MacosWindowDragArea({super.key});

  @override
  State<MacosWindowDragArea> createState() => _MacosWindowDragAreaState();
}

class _MacosWindowDragAreaState extends State<MacosWindowDragArea> {
  static const _doubleClickWindow = Duration(milliseconds: 320);
  static const _doubleClickSlop = 12.0;

  DateTime? _lastPrimaryDownAt;
  Offset? _lastPrimaryDownPos;

  void _onPointerDown(PointerDownEvent event) {
    if (event.buttons != kPrimaryMouseButton) return;
    final now = DateTime.now();
    final prevAt = _lastPrimaryDownAt;
    final prevPos = _lastPrimaryDownPos;
    final isDoubleClick =
        prevAt != null &&
        prevPos != null &&
        now.difference(prevAt) <= _doubleClickWindow &&
        (event.position - prevPos).distance <= _doubleClickSlop;
    if (isDoubleClick) {
      _lastPrimaryDownAt = null;
      _lastPrimaryDownPos = null;
      unawaited(MacosSystemService.toggleWindowZoom());
      return;
    }
    _lastPrimaryDownAt = now;
    _lastPrimaryDownPos = event.position;
    // 在左键按下当帧直接触发，满足 AppKit performDrag(with:) 对 .leftMouseDown 事件的契约。
    unawaited(MacosSystemService.startWindowDrag());
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
    );
  }
}
