import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/search_ui_settings.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/idle_player.dart';

class _Auth extends Fake implements AuthController {}

class _HotSearchApi extends Fake implements MusicApi {
  @override
  Future<List<SearchHotCategory>> searchHotKeywords() async => [
    for (final name in ['热歌榜', '新歌榜'])
      SearchHotCategory(
        name: name,
        keywords: [SearchHotKeyword(keyword: '$name第一名')],
      ),
  ];
}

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
    SharedPreferences.setMockInitialValues({'settings.show_hot_search': false});
    final settings = SearchUiSettings();
    await settings.init();
    expect(settings.showHotSearch.value, isTrue);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('settings.show_hot_search'), isFalse);
  });

  testWidgets('热搜左右拖过半页即切换选中标签，松手后不闪回，点击仍可切页', (tester) async {
    final theme = ThemeController();
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(
          api: _HotSearchApi(),
          auth: _Auth(),
          player: IdlePlayer(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    String? selectedTab() {
      final chips = tester.widgetList<ChoiceChip>(find.byType(ChoiceChip));
      return (chips.singleWhere((chip) => chip.selected).label as Text).data;
    }

    final pages = find.byType(PageView);
    final controller = tester.widget<PageView>(pages).controller!;
    final rect = tester.getRect(pages);
    expect(selectedTab(), '热歌榜');
    for (final (target, label) in [(1, '新歌榜'), (0, '热歌榜')]) {
      final delta = Offset(rect.width * (target == 1 ? -.65 : .65), 0);
      final drag = await tester.startGesture(rect.center - delta / 2);
      await drag.moveBy(delta * .1);
      await drag.moveBy(delta);
      await tester.pump();
      expect((controller.page! - target).abs(), inExclusiveRange(0, .5));
      expect(selectedTab(), label);
      await drag.up();
      await tester.pump();
      expect(selectedTab(), label);
      await tester.pumpAndSettle();
      expect(controller.page, target);
      expect(selectedTab(), label);
    }

    await tester.tap(find.text('新歌榜'));
    await tester.pumpAndSettle();
    expect(selectedTab(), '新歌榜');
    expect(find.text('新歌榜第一名'), findsOneWidget);
  });
}
