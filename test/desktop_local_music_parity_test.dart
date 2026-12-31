import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/folder_reveal_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/local_songs_page.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/silent_audio_player.dart';

class _DesktopLibrary extends LocalMusicController {
  _DesktopLibrary(List<Song> songs)
    : super(
        desktopScannerOverride: (_, _) async =>
            DesktopLocalScanResult(songs: songs),
      );

  @override
  bool get isDesktopMode => true;

  @override
  bool get usesMediaStore => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    FolderRevealService.debugPlatformOverride = null;
    FolderRevealService.debugProcessRunnerOverride = null;
    FolderRevealService.debugMacosRevealOverride = null;
    FolderRevealService.debugAndroidOpenOverride = null;
  });

  group('FolderRevealService 跨平台打开所在文件夹', () {
    test('Windows 使用 explorer /select, <file> 并展示「打开所在文件夹」', () async {
      FolderRevealService.debugPlatformOverride = TargetPlatform.windows;
      final calls = <(String, List<String>)>[];
      FolderRevealService.debugProcessRunnerOverride = (exe, args) async {
        calls.add((exe, args));
      };

      expect(FolderRevealService.revealLabel, '打开所在文件夹');
      await FolderRevealService.revealFileInFolder(r'C:\Music\song.mp3');
      expect(calls, hasLength(1));
      expect(calls.single.$1, 'explorer');
      expect(calls.single.$2, ['/select,', r'C:\Music\song.mp3']);
    });

    test('Windows 保留空格并统一混合路径分隔符', () async {
      FolderRevealService.debugPlatformOverride = TargetPlatform.windows;
      FolderRevealService.debugProcessRunnerOverride = expectAsync2((
        String exe,
        List<String> args,
      ) async {
        expect(exe, 'explorer');
        expect(args, ['/select,', r'C:\我的 音乐\song.mp3']);
      });
      await FolderRevealService.revealFileInFolder(r'C:/我的 音乐\song.mp3');
    });

    testWidgets('文件管理器启动失败时显示提示', (tester) async {
      await tester.pumpWidget(
        MaterialApp(navigatorKey: Toast.navigatorKey, home: const Scaffold()),
      );
      FolderRevealService.debugPlatformOverride = TargetPlatform.windows;
      FolderRevealService.debugProcessRunnerOverride = (exe, args) async {
        throw ProcessException(exe, args);
      };

      await FolderRevealService.revealFileInFolder('C:/Music/song.mp3');
      await tester.pumpAndSettle();
      expect(find.text('无法打开文件管理器'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    test('Linux 使用 xdg-open <parentDir> 并展示「打开所在文件夹」', () async {
      FolderRevealService.debugPlatformOverride = TargetPlatform.linux;
      final calls = <(String, List<String>)>[];
      FolderRevealService.debugProcessRunnerOverride = (exe, args) async {
        calls.add((exe, args));
      };

      expect(FolderRevealService.revealLabel, '打开所在文件夹');
      const filePath = '/home/user/Music/song.flac';
      await FolderRevealService.revealFileInFolder(filePath);
      expect(calls, hasLength(1));
      expect(calls.single.$1, 'xdg-open');
      expect(calls.single.$2, [File(filePath).parent.path]);
    });

    test('macOS 展示「在访达中显示」，原生失败时回退 open -R', () async {
      FolderRevealService.debugPlatformOverride = TargetPlatform.macOS;
      final calls = <(String, List<String>)>[];
      final nativeCalls = <String>[];
      FolderRevealService.debugMacosRevealOverride = (path) async {
        nativeCalls.add(path);
        return false;
      };
      FolderRevealService.debugProcessRunnerOverride = (exe, args) async {
        calls.add((exe, args));
      };

      expect(FolderRevealService.revealLabel, '在访达中显示');
      const filePath = '/Users/user/Music/song.mp3';
      await FolderRevealService.revealFileInFolder(filePath);
      expect(nativeCalls, [filePath]);
      expect(calls, hasLength(1));
      expect(calls.single.$1, 'open');
      expect(calls.single.$2, ['-R', filePath]);
    });
  });

  testWidgets('LocalSongsPage 在 Windows / Linux 桌面右键菜单展示「打开所在文件夹」并调用定位助手', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'settings.local_music_custom_folders': <String>['/home/user/Music'],
    });
    FolderRevealService.debugPlatformOverride = TargetPlatform.linux;
    final calls = <(String, List<String>)>[];
    FolderRevealService.debugProcessRunnerOverride = (exe, args) async {
      calls.add((exe, args));
    };

    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = ThemeController();
    addTearDown(theme.dispose);
    final api = MusicApi(ApiClient());
    final auth = AuthController(api, CacheService(store: NoDiskStore()));
    addTearDown(auth.dispose);
    final player = PlayerController(
      api,
      MusicAudioHandler(player: SilentAudioPlayer()),
    );
    addTearDown(player.dispose);

    const track = Song(
      id: '/home/user/Music/track.mp3',
      hash: '/home/user/Music/track.mp3',
      title: '桌面测试曲目',
      artist: '测试歌手',
      source: SongSource.local,
    );
    final local = _DesktopLibrary(const [track]);
    addTearDown(local.dispose);
    await local.initialized;

    await tester.pumpWidget(
      MaterialApp(
        home: LocalSongsPage(player: player, localMusic: local, auth: auth),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.text('桌面测试曲目'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();

    expect(find.text('打开所在文件夹'), findsOneWidget);
    await tester.tap(find.text('打开所在文件夹'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.$1, 'xdg-open');
    expect(calls.single.$2, ['/home/user/Music']);
  });
}
