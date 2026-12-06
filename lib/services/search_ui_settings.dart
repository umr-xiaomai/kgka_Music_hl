import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 搜索页界面偏好（本地持久化）。
///
/// 目前只包含「是否展示热搜」：部分用户希望搜索页保持干净（issue #187），
/// 该开关关闭时搜索页不再请求/展示热搜，默认开启以保持原行为。
class SearchUiSettings {
  SearchUiSettings();

  /// 全局实例（应用与设置页共用，保证开关状态实时同步）。
  static final SearchUiSettings instance = SearchUiSettings();

  static const _showHotSearchKey = 'settings.show_hot_search';

  /// 搜索页是否展示热搜。默认开启。
  final ValueNotifier<bool> showHotSearch = ValueNotifier<bool>(true);

  Future<void>? _loading;
  bool _loaded = false;

  /// 从本地读取偏好（应用启动时调用一次，可重复调用）。
  Future<void> init() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      showHotSearch.value = prefs.getBool(_showHotSearchKey) ?? true;
    } catch (_) {
      // 读取失败保持默认开启。
    } finally {
      _loaded = true;
    }
  }

  Future<void> setShowHotSearch(bool enabled) async {
    if (showHotSearch.value == enabled) return;
    showHotSearch.value = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_showHotSearchKey, enabled);
    } catch (_) {
      // 持久化失败不影响本次会话内的开关状态。
    }
  }
}
