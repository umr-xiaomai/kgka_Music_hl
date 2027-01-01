import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/personalization_settings_page.dart';
import 'package:kgka_music_hl/ui/pages/settings_page.dart';
import 'package:kgka_music_hl/ui/widgets/song_action_sheets.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/playback.dart';

class _SlowDownloads extends DownloadController {
  _SlowDownloads(super.service, super.api);

  final release = Completer<void>();
  var clearCalls = 0;

  @override
  Future<int> clearAllDownloads({bool includeDiscovered = false}) async {
    clearCalls++;
    await release.future;
    return super.clearAllDownloads(includeDiscovered: includeDiscovered);
  }
}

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

  Future<void> waitForSize(WidgetTester tester, Finder row, String size) async {
    final label = find.descendant(of: row, matching: find.text(size));
    final watch = Stopwatch()..start();
    while (label.evaluate().isEmpty &&
        watch.elapsed < const Duration(seconds: 3)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(label, findsOneWidget);
  }

  testWidgets('设置页按索引统计播放缓存，一键清理后归零并保留目录内其他文件', (tester) async {
    tester.view.physicalSize = const Size(430, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('ka-settings-cache-');
    addTearDown(() => root.deleteSync(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final client = ApiClient();
    addTearDown(client.close);
    final api = MusicApi(client);
    final service = DownloadService();
    addTearDown(service.dispose);
    final downloads = DownloadController(service, api);
    addTearDown(downloads.dispose);
    final dir = (await tester.runAsync(service.playCacheDir))!;
    final other = File('${dir.path}/other.mp3')..writeAsStringSync('keep');
    const quality = AudioQuality.standard;
    final rows = <Map<String, Object>>[];
    for (final id in ['a', 'b']) {
      final song = Song(id: id, title: id, hash: id, artist: '歌手');
      final file = File('${dir.path}/$id.ogg')
        ..writeAsBytesSync([...ascii.encode('OggS'), ...List.filled(1020, 0)]);
      rows.add({
        'cacheKey': service.cacheKeyFor(song, quality),
        'song': song.toCache(),
        'quality': quality.apiValue,
        'filePath': file.path,
        'size': file.lengthSync(),
      });
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ka_music_play_cache_index', jsonEncode(rows));
    final usage = (await tester.runAsync(downloads.refreshPlayCacheUsage))!;
    expect(usage.complete, isTrue);
    expect(usage.totalBytes, 2048);

    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    addTearDown(auth.dispose);
    final rig = PlaybackRig(api);
    addTearDown(rig.dispose);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: SettingsPage(
          api: api,
          auth: auth,
          player: rig.player,
          theme: theme,
          downloads: downloads,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('缓存管理'),
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('缓存管理'));
    await tester.pumpAndSettle();
    final row = find.ancestor(
      of: find.text('播放缓存'),
      matching: find.byType(Row),
    );
    Finder inRow(String label) =>
        find.descendant(of: row, matching: find.text(label));

    await waitForSize(tester, row, '2.0 KB');
    await tester.tap(inRow('清理'));
    await waitForSize(tester, row, '0 B');
    expect(inRow('清理'), findsNothing);
    expect(downloads.playCacheEntries, isEmpty);
    expect(dir.listSync().map((file) => file.path), [other.path]);
    expect(other.readAsStringSync(), 'keep');
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('设置页清理下载先确认，取消不删除且清理期间禁用重复点击', (tester) async {
    tester.view.physicalSize = const Size(430, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('ka-settings-download-');
    addTearDown(() => root.deleteSync(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final client = ApiClient();
    addTearDown(client.close);
    final api = MusicApi(client);
    final service = DownloadService();
    addTearDown(service.dispose);
    final dir = (await tester.runAsync(service.downloadDir))!;
    final song = const Song(
      id: 'managed',
      title: '托管歌曲',
      artist: '歌手',
      hash: 'managed-hash',
    );
    final managed = File('${dir.path}/managed.ogg')
      ..writeAsBytesSync([...ascii.encode('OggS'), ...List.filled(32, 0)]);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([
        {
          'song': song.toCache(),
          'quality': AudioQuality.standard.apiValue,
          'filePath': managed.path,
        },
      ]),
    );
    final downloads = (await tester.runAsync(() async {
      final controller = _SlowDownloads(service, api);
      await controller.initialize();
      return controller;
    }))!;
    addTearDown(downloads.dispose);
    expect(downloads.isDownloaded(song), isTrue);

    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    addTearDown(auth.dispose);
    final rig = PlaybackRig(api);
    addTearDown(rig.dispose);
    final theme = ThemeController();
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: Toast.navigatorKey,
        home: SettingsPage(
          api: api,
          auth: auth,
          player: rig.player,
          theme: theme,
          downloads: downloads,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('缓存管理'),
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('缓存管理'));
    await tester.pumpAndSettle();

    final clearRow = find.ancestor(
      of: find.text('下载文件'),
      matching: find.byType(Row),
    );
    final clearButton = find.descendant(
      of: clearRow,
      matching: find.text('清理'),
    );
    await waitForSize(tester, clearRow, '${managed.lengthSync()} B');
    expect(clearButton, findsOneWidget);
    await tester.tap(clearButton);
    await tester.pumpAndSettle();
    expect(find.textContaining('全部应用托管的下载音频及同名 .lrc 歌词'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(managed.existsSync(), isTrue);

    await tester.tap(clearButton);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清理'));
    await tester.pump();
    expect(
      find.descendant(of: clearRow, matching: find.text('清理')),
      findsNothing,
    );
    expect(downloads.clearCalls, 1);
    downloads.release.complete();
    await waitForSize(tester, clearRow, '0 B');
    expect(managed.existsSync(), isFalse);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('showSongActionSheet 仅在宿主仍 mounted 时回调且无悬空定时器', (tester) async {
    ThemeController();
    late BuildContext host;
    var tapped = 0;
    const song = Song(id: '1', title: '曲', artist: '人', hash: 'H1');

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () {
                host = context;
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

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    // 保留 Navigator 和已打开的弹层，只卸载发起操作的页面。
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    expect(host.mounted, isFalse);
    expect(find.text('测试动作'), findsOneWidget);
    await tester.tap(find.text('测试动作'));
    await tester.pumpAndSettle();
    expect(find.text('测试动作'), findsNothing);
    expect(tapped, 1);
    expect(tester.takeException(), isNull);
  });
}
