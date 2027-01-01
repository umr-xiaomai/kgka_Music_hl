import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:kgka_music_hl/ui/widgets/baked_cover_image.dart';
import 'package:kgka_music_hl/ui/widgets/crossfade_artwork.dart';
import 'package:kgka_music_hl/ui/widgets/desktop_player_bar.dart';
import 'package:kgka_music_hl/ui/widgets/song_artwork.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/json_response.dart';
import 'support/no_disk_store.dart';
import 'support/playback.dart';

/// 控制不同尺寸图片首帧何时到达，保留实际 ImageCache、组件和解码结果的切换。
Future<Completer<ImageInfo>> _pending(String url, int size) async {
  final key = await Artwork.provider(
    url,
    size,
    size,
  ).obtainKey(ImageConfiguration.empty);
  final frame = Completer<ImageInfo>();
  final cache = PaintingBinding.instance.imageCache;
  cache.putIfAbsent(key, () => OneFrameImageStreamCompleter(frame.future));
  addTearDown(() => cache.evict(key));
  return frame;
}

ui.Image _color(Color color) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(color, BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(32, 32);
  picture.dispose();
  addTearDown(image.dispose);
  return image;
}

Future<(PlaybackRig, AuthController, ThemeController)> _setup(
  WidgetTester tester,
) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(1059, 708);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final theme = ThemeController();
  addTearDown(theme.dispose);
  final client = ApiClient(
    client: MockClient(
      (request) async => jsonResponse({
        if (request.url.path == '/song/url')
          'url': ['https://audio.invalid/fixture.flac'],
      }),
    ),
  );
  addTearDown(client.close);
  final api = MusicApi(client);
  final auth = AuthController(api, CacheService(store: NoDiskStore()));
  addTearDown(auth.dispose);
  final rig = PlaybackRig(api);
  await rig.player.settingsRestored;
  return (rig, auth, theme);
}

Song _song(String id, {String? coverUrl}) => Song(
  id: id,
  hash: id,
  title: '曲目$id',
  artist: '歌手',
  coverUrl: coverUrl ?? 'https://covers.invalid/$id.png',
);

final _raw = find.descendant(
  of: find.byWidgetPredicate((w) => w is SongArtwork || w is CrossfadeArtwork),
  matching: find.byType(RawImage),
);

void _expectCover(WidgetTester tester, ui.Image? expected, String stage) {
  final visible = tester
      .widgetList<RawImage>(_raw)
      .map((w) => w.image)
      .whereType<ui.Image>();
  if (expected == null) {
    expect(visible, isEmpty, reason: stage);
  } else {
    expect(visible, hasLength(1), reason: stage);
    expect(visible.single.isCloneOf(expected), isTrue, reason: stage);
  }
}

