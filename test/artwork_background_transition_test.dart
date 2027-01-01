import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放器背景的切歌交叉淡化。
///
/// 需求：切歌时新旧背景立即开始交叉淡化（与封面过渡同时起步，没有延迟保持期），
/// 总时长 300ms，按限步长 Ticker 推进以抵抗切歌瞬间的卡顿。
///
/// 验证的性质：
/// 1. 切歌后第一帧 t 仍为 0（新图尚未开始淡入），下一帧立刻开始增长（无保持期）；
/// 2. 过渡中途旧背景不透明度下降、新背景上升，300ms 左右走完后旧层释放；
/// 3. 单帧卡顿（500ms）不会让过渡直接跳到终点；
/// 4. 关闭过渡动画时即时切换，只剩一层。

Song _song(String hash) => Song(
  id: hash,
  title: '测试',
  artist: '测试',
  hash: hash,
  coverUrl: 'https://x/$hash.jpg',
  source: SongSource.netease,
);

/// 取所有 [Opacity] 的不透明度；顺序即绘制顺序（下层旧图在前）。
List<double> _opacities(WidgetTester tester) {
  return tester
      .widgetList<Opacity>(
        find.descendant(
          of: find.byType(ArtworkBackground),
          matching: find.byType(Opacity),
        ),
      )
      .map((o) => o.opacity)
      .toList();
}

Widget _host(Song song) => MaterialApp(
  home: Scaffold(body: ArtworkBackground(song: song)),
);

/// 每帧间隔。
const _frameMs = 17;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ThemeController();
  });

  /// 切歌并推进 [frames] 帧。
  Future<void> switchTo(
    WidgetTester tester, {
    required int frames,
    Duration frameInterval = const Duration(milliseconds: _frameMs),
  }) async {
    await tester.pumpWidget(_host(_song('A')));
    await tester.pump();
    await tester.pumpWidget(_host(_song('B')));
    for (var i = 0; i < frames; i++) {
      await tester.pump(frameInterval);
    }
  }

  group('切歌交叉淡化', () {
    testWidgets('切歌后下一帧就开始淡入，不存在延迟保持期', (tester) async {
      await switchTo(tester, frames: 2);

      final opacities = _opacities(tester);
      expect(opacities.length, 2, reason: '过渡期间应有新旧两层');
      expect(opacities.first, lessThan(1.0), reason: '旧背景已开始淡出');
      expect(opacities.first, greaterThan(0.0));
      expect(opacities.last, greaterThan(0.0), reason: '新背景已开始淡入');
      expect(opacities.last, lessThan(1.0));
      expect(
        opacities.first + opacities.last,
        closeTo(1.0, 1e-6),
        reason: '同一条时间轴：旧层 1-t、新层 t',
      );
    });

    testWidgets('过渡中途处于新旧叠加状态', (tester) async {
      await switchTo(tester, frames: 6);

      final opacities = _opacities(tester);
      expect(opacities.length, 2);
      expect(opacities.last, inExclusiveRange(0.0, 1.0));
      expect(opacities.first, inExclusiveRange(0.0, 1.0));
    });

    testWidgets('300ms 左右走完，旧层释放且新层完全不透明', (tester) async {
      // 300ms / 33ms 步长上限 ≈ 10 帧；给足 25 帧确保走完。
      await switchTo(tester, frames: 25);

      final opacities = _opacities(tester);
      expect(opacities.length, 1, reason: '过渡走完后旧层应释放');
      expect(opacities.single, 1.0, reason: '新背景最终必须完全不透明');
    });

    testWidgets('单帧卡顿不会把过渡直接跳到终点', (tester) async {
      // 一帧卡 500ms：封顶步长 33ms，t 只前进 33/300 的缓动进度，旧层仍在。
      await switchTo(
        tester,
        frames: 2,
        frameInterval: const Duration(milliseconds: 500),
      );

      final opacities = _opacities(tester);
      expect(opacities.length, 2, reason: '卡顿帧后旧层仍应存在');
      expect(opacities.last, greaterThan(0.0));
      expect(opacities.last, lessThan(0.8), reason: '卡顿不应吃掉过渡时长');
      expect(opacities.first, greaterThan(0.2));
    });
  });

  group('功能关闭', () {
    testWidgets('关闭过渡动画时立即切换，只剩一层', (tester) async {
      await ThemeController.instance.setCoverCrossfadeEnabled(false);

      await switchTo(tester, frames: 1);

      final opacities = _opacities(tester);
      expect(opacities.length, 1, reason: '功能关闭时即时切换，不留旧层');
      expect(opacities.single, 1.0);
    });
  });
}
