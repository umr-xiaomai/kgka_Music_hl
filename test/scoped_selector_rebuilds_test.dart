import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/download_recovery.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/appearance_settings_page.dart';
import 'package:kgka_music_hl/ui/pages/audio_interruption_settings_page.dart';
import 'package:kgka_music_hl/ui/pages/settings_page.dart';
import 'package:kgka_music_hl/ui/widgets/car_left_player_panel.dart';
import 'package:kgka_music_hl/ui/widgets/desktop_player_bar.dart';
import 'package:kgka_music_hl/ui/widgets/settings_tiles.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/no_disk_store.dart';
import 'support/playback.dart';

class _TestDownloadApi extends MusicApi {
  _TestDownloadApi() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: 'https://example.test/${song.id}', hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async => song;

  @override
  Future<List<LyricLine>> lyrics(Song song) async => const [];
}

class _TestDownloadService extends DownloadService {
  _TestDownloadService(this.dir);
  final Directory dir;

  @override
  Future<Directory> downloadDir() async => dir;

  @override
  Future<Directory> playCacheDir() async => dir;

  @override
  Future<DownloadScan> discover(Set<String> known) async =>
      (songs: const <Song>[], partial: false);

  @override
  Future<String> cacheForPlayback({
    required Song song,
    required AudioQuality quality,
    required String url,
  }) async {
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${dir.path}${Platform.pathSeparator}cache-${song.hash}.mp3');
    return file.path;
  }

