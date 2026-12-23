import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _AudioHandler extends MusicAudioHandler {
  @override
  Future<void> seek(Duration position) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channels = [
    'com.ryanheise.just_audio.methods',
    'com.ryanheise.audio_service.client.methods',
    'com.ryanheise.audio_service.handler.methods',
    'kgka_music_hl/audio_effects',
    'kgka_music_hl/super_lyric',
    'kgka_music_hl/bluetooth_lyrics',
    'kgka_music_hl/desktop_lyrics',
  ];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    for (final name in channels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), (call) async {
            if (name == 'com.ryanheise.just_audio.methods') {
              return call.method == 'init'
                  ? {'id': 'player-interaction-test'}
                  : {};
            }
            if (call.method == 'checkPermission') return true;
            if (name == 'kgka_music_hl/super_lyric') return true;
            return null;
          });
    }
  });

  tearDown(() {
    for (final name in channels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), null);
    }
  });

  Future<PlayerController> openPlayer(
    WidgetTester tester, {
    Size size = const Size(412, 915),
    VoidCallback? onClose,
    bool mini = false,
    bool carMode = false,
    AnimationController? transition,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final theme = ThemeController();
    await theme.setCarModeEnabled(carMode);
    final client = ApiClient();
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService());
    final player = PlayerController(api, _AudioHandler());
    await player.settingsRestored;
    player.currentSong = Song(
      id: 'song',
      title: '测试',
      artist: '歌手',
      hash: 'test',
    );
    player.duration = const Duration(minutes: 3);
    player.lyrics = List.generate(
      60,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Line $i',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: mini
            ? Scaffold(
                body: MiniPlayer(player: player, auth: auth),
              )
            : PlayerPage(
                player: player,
                auth: auth,
                onClose: onClose,
                transition: transition,
              ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() {
      player.dispose();
      auth.dispose();
      theme.dispose();
      client.close();
    });
    return player;
  }

  Future<void> swipe(WidgetTester tester, double dx) async {
    await tester.drag(find.byType(PageView).first, Offset(dx, 0));
    await tester.pumpAndSettle();
  }

  final view = find.byType(BlurredLyricView);
  testWidgets('暂停时调整补偿，封面和歌词页同步换行且不改变播放进度', (tester) async {
    final player = await openPlayer(tester);
    const position = Duration(milliseconds: 30100);
    await player.seek(position);
    await tester.pumpAndSettle();
    expect(find.text('Line 10', findRichText: true), findsOneWidget);
    await player.setLyricOffsetMs(500);
    await tester.pumpAndSettle();
    expect(find.text('Line 9', findRichText: true), findsOneWidget);
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.activeIndexNotifiter.value, 9);
    await player.setLyricOffsetMs(0);
    await tester.pumpAndSettle();
    expect(controller.activeIndexNotifiter.value, 10);
    expect(player.position, position);
    expect(player.isPlaying, isFalse);
  });

  testWidgets('暂停时切页、跳转和返回封面都同步当前歌词', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.activeIndexNotifiter.value, 20);
    await player.seek(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(controller.activeIndexNotifiter.value, 10);
    await swipe(tester, 340);
    expect(find.text('Line 10', findRichText: true), findsOneWidget);
    expect(player.isPlaying, isFalse);
  });
  testWidgets('暂停浏览不回弹，点击选中时间立即跳转并保持暂停', (tester) async {
    final player = await openPlayer(tester);
    await player.setLyricOffsetMs(500);
    await player.seek(const Duration(seconds: 61));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    await tester.drag(view, const Offset(0, -210));
    await tester.pumpAndSettle();
    final selected = controller.selectedIndexNotifier.value;
    expect(selected, greaterThan(20));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(controller.selectedIndexNotifier.value, selected);
    expect(controller.activeIndexNotifiter.value, 20);
    expect(player.position, const Duration(seconds: 61));
    expect(find.byTooltip('继续播放'), findsOneWidget);
    final jump = find.byTooltip(
      '跳转到 ${formatDuration(Duration(seconds: selected * 3, milliseconds: 500))}',
    );
    expect(jump, findsOneWidget);
    await tester.tap(jump);
    await tester.pumpAndSettle();
    expect(controller.isSelectingNotifier.value, isFalse);
    expect(controller.activeIndexNotifiter.value, selected);
    expect(player.position, Duration(seconds: selected * 3, milliseconds: 500));
    expect(player.isPlaying, isFalse);
  });

  testWidgets('点歌词文字跳转、点右侧空白切换控件不误跳、回到当前只移动视口', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(seconds: 60));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    // 左下角 A- / A+ 保持原版左对齐紧凑排布。
    final decreaseRect = tester.getRect(find.byTooltip('缩小歌词'));
    final increaseRect = tester.getRect(find.byTooltip('放大歌词'));
    expect(decreaseRect.left, lessThan(40));
    expect(increaseRect.left - decreaseRect.right, closeTo(8, 2));

    await tester.drag(view, const Offset(0, 220));
    await tester.pumpAndSettle();
    final revision = player.seekRevision;
    await tester.tap(find.byTooltip('回到当前歌词'));
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(controller.isSelectingNotifier.value, isFalse);

    // 点击右侧空白区切换底部控件显隐，不触发误跳转。
    final rect = tester.getRect(view);
    final rightEmpty = Offset(rect.right - 16, rect.top + rect.height * 0.43);
    await tester.tapAt(rightEmpty);
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: find.byTooltip('缩小歌词'),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      0.0,
    );
    await tester.tapAt(rightEmpty);
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find
                .ancestor(
                  of: find.byTooltip('缩小歌词'),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity,
      1.0,
    );

    await tester.drag(view, const Offset(0, -180));
    await tester.pumpAndSettle();
    final target = controller.selectedIndexNotifier.value;
    await tester.tapAt(Offset(rect.left + 48, rect.top + rect.height * 0.43));
    await tester.pumpAndSettle();
    expect(player.seekRevision, revision + 1);
    expect(player.position, Duration(seconds: target * 3));
    expect(controller.isSelectingNotifier.value, isFalse);
  });

  testWidgets('车机歌词跳转叠加补偿，负值不越过开头', (tester) async {
    final player = await openPlayer(
      tester,
      size: const Size(1280, 720),
      carMode: true,
    );
    await player.setLyricOffsetMs(500);
    await player.seek(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    final controller = tester
        .widget<LyricView>(find.byType(LyricView))
        .controller;
    controller.notifyEvent(LyricEvent.tapLine, 10);
    await tester.pumpAndSettle();
    expect(player.position, const Duration(milliseconds: 30500));
    await player.setLyricOffsetMs(-500);
    controller.notifyEvent(LyricEvent.tapLine, 0);
    await tester.pumpAndSettle();
    expect(player.position, Duration.zero);
  });

  for (final tapBlank in [false, true]) {
    testWidgets('播放中浏览继续更新当前行，停止浏览后恢复跟随（点击空白 $tapBlank）', (tester) async {
      final player = await openPlayer(tester);
      await player.seek(const Duration(seconds: 60));
      await swipe(tester, -340);
      final controller = tester.widget<BlurredLyricView>(view).controller;
      player.isPlaying = true;
      await player.seek(const Duration(seconds: 60));
      await tester.pump();
      await tester.drag(view, const Offset(0, 230));
      await tester.pump(const Duration(milliseconds: 500));
      player.position = const Duration(seconds: 66);
      await tester.pump(const Duration(milliseconds: 500));
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(controller.activeIndexNotifiter.value, 22);
      expect(controller.selectedIndexNotifier.value, isNot(22));
      if (tapBlank) {
        final rect = tester.getRect(view);
        final revision = player.seekRevision;
        await tester.tapAt(
          Offset(rect.right - 18, rect.top + rect.height * .23),
        );
        await tester.pump();
        expect(player.seekRevision, revision);
      }
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 1));
      expect(controller.isSelectingNotifier.value, isFalse);
      expect(controller.selectedIndexNotifier.value, 22);
      player.isPlaying = false;
      await player.seek(const Duration(seconds: 66));
      await tester.pumpAndSettle();
    });
  }

  final cover = find.byWidgetPredicate(
    (w) => w is Hero && w.tag == 'player_cover',
  );
  for (final size in [
    const Size(360, 784),
    const Size(360, 800),
    const Size(412, 915),
    const Size(448, 997),
  ]) {
    testWidgets('长屏封面、评论对齐和播控位置 $size', (tester) async {
      await openPlayer(tester, size: size);
      final artwork = tester.getSize(cover);
      expect(artwork.height, artwork.width);
      expect(artwork.width / size.width, inInclusiveRange(.72, .76));
      final play = tester.getCenter(find.byTooltip('播放').first);
      expect(play.dy / size.height, inInclusiveRange(.81, .90));
      // 评论按钮紧贴进度条上方且与进度条右缘对齐，无多余中段空档。
      final commentRect = tester.getRect(find.byTooltip('查看评论'));
      final sliderRect = tester.getRect(find.byType(Slider).first);
      expect(sliderRect.top - commentRect.bottom, lessThan(24));
      expect((commentRect.right - sliderRect.right).abs(), lessThan(8));
    });
  }

  for (final size in [
    const Size(320, 568),
    const Size(240, 240),
  ]) {
    testWidgets('小屏可操作播控并切换歌词 $size', (tester) async {
      await openPlayer(tester, size: size);
      await tester.ensureVisible(find.byTooltip('播放').first);
      await tester.pumpAndSettle();
      expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
      await swipe(tester, -size.width * .8);
      expect(find.byTooltip('继续播放').hitTestable(), findsOneWidget);
    });
  }

  testWidgets('普通横屏使用左封面右歌词的分栏布局，播控与返回可用', (tester) async {
    var closed = 0;
    await openPlayer(
      tester,
      size: const Size(844, 390),
      onClose: () => closed++,
    );
    expect(find.byType(PageView), findsNothing);
    expect(find.byType(LyricView), findsOneWidget);
    // 横屏左栏封面用 Key 定位，而不是绑死具体的封面组件类型：
    // 封面组件在 SongArtwork / CrossfadeArtwork 之间换过，布局断言不该
    // 因为换了个实现就失败。
    final artwork = tester.getRect(find.byKey(PlayerPage.landscapeCoverKey));
    final lyric = tester.getRect(find.byType(LyricView));
    expect(artwork.center.dx, lessThan(422));
    expect(lyric.center.dx, greaterThan(422));
    expect(find.byTooltip('播放').hitTestable(), findsOneWidget);
    expect(find.byTooltip('下一首').hitTestable(), findsOneWidget);
    expect(find.byTooltip('播放列表').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets('覆盖层跟手下拉，短拖回弹，翻页与歌词滚动不收起', (tester) async {
    var closed = 0;
    final transition = AnimationController(
      vsync: tester,
      value: 1,
      duration: const Duration(milliseconds: 300),
    );
    addTearDown(transition.dispose);
    await openPlayer(tester, onClose: () => closed++, transition: transition);
    final start = tester.getCenter(cover);
    final gesture = await tester.startGesture(start);
    await gesture.moveBy(const Offset(0, 30));
    await gesture.moveBy(const Offset(0, 60));
    await tester.pump();
    expect(tester.getCenter(cover).dy - start.dy, closeTo(60, 1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(cover), start);
    await swipe(tester, -340);
    await tester.drag(view, const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(closed, 0);
    await swipe(tester, 340);
    await tester.drag(cover, const Offset(0, 250));
    await tester.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets('迷你播放器纵向展开，下拉或返回后只关闭当前路由', (tester) async {
    await openPlayer(tester, mini: true);
    for (final drag in [true, false]) {
      await tester.tap(find.text('测试\n歌手', findRichText: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final during = tester.getCenter(cover);
      await tester.pumpAndSettle();
      final open = tester.getCenter(cover);
      expect(during.dx, open.dx);
      expect(during.dy, greaterThan(open.dy));
      if (drag) {
        await tester.drag(cover, const Offset(0, 250));
      } else {
        await tester.tap(find.byTooltip('返回').first);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getCenter(cover).dy, greaterThan(open.dy));
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsNothing);
      expect(find.byType(MiniPlayer), findsOneWidget);
    }
  });

  testWidgets('下拉未松手时按系统返回，短拖不残留在屏幕上、长拖不多退一级', (tester) async {
    await openPlayer(tester, mini: true);
    final miniWidget = tester.widget<MiniPlayer>(find.byType(MiniPlayer));
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: MiniPlayer(player: miniWidget.player, auth: miniWidget.auth),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final priorRoute = ModalRoute.of(
      tester.element(find.byType(MiniPlayer).last),
    )!;

    for (final pullDy in [60.0, 220.0]) {
      await tester.tap(find.text('测试\n歌手', findRichText: true).last);
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsOneWidget);

      final gesture = await tester.startGesture(tester.getCenter(cover));
      await gesture.moveBy(const Offset(0, 24));
      await gesture.moveBy(Offset(0, pullDy));
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 20));
      await gesture.moveBy(const Offset(0, 12));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(find.byType(PlayerPage), findsNothing);
      expect(priorRoute.isCurrent, isTrue);
      expect(priorRoute.isActive, isTrue);
      expect(nav.canPop(), isTrue);
    }
  });

  testWidgets('下拉过程中旋转横屏自动结束拖动，不会停在半展开偏移位置', (tester) async {
    await openPlayer(tester, mini: true);
    await tester.tap(find.text('测试\n歌手', findRichText: true));
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(tester.getCenter(cover));
    await gesture.moveBy(const Offset(0, 24));
    await gesture.moveBy(const Offset(0, 160));
    await tester.pump();

    tester.view.physicalSize = const Size(915, 412);
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.byType(PlayerPage), findsOneWidget);
    final pageBox = tester.getRect(find.byType(Scaffold).last);
    expect(pageBox.left, closeTo(0, 1));
    expect(pageBox.top, closeTo(0, 1));
  });

  testWidgets('拖动歌词期间后台刷新歌词后废弃旧手势，自动跟随保持有效', (tester) async {
    final player = await openPlayer(tester);
    await player.seek(const Duration(seconds: 75));
    await swipe(tester, -340);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    player.isPlaying = true;
    await player.seek(const Duration(seconds: 75));
    await tester.pump();

    final gesture = await tester.startGesture(tester.getCenter(view));
    await gesture.moveBy(const Offset(0, -180));
    await tester.pump();
    expect(controller.isSelectingNotifier.value, isTrue);

    // 模拟后台静默刷新替换歌词列表
    player.lyrics = List.generate(
      60,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Refreshed Line $i',
      ),
    );
    player.notifyListeners();
    await tester.pump();

    // 旧手势继续移动并抬手，不能再次写入无效偏移
    await gesture.moveBy(const Offset(0, -120));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));

    expect(controller.isSelectingNotifier.value, isFalse);
    final state = tester.state(view) as dynamic;
    final scrollBefore = state.scrollYNotifier.value as double;
    player.position = const Duration(seconds: 120);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    expect(controller.activeIndexNotifiter.value, 40);
    expect(state.scrollYNotifier.value as double, greaterThan(scrollBefore));

    player.isPlaying = false;
    await player.seek(const Duration(seconds: 120));
    await tester.pumpAndSettle();
  });

  testWidgets('暂停浏览时连续缩放字号保持阅读句不漂移，末尾缩小时不越界，读屏语义可见', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final player = await openPlayer(tester);
      await player.seek(const Duration(seconds: 120));
      await swipe(tester, -340);
      final controller = tester.widget<BlurredLyricView>(view).controller;
      expect(find.bySemanticsLabel(RegExp('当前歌词：Line 40')), findsOneWidget);

      await tester.drag(view, const Offset(0, -180));
      await tester.pumpAndSettle();
      final initialSelected = controller.selectedIndexNotifier.value;
      expect(initialSelected, greaterThan(40));
      expect(
        find.bySemanticsLabel(RegExp('已定位歌词：Line $initialSelected')),
        findsOneWidget,
      );

      for (var i = 0; i < 5; i++) {
        await tester.tap(find.byTooltip('放大歌词'));
        await tester.pumpAndSettle();
      }
      expect(controller.isSelectingNotifier.value, isTrue);
      expect(controller.selectedIndexNotifier.value, initialSelected);

      // 滑到末尾再连续缩小字号，不应漂移越界
      await tester.drag(view, const Offset(0, -2400));
      await tester.pumpAndSettle();
      final nearEndSelected = controller.selectedIndexNotifier.value;
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.byTooltip('缩小歌词'));
        await tester.pumpAndSettle();
      }
      expect(controller.selectedIndexNotifier.value, nearEndSelected);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('无正在播放歌曲时打开 PlayerPage 显示深色空态且可关闭，不白屏', (tester) async {
    tester.view.physicalSize = const Size(360, 784);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = ApiClient();
    final api = MusicApi(client);
    final auth = AuthController(api, CacheService());
    final player = PlayerController(api, _AudioHandler());
    await player.settingsRestored;
    var closed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(player: player, auth: auth, onClose: () => closed++),
      ),
    );
    await tester.pumpAndSettle();
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(scaffold.backgroundColor, Colors.black);
    expect(find.text('暂无正在播放的歌曲'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(closed, 1);
    player.dispose();
    auth.dispose();
    client.close();
  });

  testWidgets('音乐游戏按钮默认关闭，可在右上角更多菜单中即时开关', (tester) async {
    final player = await openPlayer(tester, size: const Size(360, 784));
    expect(player.playerGameEnabled, isFalse);
    expect(find.byTooltip('音乐游戏'), findsNothing);

    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('播放页音乐游戏'),
      160,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('播放页音乐游戏'));
    await tester.pumpAndSettle();
    expect(player.playerGameEnabled, isTrue);
    expect(find.byTooltip('音乐游戏'), findsOneWidget);

    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('播放页音乐游戏'),
      160,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('播放页音乐游戏'));
    await tester.pumpAndSettle();
    expect(player.playerGameEnabled, isFalse);
    expect(find.byTooltip('音乐游戏'), findsNothing);
  });

  testWidgets('播放无翻译歌曲后再播有翻译歌曲，翻译开关记忆不丢失且可持久化', (tester) async {
    final translatedLyrics = List.generate(
      10,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Line $i',
        translation: '翻译 $i',
      ),
    );
    final plainLyrics = List.generate(
      10,
      (i) => LyricLine(
        time: Duration(seconds: i * 3),
        text: 'Plain $i',
      ),
    );

    final player = await openPlayer(tester, size: const Size(360, 784));
    player.lyrics = translatedLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    await swipe(tester, -340);

    expect(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'), findsOneWidget);

    // 切到加载中空歌词，再切到无翻译歌曲
    player.lyrics = const [];
    player.notifyListeners();
    await tester.pumpAndSettle();
    player.currentSong = Song(
      id: 'song2',
      title: '纯歌词歌曲',
      artist: '歌手',
      hash: 'plain',
    );
    player.lyrics = plainLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'), findsNothing);

    // 再切回有翻译的歌曲：应自动恢复“歌词 + 翻译”
    player.currentSong = Song(
      id: 'song3',
      title: '翻译歌曲',
      artist: '歌手',
      hash: 'trans2',
    );
    player.lyrics = translatedLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'), findsOneWidget);
    final controller = tester.widget<BlurredLyricView>(view).controller;
    expect(controller.lyricNotifier.value?.lines.first.translation, '翻译 0');

    // 用户主动关闭翻译 -> 经无翻译歌曲切回后仍保持“仅歌词”，并持久化
    await tester.tap(find.byTooltip('切换歌词模式（当前：歌词 + 翻译）'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：仅歌词）'), findsOneWidget);

    player.lyrics = plainLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    player.lyrics = translatedLyrics;
    player.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('切换歌词模式（当前：仅歌词）'), findsOneWidget);
    expect(controller.lyricNotifier.value?.lines.first.translation, isNull);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('settings.lyric_display_mode'), 'lyricsOnly');
  });
}
