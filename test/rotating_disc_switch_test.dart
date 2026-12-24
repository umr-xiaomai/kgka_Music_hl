import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/widgets/crossfade_artwork.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 车机横屏大唱盘的切歌角度衔接。
///
/// 需求：**切歌时旧封面继续旋转着淡出，同时过渡到「已重置角度」的新封面**。
///
/// 结构上外层只有一个旋转 Transform（包住整个唱盘），切歌时又会复位到 0 度，
/// 新旧两层无法各用一个 Transform。做法是让旧层额外带一个**常量偏移**
/// （复位前的角度）：两层角速度相同，角度差恒定，所以一个数就够。
///
/// 这里验证的正是「旧层没有停住」—— 它带着偏移继续转，而不是冻在原地。

Song _song(String hash) => Song(
  id: hash,
  title: '测试',
  artist: '测试',
  hash: hash,
  coverUrl: 'https://x/$hash.jpg',
  source: SongSource.netease,
);

/// 复刻 `_LandscapeArtworkShowcase` 的旋转结构。
///
/// 关键点：`AnimationController.value` 的 setter 会先 `stop()`，所以复位之后
/// **必须**重新 `repeat()`，否则唱盘会停在 0 度不再转。真实代码里由
/// `didUpdateWidget` 末尾的 `_syncRotation()` 负责。
class _RotatingDisc extends StatefulWidget {
  const _RotatingDisc({required this.song, required this.turnSeconds});

  final Song song;
  final double turnSeconds;

  @override
  State<_RotatingDisc> createState() => _RotatingDiscState();
}

class _RotatingDiscState extends State<_RotatingDisc>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotation;
  double _outgoingAngle = 0;

  @override
  void initState() {
    super.initState();
    _rotation = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: (widget.turnSeconds * 1000).round()),
    );
    _syncRotation();
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  void _syncRotation() {
    if (!_rotation.isAnimating) _rotation.repeat();
  }

  @override
  void didUpdateWidget(covariant _RotatingDisc oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.song.hash != widget.song.hash) {
      // 必须在复位**之前**读：这就是旧封面此刻所在的角度。
      _outgoingAngle = _rotation.value * math.pi * 2;
      _rotation.value = 0;
    }
    // value 的 setter 会 stop()，这里重新转起来。
    _syncRotation();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _rotation,
      builder: (context, child) => Transform.rotate(
        angle: _rotation.value * math.pi * 2,
        child: child,
      ),
      child: CrossfadeArtwork(
        song: widget.song,
        size: 100,
        borderRadius: 100,
        outgoingWrapper: (child) =>
            Transform.rotate(angle: _outgoingAngle, child: child),
      ),
    );
  }
}

double _angle(Transform t) {
  final m = t.transform;
  return math.atan2(m.entry(1, 0), m.entry(0, 0));
}

/// 过渡期间的两层：旧层（下层）与新层（上层）。
///
/// 外层 Transform 包在 `CrossfadeArtwork` 之外，所以只看它内部的 Stack。
List<Widget> _layers(WidgetTester tester) {
  final stack = tester.widget<Stack>(
    find.descendant(
      of: find.byType(CrossfadeArtwork),
      matching: find.byType(Stack),
    ),
  );
  return stack.children;
}

/// 某一层自身的偏移角（不含外层唱盘旋转）；没包 Transform 时返回 null。
double? _layerAngle(Widget layer) {
  if (layer is! Opacity) return null;
  final child = layer.child;
  if (child is! Transform) return null;
  return _angle(child);
}

/// 外层唱盘的 Transform。
Transform _outer(WidgetTester tester) => tester.widget<Transform>(
  find
      .ancestor(
        of: find.byType(CrossfadeArtwork),
        matching: find.byType(Transform),
      )
      .first,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ThemeController();
  });

  Widget host(Song song) => MaterialApp(
    home: Scaffold(body: _RotatingDisc(song: song, turnSeconds: 32)),
  );

  /// 先让旧歌转一会儿，再切歌并按帧推进过渡。
  Future<void> switchTo(
    WidgetTester tester, {
    required int spinFrames,
    required int transitionFrames,
  }) async {
    await tester.pumpWidget(host(_song('A')));
    for (var i = 0; i < spinFrames; i++) {
      await tester.pump(const Duration(milliseconds: 17));
    }
    await tester.pumpWidget(host(_song('B')));
    for (var i = 0; i < transitionFrames; i++) {
      await tester.pump(const Duration(milliseconds: 17));
    }
  }

  group('切歌角度衔接', () {
    testWidgets('旧层带常量偏移，新层不带', (tester) async {
      await switchTo(tester, spinFrames: 40, transitionFrames: 2);

      final layers = _layers(tester);
      expect(layers.length, 2, reason: '过渡期间应是新旧两层');

      final outgoing = _layerAngle(layers.first);
      expect(outgoing, isNotNull, reason: '旧层必须带偏移');
      expect(
        outgoing,
        greaterThan(0),
        reason: '偏移是复位前的角度，旧封面已经转过一段',
      );
      expect(
        _layerAngle(layers.last),
        isNull,
        reason: '新层不带偏移，从外层的 0 度开始',
      );
    });

    testWidgets('旧封面继续旋转着淡出，不是冻在原地', (tester) async {
      await switchTo(tester, spinFrames: 40, transitionFrames: 2);

      final outerBefore = _angle(_outer(tester));
      final offsetBefore = _layerAngle(_layers(tester).first)!;

      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 17));
      }

      final outerAfter = _angle(_outer(tester));
      final offsetAfter = _layerAngle(_layers(tester).first)!;

      expect(
        outerAfter,
        greaterThan(outerBefore),
        reason: '复位后外层唱盘必须继续转',
      );
      expect(
        offsetAfter,
        closeTo(offsetBefore, 1e-6),
        reason: '旧层偏移是常量，不随时间变化',
      );
      expect(
        outerAfter + offsetAfter,
        greaterThan(outerBefore + offsetBefore),
        reason: '合成角在增长 —— 旧封面是转着淡出',
      );
    });

    testWidgets('新封面从重置后的角度淡入', (tester) async {
      await switchTo(tester, spinFrames: 40, transitionFrames: 2);

      // 新层没有额外 Transform，它的朝向就是外层角度，且外层已复位过。
      expect(_layerAngle(_layers(tester).last), isNull);
      expect(
        _angle(_outer(tester)),
        lessThan(0.2),
        reason: '外层从 0 度重新起步，不会跳到复位前的大角度',
      );
    });

    testWidgets('过渡结束后旧层释放', (tester) async {
      await switchTo(tester, spinFrames: 40, transitionFrames: 60);

      expect(
        _layers(tester).length,
        1,
        reason: '动画走完后旧图应释放，不占显存',
      );
    });
  });
}
