import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/auth_controller.dart';
import 'package:kgka_music_hl/controllers/local_music_controller.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/cache_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:kgka_music_hl/services/music_audio_handler.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/local_songs_page.dart';
import 'package:kgka_music_hl/ui/widgets/mini_player.dart';
import 'package:kgka_music_hl/ui/widgets/settings_tiles.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/no_disk_store.dart';
import 'support/playback.dart';

const _root = '/ka_test_library';
const _hiddenKey = 'settings.local_music_hidden_track_paths';
const _fmHint = '私人 FM 模式不支持加入队尾';
const _actions = ['播放所选', '下一首播放', '加入队尾', '隐藏'];

Song _song(String path, String title, String artist) => Song(
  id: '$_root/$path.mp3',
  hash: '$_root/$path.mp3',
  title: title,
  artist: artist,
  source: SongSource.local,
);

// 列表顺序有意不同于字母顺序、勾选顺序。
final _c = _song('c', 'Charlie', '组合');
final _a = _song('a', 'Alpha', '独唱');
final _b = _song('sub/b', 'Bravo', '组合');
final _songs = [_c, _a, _b];
final _current = _song('current', '当前曲', '歌手');

class _Settings extends InMemorySharedPreferencesStore {
  _Settings()
    : super.withData({
        'flutter.settings.local_music_custom_folders': <String>[_root],
      });

  bool failWrites = false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (failWrites && key.endsWith(_hiddenKey)) return Future.value(false);
    return super.setValue(valueType, key, value);
  }
}

// 仅替换操作系统的曲目发现入口。目录排除、可见列表和隐藏规则使用实际控制器。
class _Library extends LocalMusicController {
  _Library(this.phone, List<Song> Function() scan)
    : super(
        desktopScannerOverride: (_, _) async =>
            DesktopLocalScanResult(songs: scan()),
      );
  final bool phone;
  @override
  bool get isDesktopMode => !phone;
  @override
  bool get usesMediaStore => phone;
}

// 队列编辑、FM 状态均走真实控制器，在播放请求边界记录起播曲与来源。
class _Player extends PlayerController {
  _Player(MusicApi api, StubSession session)
    : super(
        api,
        MusicAudioHandler(player: ControllableAudioPlayer()),
        audioSessionProvider: () async => session,
      );

  final requests = <Song>[];
  List<Song>? source;

  @override
  Future<void> playSong(
    Song song, {
    List<Song>? queue,
    bool preservePersonalFmSession = false,
    QueueOrigin? origin,
    bool userInitiated = true,
    PlayOrigin? playOrigin,
    bool Function()? isStillValid,
  }) async {
    requests.add(song);
    source = queue;
  }
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  expect(target.hitTestable(), findsOneWidget);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _longPress(WidgetTester tester, Song song) async {
  await tester.longPress(find.text(song.title));
  await tester.pumpAndSettle();
}

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

Future<void> _dismissToast(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 4));
  await tester.pumpAndSettle();
}

Finder _row(Song song) => find.byKey(ValueKey(song.id));

void _expectChecked(WidgetTester tester, Song song, bool selected) {
  final box = find.descendant(of: _row(song), matching: find.byType(Checkbox));
  expect(tester.widget<Checkbox>(box).value, selected);
}

void _expectEnabled(WidgetTester tester, String label, bool enabled) {
  final button = find.widgetWithText(TextButton, label);
  expect(tester.widget<TextButton>(button).enabled, enabled, reason: label);
}

