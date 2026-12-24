import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cover_service.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';

class _Auth extends Fake implements AuthController {}

class _Player extends Fake with ChangeNotifier implements PlayerController {
  @override
  Song? currentSong = const Song(
    id: 'test',
    hash: 'test',
    title: 'A',
    artist: 'B',
    source: SongSource.netease,
  );
  @override
  bool isPlaying = false;
  void changePlayback() {
    isPlaying = !isPlaying;
    notifyListeners();
  }

  @override
  bool get isBuffering => false;
  @override
  bool get isPreparing => false;
  @override
  bool get showMiniPlayerFavorite => false;
  @override
  final positionNotifier = ValueNotifier(Duration.zero);
  @override
  Duration get duration => Duration.zero;
}

void main() {
  late Future<http.Response> Function(http.Request) respond;
  final client = MockClient((request) => respond(request));
  setUpAll(() {
    http.runWithClient(() => CoverService.instance, () => client);
  });
  tearDownAll(client.close);

  testWidgets('迷你播放器收到补取的封面后直接更新底色，取色与封面共用缩略图', (tester) async {
    final response = Completer<http.Response>();
    var requests = 0;
    respond = (request) {
      requests++;
      return response.future;
    };

    const url = 'https://example.invalid/art.png';
    final key = await Artwork.provider(
      url,
      100,
      100,
    ).obtainKey(const ImageConfiguration());
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(const Color(0xFFCC4422), BlendMode.src);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(100, 100);
    picture.dispose();
    final cache = PaintingBinding.instance.imageCache;
    cache.putIfAbsent(
      key,
      () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image))),
    );
    addTearDown(() => cache.evict(key));
    final player = _Player();
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(player.dispose);
    addTearDown(player.positionNotifier.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MiniPlayer(player: player, auth: _Auth()),
        ),
      ),
    );
    final tint = find.byWidgetPredicate((widget) {
      if (widget is! DecoratedBox) return false;
      final decoration = widget.decoration;
      return decoration is BoxDecoration &&
          decoration.gradient?.colors.first.withAlpha(255) ==
              const Color(0xFFCC4422);
    });
    expect(tint, findsNothing);
    response.complete(
      http.Response('{"code":200,"songs":[{"al":{"picUrl":"$url"}}]}', 200),
    );
    await tester.pump();
    await tester.pump();
    expect(requests, 1);
    expect(tester.widget<Artwork>(find.byType(Artwork)).url, url);
    await tester.runAsync(() async {
      await image.toByteData();
    });
    await tester.pumpAndSettle();
    expect(tint, findsOneWidget);
  });

  testWidgets('断网补图到达上限后，暂停和播放不应重新触发取色请求', (tester) async {
    var requests = 0;
    respond = (_) async {
      requests++;
      return http.Response('{}', 503);
    };
    final player = _Player()
      ..currentSong = const Song(
        id: 'offline-mini',
        hash: 'offline-mini',
        title: 'A',
        artist: 'B',
        source: SongSource.netease,
      );
    addTearDown(player.dispose);
    addTearDown(player.positionNotifier.dispose);
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MiniPlayer(player: player, auth: _Auth()),
        ),
      ),
    );
    for (var round = 0; round < 3; round++) {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      if (round < 2) {
        player.changePlayback();
        await tester.pump();
      }
    }
    expect(requests, CoverService.maxAttempts);
  });
}
