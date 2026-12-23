import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/widgets/crossfade_artwork.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 切歌时旧封面的角度衔接。
///
/// 背景：车机横屏的大唱盘把整个封面放进一个旋转的 Transform 里，切歌时又把
/// 旋转复位到 0 度，于是旧封面会先被拽回 0 度再开始淡出。`outgoingWrapper`
/// 让调用方把复位前的角度作为常量偏移套在旧层上。
///
/// 这里验证那个偏移的**适用边界**：只有切歌产生的过渡才该套，补取封面成功
/// 产生的过渡是同一首歌，新旧两层本该同角度，套偏移反而会让占位图错位。

Song _song({required String hash, String? coverUrl}) => Song(
  id: hash,
  title: '测试',
  artist: '测试',
  hash: hash,
  coverUrl: coverUrl,
  source: SongSource.netease,
);

/// 取出某一层的旋转角；没有包 Transform 时返回 null。
///
/// 旧封面在 Stack 的第一个子节点（淡出层）里，新封面在第二个（淡入层）。
double? _angleOf(Widget layer) {
  if (layer is! Opacity) return null;
  final child = layer.child;
  if (child is! Transform) return null;
  final m = child.transform;
  // Transform.rotate(angle) 生成的是纯 Z 轴旋转矩阵。
  return math.atan2(m.entry(1, 0), m.entry(0, 0));
}

Widget _host(Song song, {Widget Function(Widget)? outgoingWrapper}) =>
    MaterialApp(
      home: Scaffold(
        body: CrossfadeArtwork(
          song: song,
          size: 100,
          borderRadius: 100,
          outgoingWrapper: outgoingWrapper,
        ),
      ),
    );

Widget Function(Widget) _rotator(double angle) =>
    (child) => Transform.rotate(angle: angle, child: child);

List<Widget> _layers(WidgetTester tester) {
  final stack = tester.widget<Stack>(
    find.descendant(
      of: find.byType(CrossfadeArtwork),
      matching: find.byType(Stack),
    ),
  );
  return stack.children;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ThemeController();
  });

  /// 先渲染旧歌，再换成新歌并按帧推进过渡。
  ///
  /// [CrossfadeArtwork] 用限步长 Ticker，每帧最多推进 33ms；300ms 的过渡
  /// 要十几帧才能走完，所以这里按帧 pump。
  Future<void> switchTo(
    WidgetTester tester, {
    required Song from,
    required Song to,
    required int frames,
    Widget Function(Widget)? outgoingWrapper,
  }) async {
    await tester.pumpWidget(_host(from, outgoingWrapper: outgoingWrapper));
    await tester.pump();
    await tester.pumpWidget(_host(to, outgoingWrapper: outgoingWrapper));
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 17));
    }
  }

  group('切歌过渡套用偏移', () {
    testWidgets('旧层带偏移，新层不带', (tester) async {
      await switchTo(
        tester,
        from: _song(hash: 'A', coverUrl: 'https://x/a.jpg'),
        to: _song(hash: 'B', coverUrl: 'https://x/b.jpg'),
        frames: 2,
        outgoingWrapper: _rotator(1.0),
      );

      final layers = _layers(tester);
      expect(layers.length, 2, reason: '过渡期间应是新旧两层');
      expect(
        _angleOf(layers.first),
        closeTo(1.0, 1e-6),
        reason: '旧封面必须停在复位前的角度淡出',
      );
      expect(
        _angleOf(layers.last),
        isNull,
        reason: '新封面从 0 度淡入，不该带偏移',
      );
    });

    testWidgets('过渡结束后旧层释放，不再构建', (tester) async {
      await switchTo(
        tester,
        from: _song(hash: 'A', coverUrl: 'https://x/a.jpg'),
        to: _song(hash: 'B', coverUrl: 'https://x/b.jpg'),
        frames: 40,
        outgoingWrapper: _rotator(1.0),
      );

      expect(
        _layers(tester).length,
        1,
        reason: '动画走完后旧图应释放，不占显存',
      );
    });

    testWidgets('同一首歌重建不触发过渡，也不套偏移', (tester) async {
      final song = _song(hash: 'A', coverUrl: 'https://x/a.jpg');
      await tester.pumpWidget(_host(song, outgoingWrapper: _rotator(1.0)));
      await tester.pump();
      // 父组件重建：同一首歌再来一次。
      await tester.pumpWidget(_host(song, outgoingWrapper: _rotator(1.0)));
      await tester.pump(const Duration(milliseconds: 17));

      expect(
        _layers(tester).length,
        1,
        reason: '同一首歌反复重建不应产生旧层',
      );
    });
  });

  group('功能关闭时不套偏移', () {
    testWidgets('关闭过渡动画时旧层立即消失', (tester) async {
      await ThemeController.instance.setCoverCrossfadeEnabled(false);

      await switchTo(
        tester,
        from: _song(hash: 'A', coverUrl: 'https://x/a.jpg'),
        to: _song(hash: 'B', coverUrl: 'https://x/b.jpg'),
        frames: 2,
        outgoingWrapper: _rotator(1.0),
      );

      expect(
        _layers(tester).length,
        1,
        reason: '功能关闭时即时切换，不留旧层也没有偏移可谈',
      );
    });
  });

  group('不传 outgoingWrapper 时行为不变', () {
    testWidgets('旧层不带任何 Transform', (tester) async {
      await switchTo(
        tester,
        from: _song(hash: 'A', coverUrl: 'https://x/a.jpg'),
        to: _song(hash: 'B', coverUrl: 'https://x/b.jpg'),
        frames: 2,
      );

      final layers = _layers(tester);
      expect(layers.length, 2);
      expect(_angleOf(layers.first), isNull);
      expect(_angleOf(layers.last), isNull);
    });
  });
}
