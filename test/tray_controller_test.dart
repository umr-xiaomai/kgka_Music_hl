import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/tray_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/models/tray_menu.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/services/tray_service.dart';
import 'package:kgka_music_hl/services/window_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// TrayController 的菜单构建与动作分发测试。
///
/// 重点不是「托盘能显示」——那要在真机上验——而是：
///  * 菜单文案/可用性是否跟业务状态一致；
///  * 点击后是否调用了正确的控制器方法，且没有额外副作用。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const trayChannel = MethodChannel('kgka_music_hl/tray');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final calls = <MethodCall>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      calls.add(call);
      // 原生 install 返回 bool（图标是否挂上）。测试里模拟成功。
      if (call.method == 'install') return true;
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(trayChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  /// 取出最近一次 setMenu 下发的条目。
  List<dynamic> lastMenuItems() {
    for (var i = calls.length - 1; i >= 0; i--) {
      if (calls[i].method == 'setMenu') {
        return (calls[i].arguments as Map)['items'] as List;
      }
    }
    fail('setMenu was never called');
  }

  /// 通过原生侧推消息模拟用户点击。
  Future<void> click(TrayAction action) async {
    await messenger.handlePlatformMessage(
      'kgka_music_hl/tray',
      const StandardMethodCodec()
          .encodeMethodCall(MethodCall('onMenuCommand', action.name)),
      (_) {},
    );
  }

  group('菜单内容', () {
    test('没有当前歌曲时，播放/上一首/下一首/收藏都置灰', () async {
      final player = _FakePlayer();
      final auth = _FakeAuth();
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);

      expect(await tray.initialize(), isTrue);
      final items = lastMenuItems();

      final byAction = <String, Map>{};
      for (final item in items) {
        if (item['key'] != null) {
          byAction[item['key'] as String] = item as Map;
        }
      }

      expect(byAction['togglePlay']!['enabled'], isFalse);
      expect(byAction['previous']!['enabled'], isFalse);
      expect(byAction['next']!['enabled'], isFalse);
      expect(byAction['toggleFavorite']!['enabled'], isFalse);

      // 播放模式与显示/退出始终可用：它们不依赖是否有歌。
      expect(byAction['cyclePlaybackMode']!['enabled'], isTrue);
      expect(byAction['showWindow']!['enabled'], isTrue);
      expect(byAction['quit']!['enabled'], isTrue);
    });

    test('播放中用「暂停」、暂停中用「播放」', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      player.isPlaying = true;
      player.notify();
      // 菜单刷新有 300ms 防抖。
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        (lastMenuItems().first as Map)['label'],
        '暂停',
        reason: '正在播放时菜单应显示「暂停」',
      );

      player.isPlaying = false;
      player.notify();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        (lastMenuItems().first as Map)['label'],
        '播放',
        reason: '暂停时菜单应显示「播放」',
      );
    });

    test('播放模式文案随模式变化', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      player.playbackMode = PlaybackMode.shuffle;
      player.notify();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final labels = lastMenuItems()
          .whereType<Map>()
          .map((m) => m['label'])
          .toList();
      expect(labels.any((l) => l == '播放模式：随机播放'), isTrue);
    });

    test('收藏状态决定文案：已收藏时为「取消收藏」', () async {
      final song = _kugouSong();
      final player = _FakePlayer()..systemMediaSong = song;
      final auth = _FakeAuth()
        ..loggedIn = true
        ..likedPlaylistPresent = true
        ..liked = true;
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final favorite = lastMenuItems()
          .whereType<Map>()
          .firstWhere((m) => m['key'] == 'toggleFavorite');
      expect(favorite['label'], '取消收藏');
      expect(favorite['enabled'], isTrue);
    });

    test('未登录时收藏项置灰（而不是点了才提示）', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final auth = _FakeAuth()..loggedIn = false;
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final favorite = lastMenuItems()
          .whereType<Map>()
          .firstWhere((m) => m['key'] == 'toggleFavorite');
      expect(favorite['enabled'], isFalse);
    });

    test('非酷狗音源不支持收藏，置灰', () async {
      final player = _FakePlayer()
        ..systemMediaSong = _kugouSong(source: SongSource.netease);
      final auth = _FakeAuth()
        ..loggedIn = true
        ..likedPlaylistPresent = true;
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final favorite = lastMenuItems()
          .whereType<Map>()
          .firstWhere((m) => m['key'] == 'toggleFavorite');
      expect(favorite['enabled'], isFalse);
    });

    test('菜单内容没变时不重复下发（避免无意义的原生菜单重建）', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final setMenuCallsAfterInit =
          calls.where((c) => c.method == 'setMenu').length;

      // 反复通知，但状态没有任何变化。
      for (var i = 0; i < 5; i++) {
        player.notify();
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }

      expect(
        calls.where((c) => c.method == 'setMenu').length,
        setMenuCallsAfterInit,
        reason: '状态未变时不应重发菜单',
      );
    });
  });

  group('动作分发', () {
    test('播放/暂停、上一首、下一首分别调用播放器对应方法', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await click(TrayAction.togglePlay);
      await click(TrayAction.previous);
      await click(TrayAction.next);

      expect(player.log, ['togglePlay', 'previous', 'next']);
    });

    test('切换播放模式走 cyclePlaybackMode', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await click(TrayAction.cyclePlaybackMode);
      expect(player.log, ['cyclePlaybackMode']);
    });

    test('收藏走 auth.toggleLike', () async {
      final song = _kugouSong();
      final player = _FakePlayer()..systemMediaSong = song;
      final auth = _FakeAuth()
        ..loggedIn = true
        ..likedPlaylistPresent = true;
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await click(TrayAction.toggleFavorite);
      await Future<void>.delayed(Duration.zero);

      expect(auth.toggled, [song]);
    });

    test('不满足收藏条件时点击不会调用 toggleLike', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final auth = _FakeAuth()..loggedIn = false;
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await click(TrayAction.toggleFavorite);
      await Future<void>.delayed(Duration.zero);

      expect(auth.toggled, isEmpty);
    });

    test('显示主界面调用 window.show', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final window = _FakeWindowService();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: window,
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await click(TrayAction.showWindow);
      expect(window.log, ['show']);
    });

    test('左键单击托盘图标等同显示主界面', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      final window = _FakeWindowService();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: window,
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec()
            .encodeMethodCall(const MethodCall('onActivate')),
        (_) {},
      );

      expect(window.log, ['show']);
    });

    test('退出调用注入的 onQuit', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      var quitCalls = 0;
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () => quitCalls++,
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      await click(TrayAction.quit);
      expect(quitCalls, 1);
    });

    test('dispose 后不再响应任何动作', () async {
      final player = _FakePlayer()..systemMediaSong = _kugouSong();
      var quitCalls = 0;
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () => quitCalls++,
      );
      await tray.initialize();
      await tray.dispose();

      // dispose 会把 channel handler 摘掉，动作不应再被分发。
      await messenger.handlePlatformMessage(
        'kgka_music_hl/tray',
        const StandardMethodCodec()
            .encodeMethodCall(MethodCall('onMenuCommand', 'quit')),
        (_) {},
      );

      expect(quitCalls, 0);
      expect(player.log, isEmpty);
    });
  });

  group('已发布曲目', () {
    test('切歌加载失败时托盘仍显示正在播放的 A，收藏也落在 A', () async {
      const a = Song(
        id: 'a',
        hash: 'HASH_A',
        title: 'A',
        artist: '歌手 A',
        source: SongSource.kugou,
      );
      const b = Song(
        id: 'b',
        hash: 'HASH_B',
        title: 'B',
        artist: '歌手 B',
        source: SongSource.kugou,
      );
      final player = _FakePlayer()
        ..systemMediaSong = a
        ..currentSong = b;
      final auth = _FakeAuth()
        ..loggedIn = true
        ..likedPlaylistPresent = true;
      final tray = TrayController(
        player: player,
        auth: auth,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final tip = calls.lastWhere((c) => c.method == 'setToolTip');
      expect((tip.arguments as Map)['tooltip'], 'KA Music - A / 歌手 A');
      final favorite = lastMenuItems()
          .whereType<Map>()
          .firstWhere((m) => m['key'] == 'toggleFavorite');
      expect(favorite['enabled'], isTrue);

      await click(TrayAction.toggleFavorite);
      await Future<void>.delayed(Duration.zero);
      expect(auth.toggled, [a]);
    });

    test('待加载曲目不可收藏时，不因 currentSong 有值而误判可用', () async {
      final a = _kugouSong();
      final player = _FakePlayer()
        ..systemMediaSong = null
        ..currentSong = a;
      final tray = TrayController(
        player: player,
        auth: _FakeAuth()
          ..loggedIn = true
          ..likedPlaylistPresent = true,
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final favorite = lastMenuItems()
          .whereType<Map>()
          .firstWhere((m) => m['key'] == 'toggleFavorite');
      expect(favorite['enabled'], isFalse);
      final tip = calls.lastWhere((c) => c.method == 'setToolTip');
      expect((tip.arguments as Map)['tooltip'], 'KA Music');
    });
  });

  group('生命周期与失败回滚', () {
    test('install 失败时主动回滚：下发原生 remove 且不再下发菜单', () async {
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        calls.add(call);
        if (call.method == 'install') return false;
        return null;
      });

      final tray = TrayController(
        player: _FakePlayer(),
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);

      expect(await tray.initialize(), isFalse);
      expect(calls.where((c) => c.method == 'remove'), hasLength(1));
      expect(calls.where((c) => c.method == 'setMenu'), isEmpty);
    });

    test('initialize 未完成时 dispose：安装返回后不挂监听、不刷菜单，图标保持移除', () async {
      final gate = Completer<bool>();
      messenger.setMockMethodCallHandler(trayChannel, (call) async {
        calls.add(call);
        if (call.method == 'install') return gate.future;
        return null;
      });

      final player = _FakePlayer();
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );

      final pendingInit = tray.initialize();
      await tray.dispose();
      gate.complete(true);

      expect(await pendingInit, isFalse);
      expect(tray.isActive, isFalse);
      expect(calls.where((c) => c.method == 'setMenu'), isEmpty);
      expect(calls.where((c) => c.method == 'remove'), isNotEmpty);
      // dispose 后玩家状态变化不再触发菜单刷新。
      player.isPlaying = true;
      player.notify();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(calls.where((c) => c.method == 'setMenu'), isEmpty);
    });
  });

  group('tooltip', () {
    test('有歌曲时显示歌名与歌手', () async {
      final player = _FakePlayer()
        ..systemMediaSong = _kugouSong(title: '晴天', artist: '周杰伦');
      final tray = TrayController(
        player: player,
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final tip = calls.lastWhere((c) => c.method == 'setToolTip');
      expect((tip.arguments as Map)['tooltip'], 'KA Music - 晴天 / 周杰伦');
    });

    test('没有歌曲时只显示应用名', () async {
      final tray = TrayController(
        player: _FakePlayer(),
        auth: _FakeAuth(),
        tray: TrayService(),
        window: WindowService(),
        onQuit: () {},
      );
      addTearDown(tray.dispose);
      await tray.initialize();

      final tip = calls.lastWhere((c) => c.method == 'setToolTip');
      expect((tip.arguments as Map)['tooltip'], 'KA Music');
    });
  });
}

