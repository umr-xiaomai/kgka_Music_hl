import 'package:flutter/material.dart';

/// 全局设计规范 Token：圆角 / 间距 / 阴影。
/// 新代码请优先使用这里定义的常量，避免散落魔法数值。
abstract final class AppRadius {
  static const double xs = 6;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
  static const double xxl = 24;
  static const double pill = 999;
}

abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}

abstract final class AppShadow {
  /// 常规面板阴影：保持克制，避免卡片漂浮感。
  static const List<BoxShadow> card = [
    BoxShadow(color: Color(0x12000000), blurRadius: 18, offset: Offset(0, 6)),
  ];

  /// 悬浮导航、播放器等高层组件的深阴影。
  static const List<BoxShadow> floating = [
    BoxShadow(
      color: Color(0x26000000),
      blurRadius: 36,
      spreadRadius: -8,
      offset: Offset(0, 16),
    ),
    BoxShadow(color: Color(0x0F000000), blurRadius: 12, offset: Offset(0, 3)),
  ];
}

abstract final class AppMotion {
  static const Duration fast = Duration(milliseconds: 160);
  static const Duration normal = Duration(milliseconds: 240);
  static const Curve ease = Cubic(0.2, 0.8, 0.2, 1);
}

abstract final class AppLayout {
  static const double miniPlayerHeight = 68;
  static const double miniPlayerGap = 10;
  static const double detailBottomPadding = 96;
  static const double mobileDockHeight = 64;
  static const double mobileChromeHeight = 152;

  /// 桌面端悬浮侧边 Dock 几何尺寸。
  static const double desktopDockWidth = 80;
  static const double desktopDockMarginLeft = 12;
  static const double desktopDockMarginBottom = 12;
  static const double desktopDockGap = 8;
  static const double desktopDockContentInset =
      desktopDockMarginLeft + desktopDockWidth + desktopDockGap;
  static const double desktopPlayerBarHeight = 84;
}
