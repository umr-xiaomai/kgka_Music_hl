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

  test('旧版本持久化的关闭状态会被强制恢复为开启', () async {
    SharedPreferences.setMockInitialValues({
      'settings.show_hot_search': false,
    });
    final settings = SearchUiSettings();
    await settings.init();
    expect(settings.showHotSearch.value, isTrue);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('settings.show_hot_search'), isFalse);
  });
}
