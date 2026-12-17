import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 搜索页界面偏好。
///
/// 「搜索页显示热搜」已固定开启（不再提供设置开关），保留该 Notifier
/// 以便搜索页按原有监听方式响应状态。
class SearchUiSettings {
  SearchUiSettings();

  /// 全局实例（应用与搜索页共用）。
  static final SearchUiSettings instance = SearchUiSettings();

  /// 搜索页是否展示热搜：固定开启。
  final ValueNotifier<bool> showHotSearch = ValueNotifier<bool>(true);

  Future<void>? _loading;
  bool _loaded = false;

  /// 应用启动时调用一次，可重复调用。
  Future<void> init() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      // 旧版本可能持久化过关闭状态，这里统一强制恢复为开启。
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey('settings.show_hot_search')) {
        await prefs.remove('settings.show_hot_search');
      }
    } catch (_) {
      // 清理失败不影响默认开启状态。
    } finally {
      showHotSearch.value = true;
      _loaded = true;
    }
  }
}
