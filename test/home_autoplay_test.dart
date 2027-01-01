import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'support/home.dart';
import 'support/playback.dart';

// 只延迟首选项的首次读取。首页可同时从独立介质读到过期快照。
class _Settings extends InMemorySharedPreferencesStore {
  _Settings() : super.withData({'flutter.settings.auto_play_on_startup': true});
  final ready = Completer<void>();

  @override
  Future<Map<String, Object>> getAll() async {
    await ready.future;
    return super.getAll();
  }
}

// 推荐自播按进程只允许一次，正例与其他首页测试分开运行。
void main() {
  late HomeDisk disk;
  late _Settings settings;
  homeTest(
    '等待设置后先播每日一次，专辑迟到、重试、下拉及重建不重播',
    (home) async {
      final first = Completer<http.Response>();
      home.albumResponses[1] = first.future;
      await home.mount();
      await home.pumpUntil(() => find.byTooltip('播放全部').evaluate().isNotEmpty);
      expect(home.rig.player.autoPlayOnStartupEnabled, isFalse);
      home.expectSilent();
      settings.ready.complete();
      await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
      expect(home.rig.player.autoPlayOnStartupEnabled, isTrue);
      expect(first.isCompleted, isFalse);
      expect(disk.writes, isEmpty);
      home.expectPlayback();
      first.complete(denied());
      await home.retry();
      await home.pumpUntil(() => disk.writes.length == 1);
      expect((home.daily, home.albums), (1, 2));
      home.expectPlayback();
      await home.rig.handler.pause();
      home.dailyResponses[2] = dailySongs('B');
      await home.refresh();
      await home.pumpUntil(() => disk.writes.length == 2);
      expect(
        jsonDecode(disk.raw!)['payload']['daily']['songs'].single['hash'],
        'HB',
      );
      await home.unmount();
      // 新控制器仍允许自启，排除旧控制器的暂停和请求序号对进程一次的干扰。
      final next = PlaybackRig(home.api);
      try {
        await next.player.settingsRestored;
        expect(next.player.autoPlayOnStartupEnabled, isTrue);
        expect(next.player.canStartAutomatically, isTrue);
        await home.mount(next);
        await home.tester.pump();
        await home.tester.pump(const Duration(milliseconds: 400));
        expect(find.text('B'), findsWidgets);
        expect((home.daily, home.albums), (2, 3));
        expect(next.handler.publishedSong, isNull);
        expect(next.audio.playCallCount, 0);
        home.expectPlayback(playing: false);
      } finally {
        await home.unmount();
        await next.dispose();
      }
    },
    store: () => disk = HomeDisk(),
    beforePlayer: (home) {
      disk.raw = home.oldCache;
      disk.first.complete();
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = settings = _Settings();
    },
  );

  homeTest(
    '初始未播放进入识曲占用时拦截延迟首页自启，释放后可正常自启',
    (home) async {
      await home.mount();
      await home.pumpUntil(() => find.byTooltip('播放全部').evaluate().isNotEmpty);

      expect(await home.rig.player.suspendForRecognition(), isFalse);
      expect(home.rig.player.isRecognitionActive, isTrue);
      settings.ready.complete();
      await home.tester.pump(const Duration(milliseconds: 600));
      home.expectSilent();

      await home.rig.player.resumeAfterRecognition(shouldResume: true);
      expect(home.rig.player.isRecognitionActive, isFalse);
      home.dailyResponses[2] = dailySongs('B');
      await home.refresh();
      await home.pumpUntil(() => home.rig.audio.playCallCount == 1);
      home.expectPlayback(hash: 'HB');
    },
    store: () => disk = HomeDisk(),
    beforePlayer: (home) {
      disk.raw = home.oldCache;
      disk.first.complete();
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = settings = _Settings();
    },
  );
}