Future<void> _openActions(
  WidgetTester tester,
  Song song, {
  bool rightClick = false,
}) async {
  if (rightClick) {
    await tester.tap(
      find.text(song.title),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
  } else {
    await _tap(
      tester,
      find.descendant(of: _row(song), matching: find.byTooltip('更多')),
    );
  }
  for (final title in ['播放', '下一首播放', '加入队尾', '从本地列表隐藏']) {
    expect(find.text(title), findsOneWidget);
  }
  for (final title in ['歌单', '喜欢', '收藏', '评论', '下载', '删除']) {
    expect(find.textContaining(title), findsNothing);
  }
  expect(find.byTooltip('分享歌曲'), findsNothing);
}

void main() {
  for (final phone in [true, false]) {
    group(phone ? '390×844 手机' : '1280×800 桌面', () {
      late _Settings settings;
      late List<Song> scanned;
      late _Library local;
      late _Player player;
      late AuthController auth;

      void pageTest(String name, WidgetTesterCallback body) {
        testWidgets(name, (tester) async {
          SharedPreferences.setMockInitialValues({});
          SharedPreferencesStorePlatform.instance = settings = _Settings();
          final theme = ThemeController();
          addTearDown(theme.dispose);
          final client = ApiClient();
          addTearDown(client.close);
          final api = MusicApi(client);
          auth = AuthController(api, CacheService(store: NoDiskStore()));
          addTearDown(auth.dispose);
          final session = StubSession();
          addTearDown(session.close);
          player = _Player(api, session);
          addTearDown(player.dispose);
          await player.settingsRestored;
          scanned = _songs;
          if (phone) {
            const channel = MethodChannel('kgka_music_hl/local_music');
            final messenger = TestDefaultBinaryMessengerBinding
                .instance
                .defaultBinaryMessenger;
            messenger.setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'hasPermission') return true;
              if (call.method == 'getLocalSongs') {
                return [
                  for (final song in scanned)
                    {
                      'filePath': song.id,
                      'title': song.title,
                      'artist': song.artist,
                    },
                ];
              }
              return null;
            });
            addTearDown(
              () => messenger.setMockMethodCallHandler(channel, null),
            );
          }
          local = _Library(phone, () => scanned);
          addTearDown(local.dispose);
          await local.initialized;
          await body(tester);
        });
      }

      Future<void> showPage(WidgetTester tester) async {
        tester.view.physicalSize = phone
            ? const Size(390, 844)
            : const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        tester.view.padding = FakeViewPadding(
          top: phone ? 32 : 0,
          bottom: phone ? 28 : 0,
        );
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPadding);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              platform: phone ? TargetPlatform.android : TargetPlatform.macOS,
            ),
            navigatorKey: Toast.navigatorKey,
            initialRoute: '/local',
            routes: {
              '/': (_) => const Scaffold(body: Text('我的')),
              '/local': (_) =>
                  LocalSongsPage(player: player, localMusic: local, auth: auth),
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      pageTest('长按预选不误播，点行和复选框、全选反选、取消及返回，底栏替换迷你播放器', (tester) async {
        await player.appendSongToQueue(_current);
        await showPage(tester);
        expect(find.byType(MiniPlayer), findsOneWidget);
        await _longPress(tester, _a);
        expect(find.text('已选 1 首'), findsOneWidget);
        _expectChecked(tester, _a, true);
        _expectChecked(tester, _b, false);
        expect(find.byType(MiniPlayer), findsNothing);
        expect(find.byTooltip('更多'), findsNothing);
        for (final label in _actions) {
          final button = find.widgetWithText(TextButton, label);
          expect(button.hitTestable(), findsOneWidget);
          final rect = tester.getRect(button);
          expect(
            rect.bottom,
            lessThanOrEqualTo(
              tester.view.physicalSize.height - tester.view.padding.bottom,
            ),
          );
          expect(
            tester.getBottomLeft(find.byType(ListView)).dy,
            lessThanOrEqualTo(rect.top),
          );
        }

        await _tap(tester, find.text(_b.title));
        expect(find.text('已选 2 首'), findsOneWidget);
        await _tap(
          tester,
          find.descendant(of: _row(_a), matching: find.byType(Checkbox)),
        );
        _expectChecked(tester, _a, false);
        await _tap(tester, find.text('反选'));
        _expectChecked(tester, _c, true);
        _expectChecked(tester, _a, true);
        _expectChecked(tester, _b, false);
        await _tap(tester, find.text('全选'));
        expect(find.text('已选 3 首'), findsOneWidget);
        await _tap(tester, find.text('反选'));
        expect(find.text('已选 0 首'), findsOneWidget);
        for (final action in _actions) {
          _expectEnabled(tester, action, false);
        }
        await _tap(tester, find.text('取消'));
        expect(find.byType(MiniPlayer), findsOneWidget);
        await _tap(tester, find.text('多选'));
        expect(find.text('已选 0 首'), findsOneWidget);
        await _tap(tester, find.text(_c.title));
        await _back(tester);
        expect(find.text('本地音乐'), findsOneWidget);
        expect(find.byType(MiniPlayer), findsOneWidget);
        expect(player.requests, isEmpty);
        await _back(tester);
        expect(find.text('我的'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      if (!phone) {
        pageTest('直接调用 Navigator.pop 先退出多选，兼容车机返回转发', (tester) async {
          await showPage(tester);
          await _longPress(tester, _b);
          Navigator.of(tester.element(find.byType(LocalSongsPage))).pop();
          await tester.pumpAndSettle();
          expect(find.text('本地音乐'), findsOneWidget);
          expect(find.text('已选 1 首'), findsNothing);
          await _back(tester);
          expect(find.text('我的'), findsOneWidget);
        });
      }

      pageTest('搜索、重扫、目录排除和隐藏立即裁剪勾选，放宽筛选不复选', (tester) async {
        await showPage(tester);
        await _tap(tester, find.text('多选'));
        await _tap(tester, find.text('全选'));
        await tester.enterText(find.byType(TextField), '组合');
        await tester.pumpAndSettle();
        expect(find.text('已选 2 首'), findsOneWidget);
        expect(_row(_a), findsNothing);
        await _tap(tester, find.byIcon(Icons.clear_rounded));
        _expectChecked(tester, _a, false);

        scanned = [_b, _a];
        await _tap(tester, find.byTooltip('重新扫描'));
        expect(find.text('已选 1 首'), findsOneWidget);
        _expectChecked(tester, _b, true);
        scanned = _songs;
        await _tap(tester, find.byTooltip('重新扫描'));
        _expectChecked(tester, _c, false);
        await _tap(tester, find.text('全选'));
        await local.setFolderExcluded('$_root/sub', true);
        await tester.pumpAndSettle();
        expect(_row(_b), findsNothing);
        expect(find.text('已选 2 首'), findsOneWidget);
        await local.clearExcludedFolders();
        await tester.pumpAndSettle();
        _expectChecked(tester, _b, false);
        await local.hideTracks([_a]);
        await tester.pumpAndSettle();
        expect(find.text('已选 1 首'), findsOneWidget);
        await local.unhideTrack(_a.id);
        await tester.pumpAndSettle();
        _expectChecked(tester, _a, false);
        _expectChecked(tester, _c, true);

        if (phone) {
          tester.view.viewInsets = const FakeViewPadding(bottom: 310);
          addTearDown(tester.view.resetViewInsets);
        }
        await tester.enterText(find.byType(TextField), '无匹配');
        await tester.pumpAndSettle();
        expect(find.text('已选 0 首'), findsOneWidget);
        expect(find.text('没有检索到匹配的歌曲'), findsOneWidget);
        expect(
          tester.getBottomLeft(find.text('播放所选')).dy,
          lessThan(
            tester.view.physicalSize.height - tester.view.viewInsets.bottom,
          ),
        );
        expect(tester.takeException(), isNull);
        await _dismissToast(tester);
      });

      pageTest('播放所选仅提交已选歌曲，按显示顺序从第一首起播', (tester) async {
        await showPage(tester);
        await _longPress(tester, _b);
        await _tap(tester, find.text(_c.title));
        await _tap(tester, find.text('播放所选'));
        expect(player.requests.map((s) => s.id), [_c.id]);
        expect(player.source!.map((s) => s.id), [_c.id, _b.id]);
        expect(find.byType(Checkbox), findsNothing);
        expect(find.byType(MiniPlayer), findsOneWidget);
      });

      for (final next in [true, false]) {
        final action = next ? '下一首播放' : '加入队尾';
        pageTest('$action 按显示顺序入队，反馈只计算新增项，重复提交不重排', (tester) async {
          await player.appendSongToQueue(_a);
          await showPage(tester);
          await _longPress(tester, _b);
          await _tap(tester, find.text(_a.title));
          await _tap(tester, find.text(_c.title));
          await _tap(tester, find.text(action));
          expect(find.text(next ? '已加入待播列表 2 首' : '已加入队尾 2 首'), findsOneWidget);
          expect(find.byType(MiniPlayer), findsOneWidget);
          final added = [_c.id, _b.id];
          final expectedSource = [_a.id, if (!next) ...added];
          expect(player.queue.map((s) => s.id), expectedSource);
          expect(player.pendingSongs.map((s) => s.id), next ? added : isEmpty);
          await _tap(tester, find.text('多选'));
          await _tap(tester, find.text('全选'));
          await _tap(tester, find.text(action));
          expect(
            find.text(next ? '已是当前歌曲或已在待播列表中' : '已在播放队列中'),
            findsOneWidget,
          );
          expect(player.queue.map((s) => s.id), expectedSource);
          expect(player.pendingSongs.map((s) => s.id), next ? added : isEmpty);
          expect(player.requests, isEmpty);
          expect(find.byType(MiniPlayer), findsOneWidget);
          await _dismissToast(tester);
        });
      }

      pageTest('选择中进入私人 FM 后队尾按钮灰置并提示，单曲入口也禁用', (tester) async {
        await showPage(tester);
        await _longPress(tester, _a);
        _expectEnabled(tester, '加入队尾', true);
        expect(await player.startPersonalFm(initialSongs: [_current]), isTrue);
        await tester.pumpAndSettle();
        _expectEnabled(tester, '加入队尾', false);
        _expectEnabled(tester, '下一首播放', true);
        await _tap(tester, find.text('加入队尾'));
        expect(find.text(_fmHint), findsOneWidget);
        expect(find.text('已选 1 首'), findsOneWidget);
        await _tap(tester, find.text('取消'));
        for (final rightClick in [false, if (!phone) true]) {
          await _openActions(tester, _a, rightClick: rightClick);
          if (phone) {
            expect(find.text(_fmHint), findsOneWidget);
            final append = find.widgetWithText(SettingsTile, '加入队尾');
            expect(tester.widget<SettingsTile>(append).onTap, isNull);
          } else {
            final item = find.ancestor(
              of: find.text('加入队尾'),
              matching: find.byWidgetPredicate((w) => w is PopupMenuItem),
            );
            expect(tester.widget<PopupMenuItem>(item).enabled, false);
            expect(find.byTooltip(_fmHint), findsOneWidget);
          }
          await _back(tester);
        }
        expect(player.queue, isEmpty);
      });

      pageTest('批量隐藏写入失败保留勾选，重试成功后只更新本地列表', (tester) async {
        await player.appendSongToQueue(_a);
        await player.addToQueue(_b);
        await showPage(tester);
        await _longPress(tester, _a);
        await _tap(tester, find.text(_b.title));
        settings.failWrites = true;
        await _tap(tester, find.text('隐藏'));
        expect(find.text('隐藏失败，请重试'), findsOneWidget);
        expect(find.text('已选 2 首'), findsOneWidget);
        _expectChecked(tester, _a, true);
        _expectChecked(tester, _b, true);
        expect(local.hiddenTrackPaths, isEmpty);
        settings.failWrites = false;
        await _tap(tester, find.text('隐藏'));
        expect(find.text('已隐藏 2 首本地歌曲（不删原文件）'), findsOneWidget);
        expect(find.text('已隐藏 2 首'), findsOneWidget);
        expect(_row(_a), findsNothing);
        expect(_row(_b), findsNothing);
        expect(_row(_c), findsOneWidget);
        expect(find.byType(MiniPlayer), findsOneWidget);
        expect(player.queue, [_a]);
        expect(player.pendingSongs, [_b]);
        expect(player.requests, isEmpty);
        await _dismissToast(tester);
      });

      for (final rightClick in [false, if (!phone) true]) {
        pageTest('${rightClick ? "桌面右键" : "更多"}仅显示本地操作，可播放、插播、追加、隐藏', (
          tester,
        ) async {
          await player.appendSongToQueue(_current);
          await showPage(tester);
          Future<void> open(Song song) =>
              _openActions(tester, song, rightClick: rightClick);
          await open(_b);
          if (!phone && Platform.isMacOS) {
            expect(find.text('在访达中显示'), findsOneWidget);
          }
          await _tap(tester, find.text('播放'));
          expect(player.requests.single.id, _b.id);
          expect(player.source!.map((s) => s.id), _songs.map((s) => s.id));
          await open(_c);
          await _tap(tester, find.text('下一首播放'));
          expect(player.pendingSongs.single.id, _c.id);
          expect(find.text('已加入待播列表'), findsOneWidget);
          await open(_a);
          await _tap(tester, find.text('加入队尾'));
          expect(player.queue.map((s) => s.id), [_current.id, _a.id]);
          await open(_a);
          await _tap(tester, find.text('从本地列表隐藏'));
          expect(_row(_a), findsNothing);
          expect(local.hiddenSongs.single.id, _a.id);
          expect(player.queue.map((s) => s.id), [_current.id, _a.id]);
          expect(player.pendingSongs.single.id, _c.id);
          expect(player.requests, hasLength(1));
          await _dismissToast(tester);
        });
      }

      pageTest('全部隐藏后仍能逐首恢复；保存失败可重试，全部恢复清除范围外规则', (tester) async {
        await local.hideTracks([..._songs, _current]);
        await showPage(tester);
        expect(find.text('未找到本地音乐'), findsOneWidget);
        await _tap(tester, find.text('已隐藏 3 首'));
        expect(find.textContaining('隐藏仅移出列表，不删除本机音频文件'), findsOneWidget);
        expect(find.textContaining('另有 1 条规则'), findsOneWidget);
        expect(find.text(_current.title), findsNothing);
        expect(find.text('恢复'), findsNWidgets(3));
        settings.failWrites = true;
        await _tap(tester, find.text('恢复').first);
        expect(find.text('恢复失败，请重试'), findsOneWidget);
        expect(local.hiddenTrackCount, 3);
        await _dismissToast(tester);
        settings.failWrites = false;
        await _tap(tester, find.text('恢复').first);
        expect(local.songs.single.id, _c.id);
        expect(find.text('恢复'), findsNWidgets(2));
        await _tap(tester, find.text('全部恢复'));
        expect(local.hiddenTrackPaths, isEmpty);
        expect(find.text('全部恢复'), findsNothing);
        expect(find.text('管理隐藏规则'), findsNothing);
        for (final song in _songs) {
          expect(_row(song), findsOneWidget);
        }
        await _dismissToast(tester);
      });

      pageTest('扫描结果为空且仅剩扫描外规则时仍可清空', (tester) async {
        await local.hideTracks([_b]);
        scanned = [];
        await local.scanLocalMusic();
        await showPage(tester);
        expect(local.hiddenTrackCount, 0);
        await _tap(tester, find.text('管理隐藏规则'));
        expect(find.text('恢复'), findsNothing);
        await _tap(tester, find.text('全部恢复'));
        expect(local.hiddenTrackPaths, isEmpty);
        expect(find.text('管理隐藏规则'), findsNothing);
        scanned = _songs;
        await local.scanLocalMusic();
        await tester.pumpAndSettle();
        expect(_row(_b), findsOneWidget);
        await _dismissToast(tester);
      });
    });
  }
}
