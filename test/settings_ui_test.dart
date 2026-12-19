import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/pages/personalization_settings_page.dart';
import 'package:kgka_music_hl/ui/widgets/song_action_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test('ThemeController.load 未设置过车机模式时仍正确恢复 fontScale', () async {
    SharedPreferences.setMockInitialValues({'theme.font_scale': 1.2});
    final tc = ThemeController();
    await tc.load();
    expect(tc.fontScale, 1.2);
  });

  test('ThemeController.extractBackgroundExtension 仅解析文件名后缀', () {
    expect(
      ThemeController.extractBackgroundExtension(
        '/data/user/0/com.kgka.music/cache/image_picker_12345',
      ),
      '.jpg',
    );
    expect(
      ThemeController.extractBackgroundExtension('/Users/a.b/photo.PNG'),
      '.png',
    );
    expect(
      ThemeController.extractBackgroundExtension(r'C:\Users\a.b\wall.webp'),
      '.webp',
    );
  });

  testWidgets('PersonalizationSettingsPage 预览卡片使用实时透明度而非硬编码 15%', (
    tester,
  ) async {
    final tc = ThemeController();
    await tc.setBackgroundImagePath('/tmp/nonexistent_preview.jpg');
    await tc.setBackgroundOpacity(0.45);

    await tester.pumpWidget(
      MaterialApp(home: PersonalizationSettingsPage(themeController: tc)),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('预览效果（透明度 45%）'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('预览效果（透明度 45%）'), findsOneWidget);
    expect(find.text('预览效果（透明度 15%）'), findsNothing);
  });

  testWidgets('showSongActionSheet 仅在宿主仍 mounted 时回调且无悬空定时器', (tester) async {
    ThemeController();
    var tapped = 0;
    const song = Song(id: '1', title: '曲', artist: '人', hash: 'H1');

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () {
                showSongActionSheet(
                  context: context,
                  song: song,
                  actions: [
                    SongSheetAction(
                      icon: Icons.queue_music,
                      title: '测试动作',
                      onTap: () => tapped++,
                    ),
                  ],
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试动作'));
    await tester.pumpAndSettle();
    expect(tapped, 1);
  });
}
