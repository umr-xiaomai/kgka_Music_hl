import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/search_ui_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('默认展示热搜', () async {
    final settings = SearchUiSettings();
    await settings.init();
    expect(settings.showHotSearch.value, isTrue);
  });

  test('关闭开关会持久化，重启后仍为关闭（issue #187）', () async {
    final settings = SearchUiSettings();
    await settings.init();
    await settings.setShowHotSearch(false);
    expect(settings.showHotSearch.value, isFalse);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('settings.show_hot_search'), isFalse);

    // 模拟重启：新实例从本地读到关闭状态。
    final rebooted = SearchUiSettings();
    await rebooted.init();
    expect(rebooted.showHotSearch.value, isFalse);
  });

  test('读取已保存的关闭状态', () async {
    SharedPreferences.setMockInitialValues({
      'settings.show_hot_search': false,
    });
    final settings = SearchUiSettings();
    await settings.init();
    expect(settings.showHotSearch.value, isFalse);
  });

  test('开关状态变化会通知监听者（搜索页实时刷新）', () async {
    final settings = SearchUiSettings();
    await settings.init();
    var notified = 0;
    void listener() => notified++;
    settings.showHotSearch.addListener(listener);
    addTearDown(() => settings.showHotSearch.removeListener(listener));

    await settings.setShowHotSearch(false);
    await settings.setShowHotSearch(true);

    expect(notified, 2);
  });
}
