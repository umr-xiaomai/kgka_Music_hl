import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/artist_albums_page.dart';

/// 记录请求页码的假接口：第 1 页 30 张（满页 → 还有更多），第 2 页 5 张。
class _Api extends Fake implements MusicApi {
  _Api({this.firstPageSize = 30, this.secondPageSize = 5});

  final int firstPageSize;
  final int secondPageSize;
  final requestedPages = <int>[];

  @override
  Future<List<ArtistAlbum>> artistAlbums(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    requestedPages.add(page);
    if (page == 1) {
      return List.generate(
        firstPageSize,
        (i) => ArtistAlbum(id: 'a$i', name: '专辑A$i'),
      );
    }
    if (page == 2) {
      return List.generate(
        secondPageSize,
        (i) => ArtistAlbum(id: 'b$i', name: '专辑B$i'),
      );
    }
    return const [];
  }
}

class _Auth extends Fake implements AuthController {}

class _Player extends ChangeNotifier implements PlayerController {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _page(MusicApi api) {
  return MaterialApp(
    home: ArtistAlbumsPage(
      api: api,
      auth: _Auth(),
      player: _Player(),
      artistId: '3520',
      artistName: '测试歌手',
    ),
  );
}

void main() {
  testWidgets('首屏只请求第 1 页，滚动到底加载第 2 页后停止（issue #188）',
      (tester) async {
    final api = _Api();
    await tester.pumpWidget(_page(api));
    await tester.pumpAndSettle();

    expect(api.requestedPages, [1], reason: '首屏只应请求第 1 页');
    expect(find.text('测试歌手 的专辑'), findsOneWidget);
    expect(find.text('专辑A0'), findsOneWidget);

    // 滚到底触发下一页加载。
    await tester.drag(find.byType(GridView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 2], reason: '滚动到底应加载第 2 页');

    // 第 2 页不满页 → 不再请求第 3 页。
    await tester.drag(find.byType(GridView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 2]);
  });

  testWidgets('首屏复用歌手页已加载的专辑，不重复请求第 1 页', (tester) async {
    final api = _Api();
    await tester.pumpWidget(
      MaterialApp(
        home: ArtistAlbumsPage(
          api: api,
          auth: _Auth(),
          player: _Player(),
          artistId: '3520',
          artistName: '测试歌手',
          initialAlbums: const [
            ArtistAlbum(id: 'pre1', name: '预加载专辑'),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('预加载专辑'), findsOneWidget);
    expect(api.requestedPages, [1]);
  });

  testWidgets('空专辑时展示占位文案', (tester) async {
    final api = _Api(firstPageSize: 0);
    await tester.pumpWidget(_page(api));
    await tester.pumpAndSettle();

    expect(find.text('暂无专辑'), findsOneWidget);
    expect(api.requestedPages, [1]);
  });
}
