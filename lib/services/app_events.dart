import 'package:flutter/foundation.dart';

/// 全局 UI 事件（小部件/深链等外部入口 → 应用内导航）。
class AppEvents {
  AppEvents._();

  /// 冷启动时等 AppShell 的导航器可用后消费。空字符串打开空白搜索页。
  static final pendingSearch = ValueNotifier<String?>(null);

  static void requestSearch(String keyword) => pendingSearch.value = keyword;

  /// 请求打开播放页。AppShell 监听并在内层 Navigator 中展示 PlayerPage。
  static final ValueNotifier<int> openPlayerRequest = ValueNotifier<int>(0);

  /// 冷启动竞态：深链可能在 AppShell 挂载前到达，先记账，挂载后消费。
  static bool _pendingOpenPlayer = false;

  static void requestOpenPlayer() {
    _pendingOpenPlayer = true;
    openPlayerRequest.value++;
  }

  /// AppShell 挂载时调用：有挂起请求则消费并返回 true。
  static bool consumePendingOpenPlayer() {
    final pending = _pendingOpenPlayer;
    _pendingOpenPlayer = false;
    return pending;
  }
}
