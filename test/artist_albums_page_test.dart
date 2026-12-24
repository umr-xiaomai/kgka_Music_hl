import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/ui/pages/artist_albums_page.dart';
import 'package:kgka_music_hl/ui/pages/artist_detail_page.dart';

/// 记录请求页码的假接口：第 1 页 30 张（满页 → 还有更多），第 2 页 5 张。
class _Api extends Fake implements MusicApi {
  _Api({this.firstPageSize = 30, this.moreAfterFirstPage = false});

  final int firstPageSize;
  final bool moreAfterFirstPage;
  final requestedPages = <int>[];

  @override
  Future<ArtistDetail> artistDetail(String id) async =>
      ArtistDetail(id: id, name: '测试歌手');

  @override
  Future<List<Song>> artistAudios(
    String id, {
    int page = 1,
    int pageSize = 30,
    String sort = 'hot',
  }) async => const [];

  @override
  Future<SongPage> artistAudiosPage(
    String id, {
    int page = 1,
    int pageSize = 30,
    String sort = 'hot',
  }) async => const SongPage(songs: [], rawItemCount: 0);

  @override
  Future<ArtistAlbumPage> artistAlbumsPage(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) async {
    requestedPages.add(page);
    if (page == 1) {
      return ArtistAlbumPage(
        albums: List.generate(
          firstPageSize,
          (i) => ArtistAlbum(
            id: 'a$i',
            name: '专辑A$i',
            publishDate: '2020-01-01',
          ),
        ),
        hasMore: moreAfterFirstPage || firstPageSize >= pageSize,
      );
    }
    if (page == 2) {
      return ArtistAlbumPage(
        albums: List.generate(
          5,
          (i) => ArtistAlbum(id: 'b$i', name: '专辑B$i'),
        ),
        hasMore: false,
      );
    }
    return const ArtistAlbumPage();
  }
}

/// 第 1 页立即返回、第 2 页可挂起的假接口：用于下拉刷新与分页竞态。
class _RaceApi extends Fake implements MusicApi {
  final requestedPages = <int>[];
  final page2Requests = <Completer<ArtistAlbumPage>>[];
  var page1Generation = 0;
  var failFirstPage = false;
  var page1HasMore = true;

  @override
  Future<ArtistAlbumPage> artistAlbumsPage(
    String id, {
    int page = 1,
    int pageSize = 30,
  }) {
    requestedPages.add(page);
    if (page == 1) {
      if (failFirstPage) return Future.error(StateError('刷新失败'));
      page1Generation++;
      return Future.value(
        ArtistAlbumPage(
          albums: List.generate(
            30,
            (i) => ArtistAlbum(
              id: 'p$page1Generation-$i',
              name: '第$page1Generation次第1页-$i',
            ),
          ),
          hasMore: page1HasMore,
        ),
      );
    }
    if (page == 2) {
      final completer = Completer<ArtistAlbumPage>();
      page2Requests.add(completer);
      return completer.future;
    }
    return Future.value(const ArtistAlbumPage());
  }
}

class _Auth extends Fake implements AuthController {}

class _Player extends ChangeNotifier implements PlayerController {
  @override
  final ValueNotifier<PlaybackTrackState> playbackTrackNotifier = ValueNotifier(
    (key: null, isPlaying: false),
  );

  @override
  bool get isPlaying => false;

  @override
  Song? get currentSong => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _page(MusicApi api, {List<ArtistAlbum> initialAlbums = const []}) {
  return MaterialApp(
    home: ArtistAlbumsPage(
      api: api,
      auth: _Auth(),
      player: _Player(),
      artistId: '3520',
      artistName: '测试歌手',
      initialAlbums: initialAlbums,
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
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 2], reason: '滚动到底应加载第 2 页');

    // 第 2 页不满页 → 不再请求第 3 页。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 2]);
  });

  testWidgets('首屏复用歌手页已加载的专辑，不重复请求第 1 页', (tester) async {
    final api = _Api();
    await tester.pumpWidget(
      _page(api, initialAlbums: const [
        ArtistAlbum(id: 'pre1', name: '预加载专辑'),
      ]),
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

  testWidgets('预览和首个专辑页为空时仍可进入并加载下一页', (tester) async {
    ThemeController();
    final api = _Api(firstPageSize: 0, moreAfterFirstPage: true);
    await tester.pumpWidget(
      MaterialApp(
        home: ArtistDetailPage(
          api: api,
          auth: _Auth(),
          player: _Player(),
          artist: const ArtistRef(id: '3520', name: '测试歌手'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看全部'));
    await tester.pumpAndSettle();

    expect(find.text('暂无专辑'), findsNothing);
    await tester.tap(find.text('加载更多专辑'));
    await tester.pumpAndSettle();

    expect(api.requestedPages, [1, 1, 2]);
    expect(find.text('专辑B0'), findsOneWidget);
  });

  testWidgets('大屏大字体下仍可点按钮加载下一页', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1600, 1200);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final api = _Api(firstPageSize: 1, moreAfterFirstPage: true);
    await tester.pumpWidget(_page(api));
    await tester.pumpAndSettle();

    expect(find.text('2020-01-01'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('加载更多专辑'));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 2]);
    expect(find.text('专辑B0'), findsOneWidget);
  });

  testWidgets('刷新失败保留现有专辑，重试请求第 1 页', (tester) async {
    final api = _RaceApi();
    await tester.pumpWidget(_page(api));
    await tester.pumpAndSettle();

    api.failFirstPage = true;
    await tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pumpAndSettle();
    expect(find.text('第1次第1页-0'), findsOneWidget);
    expect(api.requestedPages, [1, 1]);

    api.failFirstPage = false;
    api.page1HasMore = false;
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 1, 1]);
    position.jumpTo(0);
    await tester.pumpAndSettle();
    expect(find.text('第2次第1页-0'), findsOneWidget);
  });

  testWidgets('下拉刷新会作废在途旧分页，旧响应不得回写列表或推进页码',
      (tester) async {
    final api = _RaceApi();
    await tester.pumpWidget(_page(api));
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1]);

    // 滚到底：第 2 页请求挂起（模拟慢请求）。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pump();
    expect(api.requestedPages, [1, 2]);
    expect(api.page2Requests, hasLength(1));

    // 回到顶部（真实的下拉刷新发生在顶部）。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 6000));
    await tester.pump();

    // 分页仍在途中时下拉刷新：必须重新请求第 1 页，而不是被 _isLoading 挡住。
    final refresh = tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh();
    await tester.pump();
    await refresh;
    await tester.pumpAndSettle();
    expect(api.requestedPages, [1, 2, 1], reason: '刷新必须发出新的第 1 页请求');
    expect(find.text('第2次第1页-0'), findsOneWidget);

    // 旧的第 2 页响应此刻才返回：代次已失效，不得写进新列表。
    api.page2Requests.single.complete(
      const ArtistAlbumPage(
        albums: [ArtistAlbum(id: 'stale', name: '旧分页脏数据')],
        hasMore: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('旧分页脏数据'), findsNothing);

    // 页码未被旧响应推进：再次滚到底仍应请求第 2 页。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -6000));
    await tester.pump();
    expect(
      api.requestedPages,
      [1, 2, 1, 2],
      reason: '旧响应不得把页码从 1 推进到 2',
    );
    api.page2Requests.last.complete(
      const ArtistAlbumPage(
        albums: [ArtistAlbum(id: 'b0', name: '第2页')],
        hasMore: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第2页'), findsOneWidget);
  });
}