  @override
  Future<String> download({
    required Song song,
    required AudioQuality quality,
    required String url,
    required void Function(int received, int total) onProgress,
  }) async {
    final file = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${dir.path}${Platform.pathSeparator}${song.hash}.mp3');
    onProgress(1, 1);
    return file.path;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Bundle 3: DownloadController cached views & revision isolation', () {
    test(
      'downloadEntries and playCacheEntries return identical cached instances until mutated, with isolated domain revisions',
      () async {
        final dir = await Directory.systemTemp.createTemp('dl_cache_view_');
        addTearDown(() => dir.delete(recursive: true));

        final controller = DownloadController(
          _TestDownloadService(dir),
          _TestDownloadApi(),
        );
        addTearDown(controller.dispose);
        await controller.initialize();

        final dl1 = controller.downloadEntries;
        final dl2 = controller.downloadEntries;
        expect(identical(dl1, dl2), isTrue);

        final pc1 = controller.playCacheEntries;
        final pc2 = controller.playCacheEntries;
        expect(identical(pc1, pc2), isTrue);

        var dlRevs = 0;
        var pcRevs = 0;
        controller.downloadsRevisionNotifier.addListener(() => dlRevs++);
        controller.playCacheRevisionNotifier.addListener(() => pcRevs++);

        const songA = Song(
          id: 'a',
          hash: 'HA',
          title: 'Song A',
          artist: 'Artist',
        );
        await controller.cacheForPlayback(
          songA,
          AudioQuality.standard,
          'https://example.test/a.mp3',
        );

        // Play-cache mutation increments playCacheRevisionNotifier ONLY.
        expect(pcRevs, greaterThan(0));
        expect(dlRevs, 0);
        final pc3 = controller.playCacheEntries;
        expect(identical(pc1, pc3), isFalse);
        expect(pc3.length, 1);
        expect(identical(pc3, controller.playCacheEntries), isTrue);

        // Downloads mutation increments downloadsRevisionNotifier ONLY.
        final pcRevBeforeDownload = pcRevs;
        const songB = Song(
          id: 'b',
          hash: 'HB',
          title: 'Song B',
          artist: 'Artist',
        );
        await controller.download(songB, AudioQuality.standard);
        expect(dlRevs, greaterThan(0));
        expect(pcRevs, pcRevBeforeDownload);
        final dl3 = controller.downloadEntries;
        expect(identical(dl1, dl3), isFalse);
        expect(identical(dl3, controller.downloadEntries), isTrue);
      },
    );
  });

  group('Bundle 3: Scoped ListenableSelector UI rebuild isolation', () {
    testWidgets(
      'DesktopPlayerBar does not rebuild track/controls on 50 position ticks',
      (tester) async {
        final api = _TestDownloadApi();
        final rig = PlaybackRig(api);
        addTearDown(rig.dispose);
        final auth = AuthController(api, CacheService(store: NoDiskStore()));
        addTearDown(auth.dispose);
        final theme = ThemeController();
        addTearDown(theme.dispose);

        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DesktopPlayerBar(
                player: rig.player,
                auth: auth,
                onOpenPlayer: () {},
                onToggleQueue: () {},
              ),
            ),
          ),
        );
        await tester.pump();

        final playIconBefore = tester.widget<Icon>(
          find.byIcon(Icons.play_arrow_rounded),
        );

        // Emit 50 rapid position ticks (unrelated to track/playing/mode/volume).
        for (var i = 1; i <= 50; i++) {
          rig.audio.emitPosition(Duration(milliseconds: i * 200));
        }
        await tester.pump();

        final playIconAfter = tester.widget<Icon>(
          find.byIcon(Icons.play_arrow_rounded),
        );
        expect(identical(playIconBefore, playIconAfter), isTrue);
      },
    );

    testWidgets(
      'CarLeftPlayerPanel does not rebuild controls on unrelated player position ticks',
      (tester) async {
        final api = _TestDownloadApi();
        final rig = PlaybackRig(api);
        addTearDown(rig.dispose);
        final auth = AuthController(api, CacheService(store: NoDiskStore()));
        addTearDown(auth.dispose);
        final theme = ThemeController();
        addTearDown(theme.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 700,
                child: CarLeftPlayerPanel(
                  player: rig.player,
                  auth: auth,
                  onOpenPlayer: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final titleBefore = tester.widget<Text>(find.text('暂无播放歌曲'));

        for (var i = 1; i <= 30; i++) {
          rig.audio.emitPosition(Duration(milliseconds: i * 250));
        }
        await tester.pump();

        final titleAfter = tester.widget<Text>(find.text('暂无播放歌曲'));
        expect(identical(titleBefore, titleAfter), isTrue);
      },
    );

    testWidgets(
      'SettingsPage, AppearanceSettingsPage, and AudioInterruptionSettingsPage ignore unrelated player ticks',
      (tester) async {
        final api = _TestDownloadApi();
        final rig = PlaybackRig(api);
        addTearDown(rig.dispose);
        final auth = AuthController(api, CacheService(store: NoDiskStore()));
        addTearDown(auth.dispose);
        final theme = ThemeController();
        addTearDown(theme.dispose);

        // 1. SettingsPage
        await tester.pumpWidget(
          MaterialApp(
            home: SettingsPage(
              api: api,
              auth: auth,
              player: rig.player,
              theme: theme,
            ),
          ),
        );
        await tester.pump();

        final qualityTileBefore = tester.widget<SettingsTile>(
          find.widgetWithText(SettingsTile, '音质'),
        );

        for (var i = 1; i <= 30; i++) {
          rig.audio.emitPosition(Duration(milliseconds: i * 250));
        }
        await tester.pump();

        final qualityTileAfter = tester.widget<SettingsTile>(
          find.widgetWithText(SettingsTile, '音质'),
        );
        expect(identical(qualityTileBefore, qualityTileAfter), isTrue);

        // 2. AppearanceSettingsPage
        await tester.pumpWidget(
          MaterialApp(
            home: AppearanceSettingsPage(theme: theme, player: rig.player),
          ),
        );
        await tester.pump();

        final themeModeTileBefore = tester.widget<SettingsTile>(
          find.widgetWithText(SettingsTile, '外观模式'),
        );

        for (var i = 1; i <= 30; i++) {
          rig.audio.emitPosition(Duration(milliseconds: i * 250));
        }
        await tester.pump();

        final themeModeTileAfter = tester.widget<SettingsTile>(
          find.widgetWithText(SettingsTile, '外观模式'),
        );
        expect(identical(themeModeTileBefore, themeModeTileAfter), isTrue);

        // 3. AudioInterruptionSettingsPage
        await tester.pumpWidget(
          MaterialApp(home: AudioInterruptionSettingsPage(player: rig.player)),
        );
        await tester.pump();

        final switchesBefore = tester
            .widgetList<Switch>(find.byType(Switch))
            .toList();

        for (var i = 1; i <= 30; i++) {
          rig.audio.emitPosition(Duration(milliseconds: i * 250));
        }
        await tester.pump();

        final switchesAfter = tester
            .widgetList<Switch>(find.byType(Switch))
            .toList();
        expect(switchesAfter.length, switchesBefore.length);
        for (var i = 0; i < switchesBefore.length; i++) {
          expect(identical(switchesBefore[i], switchesAfter[i]), isTrue);
        }
      },
    );
  });
}