void main() {
  testWidgets('点播网易云封面只预热播放页大图和当前背景的缓存键', (tester) async {
    final (rig, _, theme) = await _setup(tester);
    try {
      final song = _song(
        'prewarm',
        coverUrl: 'http://p1.music.126.net/prewarm.jpg?param=120y120',
      );
      final cache = PaintingBinding.instance.imageCache;
      for (final preview in [360, 720]) {
        if (preview == 720) await theme.setPlayerBackgroundBlur(0);
        final keys = {
          for (final size in [1024, preview])
            size: await Artwork.provider(
              song.coverUrl!,
              size,
              size,
            ).obtainKey(ImageConfiguration.empty),
        };
        final playback = rig.player.playSong(song);
        // 测试绑定拒绝图片请求前，检查点播已登记的实际 ImageCache 键。
        final pending = cache.pendingImageCount;
        final hits = [
          for (final entry in keys.entries)
            if (cache.containsKey(entry.value)) entry.key,
        ];
        await advancePlayback(tester, playback);
        expect(hits, [1024, preview]);
        expect(pending, 2, reason: '不应再额外加载 480 旧键或另一档背景');
      }
    } finally {
      await rig.dispose();
    }
  });

  for (final crossfade in [false, true]) {
    testWidgets('切歌过渡 $crossfade 时大图迟到先显示新歌的背景原图，连续切歌不回显旧封面', (tester) async {
      final (rig, auth, theme) = await _setup(tester);
      try {
        await theme.setCoverCrossfadeEnabled(crossfade);
        Future<void> finishTransition() async {
          if (!crossfade) return;
          // 过渡按帧推进，单帧最多推进 33 毫秒。
          for (var i = 0; i < 12; i++) {
            await tester.pump(const Duration(milliseconds: 32));
          }
        }

        final songs = [_song('A'), _song('B'), _song('C')];
        final previews = [
          for (final c in [Colors.white, Colors.red, Colors.blue]) _color(c),
        ];
        final large = <Completer<ImageInfo>>[];
        for (final (index, song) in songs.indexed) {
          final preview = await _pending(song.coverUrl!, 360);
          preview.complete(ImageInfo(image: previews[index].clone()));
          large.add(await _pending(song.coverUrl!, 1024));
        }
        final coverA = _color(Colors.grey);
        large.first.complete(ImageInfo(image: coverA.clone()));
        Future<void> next(int index) async {
          await tester.tap(find.byTooltip('下一首'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text(songs[index].title), findsOneWidget);
          if (crossfade) {
            expect(find.byType(BakedCoverImage), findsNWidgets(2));
            await finishTransition();
          }
          expect(find.byType(BakedCoverImage), findsOneWidget);
          expect(
            tester.widget<BakedCoverImage>(find.byType(BakedCoverImage)).url,
            songs[index].coverUrl,
          );
        }

        await advancePlayback(
          tester,
          rig.player.playSong(songs.first, queue: songs),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: PlayerPage(player: rig.player, auth: auth),
          ),
        );
        await tester.pump();
        _expectCover(tester, coverA, 'A 大图');
        await next(1);
        _expectCover(tester, previews[1], '切到 B 时不能继续显示 A');
        await next(2);
        large[1].complete(ImageInfo(image: _color(Colors.pink).clone()));
        await tester.idle();
        await tester.pump();
        _expectCover(tester, previews[2], 'B 的大图不能覆盖 C');
        final coverC = _color(Colors.indigo);
        large[2].complete(ImageInfo(image: coverC.clone()));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        _expectCover(tester, coverC, '当前曲目的大图到达就替换预览');

        // 歌曲标识未变，后来取得新的封面地址。两种尺寸均未到达时不沿用原图。
        await theme.setPlayerBackgroundBlur(0);
        await tester.pump();
        expect(
          tester
              .widget<BakedCoverImage>(find.byType(BakedCoverImage))
              .decodeWidth,
          720,
        );
        expect(
          tester
              .widget<Artwork>(
                find.descendant(
                  of: find.byType(CrossfadeArtwork),
                  matching: find.byType(Artwork),
                ),
              )
              .previewPixels,
          720,
        );
        const updated = Song(
          id: 'C',
          hash: 'C',
          title: '曲目C',
          artist: '歌手',
          coverUrl: 'https://p1.music.126.net/new-cover.jpg',
        );
        final preview = await _pending(updated.coverUrl!, 720);
        final full = await _pending(updated.coverUrl!, 1024);
        rig.player.currentSong = updated;
        rig.player.notifyListeners();
        await tester.pump();
        await finishTransition();
        _expectCover(tester, null, '新封面未到时不保留旧图');
        expect(
          find.descendant(
            of: find.byType(CrossfadeArtwork),
            matching: find.byIcon(Icons.music_note_rounded),
          ),
          findsOneWidget,
        );
        final corrected = _color(Colors.green);
        preview.complete(ImageInfo(image: corrected.clone()));
        await tester.idle();
        await tester.pump();
        _expectCover(tester, corrected, '异步到达的预览立即生效');
        full.completeError(StateError('模拟大图加载失败'));
        await tester.idle();
        await tester.pump();
        _expectCover(tester, corrected, '大图加载失败仍保留新预览');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await rig.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('桌面播放栏切歌后等新缩略图时不保留旧图', (tester) async {
    final (rig, auth, _) = await _setup(tester);
    try {
      final a = _song('bar-a');
      final b = _song('bar-b');
      final first = _color(Colors.orange);
      final second = _color(Colors.teal);
      final current = await _pending(a.coverUrl!, 100);
      current.complete(ImageInfo(image: first.clone()));
      final next = await _pending(b.coverUrl!, 100);
      await advancePlayback(tester, rig.player.playSong(a, queue: [a, b]));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: DesktopPlayerBar(
              player: rig.player,
              auth: auth,
              onOpenPlayer: () {},
              onToggleQueue: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      _expectCover(tester, first, '初始缩略图');
      await tester.tap(find.byTooltip('下一首'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(b.title), findsOneWidget);
      _expectCover(tester, null, '新歌等待缩略图');
      next.complete(ImageInfo(image: second.clone()));
      await tester.idle();
      await tester.pump();
      _expectCover(tester, second, '新歌缩略图到达');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await rig.dispose();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
