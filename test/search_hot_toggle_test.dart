import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/services/search_ui_settings.dart';
import 'package:kgka_music_hl/ui/pages/search_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Api extends Fake implements MusicApi {
  _Api({this.hotResponse});

  final Future<List<SearchHotCategory>>? hotResponse;
  var hotRequests = 0;

  @override
  Future<List<SearchHotCategory>> searchHotKeywords() async {
    hotRequests++;
    final response = hotResponse;
    if (response != null) return response;
    return const [
      SearchHotCategory(name: '热歌', keywords: []),
    ];
  }
}

class _Auth extends ChangeNotifier implements AuthController {
  @override
  bool isLiked(Song song) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Player extends ChangeNotifier implements PlayerController {
  @override
  bool get isPlaying => false;
  @override
  Song? get currentSong => null;
  @override
  final ValueNotifier<Duration> positionNotifier =
      ValueNotifier<Duration>(Duration.zero);
  @override
  Duration get duration => Duration.zero;
  @override
  Future<void> togglePlay({PlayOrigin origin = PlayOrigin.systemMedia}) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('热搜开关关闭时启动，重新打开会重新拉取而不是卡在骨架屏',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    SearchUiSettings.instance.showHotSearch.value = false;
    // SearchPage 读取全局主题（车机模式）判断布局，需要先建实例。
    ThemeController();
    addTearDown(() => SearchUiSettings.instance.showHotSearch.value = true);

    final api = _Api();
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(api: api, auth: _Auth(), player: _Player()),
      ),
    );
    await tester.pumpAndSettle();

    expect(api.hotRequests, 0, reason: '关闭状态启动不应请求热搜');
    expect(find.text('热搜'), findsNothing);

    // 设置页重新打开：必须立即拉取，并且骨架屏退场。
    await SearchUiSettings.instance.setShowHotSearch(true);
    await tester.pumpAndSettle();

    expect(api.hotRequests, 1, reason: '重新打开必须发起热搜请求');
    expect(find.text('热搜'), findsOneWidget, reason: '不应一直停在加载骨架');

    // 已有数据后再次关闭/打开不重复请求。
    await SearchUiSettings.instance.setShowHotSearch(false);
    await tester.pumpAndSettle();
    await SearchUiSettings.instance.setShowHotSearch(true);
    await tester.pumpAndSettle();
    expect(api.hotRequests, 1);
  });

  testWidgets('热搜请求未完成时关闭再打开，继续等待原请求', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = SearchUiSettings.instance;
    settings.showHotSearch.value = true;
    ThemeController();
    addTearDown(() => settings.showHotSearch.value = true);

    final response = Completer<List<SearchHotCategory>>();
    final api = _Api(hotResponse: response.future);
    await tester.pumpWidget(
      MaterialApp(
        home: SearchPage(api: api, auth: _Auth(), player: _Player()),
      ),
    );
    expect(api.hotRequests, 1);

    await settings.setShowHotSearch(false);
    await tester.pump();
    expect(find.text('热搜'), findsNothing);

    await settings.setShowHotSearch(true);
    await tester.pump();
    expect(api.hotRequests, 1, reason: '原请求未完成时重新打开不应重复请求');

    response.complete(const [
      SearchHotCategory(name: '热歌', keywords: []),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('热搜'), findsOneWidget);
  });
}
