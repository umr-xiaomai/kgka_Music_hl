import 'package:flutter/foundation.dart';

/// 全局 UI 事件（小部件/深链等外部入口 → 应用内导航）。
class AppEvents {
  AppEvents._();

  /// 请求打开播放页。AppShell 监听并在内层 Navigator 中展示 PlayerPage。
  static final ValueNotifier<int> openPlayerRequest = ValueNotifier<int>(0);

  static void requestOpenPlayer() {
    openPlayerRequest.value++;
  }
}
