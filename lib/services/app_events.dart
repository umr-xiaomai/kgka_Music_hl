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
  static bool get hasPendingOpenPlayer => _pendingOpenPlayer;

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

  /// 全局快捷键请求打开设置页（如 macOS `Cmd+,`）。
  static final ValueNotifier<int> openSettingsRequest = ValueNotifier<int>(0);

  static void requestOpenSettings() => openSettingsRequest.value++;

  /// 全局 `Esc` 快捷键在无顶层路由可 pop 时通知 AppShell 关闭覆盖层/队列抽屉。
  static final ValueNotifier<int> escapeRequest = ValueNotifier<int>(0);

  static void requestEscape() => escapeRequest.value++;

  /// 播放页是否在最上层（不透明路由之下不算）。
  ///
  /// 播放页始终是深色封面背景，与主题无关；透明窗口顶栏据此切换按钮前景色，
  /// 否则浅色主题下三个按钮盖在播放页上几乎看不见。由 [PlayerRoute] 与
  /// AppShell 的覆盖层路径维护。
  static final ValueNotifier<bool> playerPageOnTop = ValueNotifier<bool>(false);
}
