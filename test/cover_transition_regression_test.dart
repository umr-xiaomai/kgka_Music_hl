import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cover_service.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/artwork.dart';
import 'package:kgka_music_hl/ui/widgets/baked_cover_image.dart';
import 'package:kgka_music_hl/ui/widgets/crossfade_artwork.dart';
import 'package:shared_preferences/shared_preferences.dart';

Song _song(String id, {String? url, String? audioId}) => Song(
  id: id,
  title: '测试',
  artist: '测试',
  hash: 'ne_$id',
  source: SongSource.netease,
  coverUrl: url,
  albumAudioId: audioId,
);

Widget _host(Song song, {bool reduced = false}) => MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(
      size: const Size(400, 800),
      disableAnimations: reduced,
    ),
    child: Stack(
      children: [
        ArtworkBackground(song: song),
        CrossfadeArtwork(song: song, size: 50),
      ],
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Future<http.Response> Function(http.Request) respond;
  final client = MockClient((request) => respond(request));
  setUpAll(() {
    http.runWithClient(() => CoverService.instance, () => client);
  });
  tearDownAll(client.close);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final theme = ThemeController();
    addTearDown(theme.dispose);
  });

  testWidgets('同曲补齐新地址，迟到的旧封面不能覆盖前景和背景', (tester) async {
    final old = Completer<http.Response>();
    respond = (_) => old.future;
    await ThemeController.instance.setCoverCrossfadeEnabled(false);
    await tester.pumpWidget(_host(_song('late')));
    await tester.pumpWidget(_host(_song('late', url: 'https://x/new.png')));
    old.complete(
      http.Response(
        '{"code":200,"songs":[{"al":{"picUrl":"https://x/old.png"}}]}',
        200,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<Artwork>(find.byType(Artwork)).url,
      'https://x/new.png',
    );
    expect(
      tester.widget<BakedCoverImage>(find.byType(BakedCoverImage)).url,
      'https://x/new.png',
    );
  });

  testWidgets('快速从 A 切到 B 再切回 A，迟到的 B 不能替换当前封面', (tester) async {
    final pending = Completer<http.Response>();
    respond = (_) => pending.future;
    final a = _song('quick-a', url: 'https://x/quick-a.png');
    await tester.pumpWidget(_host(a));
    await tester.pumpWidget(_host(_song('quick-b')));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pumpWidget(_host(a));
    pending.complete(
      http.Response(
        '{"songs":[{"al":{"picUrl":"https://x/quick-b.png"}}]}',
        200,
      ),
    );
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.widget<Artwork>(find.byType(Artwork)).url, a.coverUrl);
    expect(
      tester.widget<BakedCoverImage>(find.byType(BakedCoverImage)).url,
      a.coverUrl,
    );
  });

  testWidgets('同一 ID 更换音源资源后按新 albumAudioId 补取', (tester) async {
    final seen = <String>[];
    respond = (request) async {
      final id = request.url.queryParameters['ids']!;
      seen.add(id);
      return http.Response(
        '{"songs":[{"al":{"picUrl":"https://x/$id.png"}}]}',
        200,
      );
    };
    await ThemeController.instance.setCoverCrossfadeEnabled(false);
    await tester.pumpWidget(_host(_song('same', audioId: 'first')));
    await tester.pump();
    await tester.pumpWidget(_host(_song('same', audioId: 'second')));
    await tester.pump();
    expect(seen, ['first', 'second']);
    expect(
      tester.widget<Artwork>(find.byType(Artwork)).url,
      'https://x/second.png',
    );
    expect(
      tester.widget<BakedCoverImage>(find.byType(BakedCoverImage)).url,
      'https://x/second.png',
    );
  });

  testWidgets('前景和背景共享一次有限重试，失败后停在占位', (tester) async {
    var calls = 0;
    respond = (_) async {
      calls++;
      return http.Response('{}', 503);
    };
    await tester.pumpWidget(_host(_song('offline')));
    await tester.pump();
    for (var i = 0; i < 35; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(calls, 5);
    expect(
      CoverService.instance.isKnownMissingCover(_song('offline')),
      isFalse,
    );
  });

  testWidgets('系统减少动态效果时封面和背景立即切换', (tester) async {
    await tester.pumpWidget(
      _host(_song('A', url: 'https://x/A.png'), reduced: true),
    );
    await tester.pumpWidget(
      _host(_song('B', url: 'https://x/B.png'), reduced: true),
    );
    await tester.pump();
    expect(find.byType(Artwork), findsOneWidget);
    expect(find.byType(BakedCoverImage), findsOneWidget);
  });

  testWidgets('过渡期间关掉动画，下一帧释放前景和背景旧层', (tester) async {
    await tester.pumpWidget(_host(_song('A', url: 'https://x/A.png')));
    await tester.pumpWidget(_host(_song('B', url: 'https://x/B.png')));
    await tester.pump();
    expect(find.byType(Artwork), findsNWidgets(2));
    expect(find.byType(BakedCoverImage), findsNWidgets(2));
    await ThemeController.instance.setCoverCrossfadeEnabled(false);
    await tester.pump();
    expect(find.byType(Artwork), findsOneWidget);
    expect(find.byType(BakedCoverImage), findsOneWidget);
  });

  test('升级读取一次旧特效开关，之后独立保存背景模糊', () async {
    SharedPreferences.setMockInitialValues({
      'theme.liquid_glass_enabled': false,
    });
    final theme = ThemeController.instance;
    await theme.load();
    expect(theme.playerBackgroundBlur, 0);
    await theme.setLiquidGlassEnabled(true);
    await theme.load();
    expect(theme.playerBackgroundBlur, 0);
  });
}