Song _kugouSong({
  String title = '歌名',
  String artist = '歌手',
  SongSource source = SongSource.kugou,
}) {
  return Song(
    id: '1',
    hash: 'ABCDEF0123456789',
    title: title,
    artist: artist,
    source: source,
  );
}

/// 只实现 TrayController 用到的成员：状态读取与几个动作方法。
class _FakePlayer extends ChangeNotifier implements PlayerController {
  final List<String> log = [];

  @override
  Song? currentSong;

  /// 托盘只应读取已发布（真正加载到引擎）的曲目。
  @override
  Song? systemMediaSong;

  @override
  bool isPlaying = false;

  @override
  PlaybackMode playbackMode = PlaybackMode.playlistLoop;

  @override
  String get playbackModeLabel => switch (playbackMode) {
        PlaybackMode.playlistLoop => '歌单循环',
        PlaybackMode.shuffle => '随机播放',
        PlaybackMode.singleLoop => '单曲循环',
      };

  void notify() => notifyListeners();

  @override
  Future<void> togglePlay({PlayOrigin origin = PlayOrigin.userTap}) async =>
      log.add('togglePlay');

  @override
  Future<void> previous() async => log.add('previous');

  @override
  Future<void> next() async => log.add('next');

  @override
  PlaybackMode cyclePlaybackMode() {
    log.add('cyclePlaybackMode');
    return playbackMode;
  }

  // 其余成员在测试里都用不到，让编译器知道我们是有意省略的。
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAuth extends ChangeNotifier implements AuthController {
  bool loggedIn = false;
  bool likedPlaylistPresent = false;
  bool liked = false;
  final List<Song> toggled = [];

  @override
  bool get isLoggedIn => loggedIn;

  @override
  PlaylistSummary? get likedPlaylist =>
      likedPlaylistPresent ? _likedPlaylist : null;

  @override
  bool isLiked(Song song) => liked;

  @override
  bool isLikePending(Song song) => false;

  @override
  Future<void> toggleLike(Song song) async => toggled.add(song);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _likedPlaylist = PlaylistSummary(
  id: 'liked',
  title: '我喜欢',
  isDefault: 2,
);

/// 只记录 hide/show，不碰真实通道。
class _FakeWindowService implements WindowService {
  final List<String> log = [];

  @override
  Future<void> show() async => log.add('show');

  @override
  Future<void> hide() async => log.add('hide');

  @override
  Future<void> close() async => log.add('close');

  @override
  Future<bool> isVisible() async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
