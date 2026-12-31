import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_lyric/core/lyric_model.dart' as flm;
import 'package:flutter_lyric/flutter_lyric.dart' as fl;
import 'package:flutter_lyric/render/lyric_painter.dart' show LyricPainter;
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/ui/widgets/blurred_lyric_view.dart';

flm.LyricModel _model({int count = 20, bool translation = false}) {
  return flm.LyricModel(
    lines: List.generate(count, (i) {
      final start = Duration(seconds: i * 4);
      final text = i.isEven ? '第 $i 句歌词需要换行并且包含双语翻译' : '短句 $i';
      return flm.LyricLine(
        start: start,
        end: start + const Duration(seconds: 4),
        text: text,
        translation: translation && i % 3 == 0 ? 'Line $i' : null,
        words: [
          flm.LyricWord(
            text: text,
            start: start,
            end: start + const Duration(seconds: 4),
          ),
        ],
      );
    }),
  );
}

fl.LyricStyle _style() => fl.LyricStyles.default1.copyWith(
  textStyle: const TextStyle(fontSize: 19, color: Colors.white),
  activeStyle: const TextStyle(fontSize: 28, color: Colors.white),
);

Widget _host(
  fl.LyricController controller, {
  VoidCallback? onEmptyTap,
  fl.LyricStyle? style,
}) {
  return MaterialApp(
    home: Center(
      child: BlurredLyricView(
        controller: controller,
        width: 320,
        height: 560,
        playing: false,
        onEmptyTap: onEmptyTap,
        style: style ?? _style(),
      ),
    ),
  );
}

void main() {
  testWidgets('点歌词文字跳转、点右侧空白不误跳', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    final tapped = <int>[];
    controller.registerEvent(fl.LyricEvent.tapLine, (index) {
      if (index is int) tapped.add(index);
    });
    var emptyTaps = 0;
    await tester.pumpWidget(_host(controller, onEmptyTap: () => emptyTaps++));
    await tester.pumpAndSettle();
    controller.setProgress(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    final rect = tester.getRect(find.byType(BlurredLyricView));
    // Right blank beside the short active area: no seek, empty tap.
    await tester.tapAt(Offset(rect.right - 12, rect.top + rect.height * 0.43));
    await tester.pumpAndSettle();
    expect(tapped, isEmpty);
    expect(emptyTaps, 1);

    // On the glyphs at the left: seeks to that line.
    await tester.tapAt(Offset(rect.left + 48, rect.top + rect.height * 0.43));
    await tester.pumpAndSettle();
    expect(tapped, hasLength(1));
    expect(emptyTaps, 1);
  });

  // 远处普通行与升级为完整行后行高一致，不再出现 106 -> 60 的跳变。
  testWidgets('普通行升级为完整行后行高不变', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model(count: 360, translation: true));
    await tester.pumpWidget(_host(controller));
    await tester.pumpAndSettle();

    LyricPainter painter() => tester
        .widgetList<CustomPaint>(
          find.descendant(
            of: find.byType(BlurredLyricView),
            matching: find.byType(CustomPaint),
          ),
        )
        .map((w) => w.painter)
        .whereType<LyricPainter>()
        .single;

    final layout = painter().layout;
    final distantHeight = layout.getLineHeight(false, 348);
    expect(layout.metrics[348].translationHeight, greaterThan(0));
    expect(distantHeight, greaterThan(layout.metrics[348].height));

    controller.setProgress(const Duration(seconds: 348 * 4 + 1));
    await tester.pumpAndSettle();
    expect(controller.activeIndexNotifiter.value, 348);
    expect(
      painter().layout.getLineHeight(false, 348),
      closeTo(distantHeight, 0.01),
    );
  });

  testWidgets('换句波浪动画期间动画行命中动画位图缓存，不挤占稳态缓存', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model(translation: true));
    var hits = 0;
    var creates = 0;
    BlurredLyricView.debugOnBlurCacheHit = () => hits++;
    BlurredLyricView.debugOnBlurCacheCreate = () => creates++;
    addTearDown(() {
      BlurredLyricView.debugOnBlurCacheHit = null;
      BlurredLyricView.debugOnBlurCacheCreate = null;
    });
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      scrollDuration: const Duration(milliseconds: 480),
    );
    await tester.pumpWidget(_host(controller, style: style));
    await tester.pumpAndSettle();
    controller.setProgress(const Duration(seconds: 17));
    await tester.pumpAndSettle();

    hits = 0;
    creates = 0;
    // Sequential switch: animated sigmas are quantized to 0.1 steps in
    // their own LRU, so repeated lookups hit a cached bitmap instead of
    // re-running a saveLayer blur every frame.
    controller.setProgress(const Duration(seconds: 21));
    for (var frame = 0; frame < 10; frame++) {
      await tester.pump(const Duration(milliseconds: 32));
    }
    expect(controller.activeIndexNotifiter.value, 5);
    // Real hit-rate assertion: during the wave most lookups must be
    // served by the cache (0.05 steps used to miss nearly every frame).
    expect(hits, greaterThan(creates * 2));
    expect(creates, greaterThan(0));
    // Once the wave settles, steady lines keep using the cache.
    await tester.pumpAndSettle();
    expect(hits, greaterThan(creates * 2));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('非动画模式下非当前行也按缩放比绘制', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    final style = _style().copyWith(
      enableSwitchAnimation: false,
      fadeRange: fl.FadeRange(top: 0, bottom: 0),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: BlurredLyricView(
            controller: controller,
            width: 320,
            height: 560,
            playing: false,
            maxBlurSigma: 0,
            style: style,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    controller.setProgress(const Duration(seconds: 12));
    await tester.pumpAndSettle();

    final ratio = 19.0 / 28.0;
    var sawScaledLine = false;
    for (final w in tester.widgetList<CustomPaint>(find.byType(CustomPaint))) {
      final p = w.painter;
      if (p == null) continue;
      final canvas = TestRecordingCanvas();
      p.paint(canvas, w.size);
      final scales = [
        for (final inv in canvas.invocations)
          if (inv.invocation.memberName == #scale)
            (inv.invocation.positionalArguments.first as num).toDouble(),
      ];
      for (final s in scales) {
        // 只允许当前行（1.0）或普通行（ratio）两种缩放。
        expect(
          s == 1.0 || (s - ratio).abs() < 1e-3,
          isTrue,
          reason: 'scale=$s',
        );
        if ((s - ratio).abs() < 1e-3) sawScaledLine = true;
      }
    }
    expect(sawScaledLine, isTrue, reason: '非当前行应按 ratio 缩放绘制');
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('挂载时当前行已就位或歌词重载后，第一次换句也走波浪', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    // 挂载前当前行已经就位（比如进入歌词页前已播到第 4 句）。
    controller.setProgress(const Duration(seconds: 16));
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      scrollDuration: const Duration(milliseconds: 480),
    );
    await tester.pumpWidget(_host(controller, style: style));
    await tester.pumpAndSettle();

    bool waveStarted() {
      for (final w in tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byType(BlurredLyricView),
          matching: find.byType(CustomPaint),
        ),
      )) {
        final p = w.painter;
        if (p == null) continue;
        if (p.runtimeType.toString().contains('StaticBlurred')) {
          final wp = (p as dynamic).waveParams as dynamic;
          final ss = (p as dynamic).switchState as dynamic;
          if (wp != null &&
              ss.exitIndex == wp.exitIndex &&
              ss.enterIndex == controller.activeIndexNotifiter.value) {
            return true;
          }
        }
      }
      return false;
    }

    Future<void> expectWaveSwitch(Duration from, Duration to) async {
      controller.setProgress(from);
      await tester.pumpAndSettle();
      controller.setProgress(to);
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        waveStarted(),
        isTrue,
        reason: '这次换句应走波浪编排，且离场行索引与波浪一致（模糊/缩小编排生效）',
      );
      await tester.pumpAndSettle();
    }

    await expectWaveSwitch(
      const Duration(seconds: 16),
      const Duration(seconds: 20),
    );

    // 模拟切歌/重载歌词：activeIndex 前后不变（不触发回调）。
    controller.loadLyricModel(_model());
    await tester.pump();
    await expectWaveSwitch(
      const Duration(seconds: 20),
      const Duration(seconds: 24),
    );
  });

  testWidgets('换句过程中离场行模糊单调不减，普通行模糊不跳档', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 16)); // index 4
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      scrollDuration: const Duration(milliseconds: 500),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: BlurredLyricView(
            controller: controller,
            width: 360,
            height: 640,
            playing: true,
            blurStep: 1.2,
            maxBlurSigma: 3.4,
            style: style,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final history = <int, List<double>>{};
    var frame = <int, double>{};
    BlurredLyricView.debugOnBlurSigma = (index, sigma) {
      frame[index] = sigma;
    };
    addTearDown(() => BlurredLyricView.debugOnBlurSigma = null);

    controller.setProgress(const Duration(seconds: 20)); // index 4 -> 5
    for (var f = 0; f < 70; f++) {
      frame = <int, double>{};
      await tester.pump(const Duration(milliseconds: 16));
      frame.forEach((index, sigma) {
        history.putIfAbsent(index, () => <double>[]).add(sigma);
      });
    }

    // 离场行（旧当前行 4）：换句全程模糊应单调上升，结束后稳在相邻行模糊 1.2，
    // 不允许中途突然回落（旧代码在 exitShrink=1 时从 1.2 掉到 ~0.6）。
    final exitSigmas = history[4]!;
    expect(exitSigmas, isNotEmpty);
    for (var i = 1; i < exitSigmas.length; i++) {
      expect(
        exitSigmas[i],
        greaterThanOrEqualTo(exitSigmas[i - 1] - 1e-3),
        reason: '离场行第 $i 帧模糊回落: $exitSigmas',
      );
    }
    expect(exitSigmas.last, closeTo(1.2, 0.05));

    // 普通行：相邻帧实际绘制的 sigma 步进不能超过 0.15（0.1 量化的一档），
    // 不允许 0 -> 0.5 的粗跳档或缓存/实时混用导致的忽大忽小。
    for (final entry in history.entries) {
      if (entry.key == 4) continue; // 离场行走精确实时路径，单独验过
      final list = entry.value;
      for (var i = 1; i < list.length; i++) {
        expect(
          (list[i] - list[i - 1]).abs(),
          lessThanOrEqualTo(0.15),
          reason: '第 ${entry.key} 行第 $i 帧模糊跳档: ${list[i - 1]} -> ${list[i]}',
        );
      }
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('挂载时当前行已就位、尚未换句时也按放大尺寸绘制', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    // 模拟进入歌词页前当前行已同步为第 4 句（不触发挂载后的变化回调）。
    controller.setProgress(const Duration(seconds: 16));
    final style = _style().copyWith(enableSwitchAnimation: true);
    await tester.pumpWidget(_host(controller, style: style));
    await tester.pumpAndSettle();

    final ratio = style.textStyle.fontSize! / style.activeStyle.fontSize!;
    var sawFullScaleActive = false;
    var sawShrunkActive = false;
    for (final w in tester.widgetList<CustomPaint>(find.byType(CustomPaint))) {
      final p = w.painter;
      if (p == null) continue;
      if (!p.runtimeType.toString().contains('ActiveLyric')) continue;
      final ss = (p as dynamic).switchState as dynamic;
      expect(ss.enterIndex, 4, reason: '稳定态 switchState.enterIndex 应等于当前行 4');
      final canvas = TestRecordingCanvas();
      p.paint(canvas, w.size);
      final scales = [
        for (final inv in canvas.invocations)
          if (inv.invocation.memberName == #scale)
            (inv.invocation.positionalArguments.first as num).toDouble(),
      ];
      if (scales.any((s) => (s - 1.0).abs() < 1e-3)) sawFullScaleActive = true;
      if (scales.any((s) => (s - ratio).abs() < 1e-3)) sawShrunkActive = true;
    }
    expect(sawShrunkActive, isFalse, reason: '当前行不应被按普通行比例缩小绘制');
    expect(sawFullScaleActive, isTrue, reason: '当前行应按 1.0 放大尺寸绘制');
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  bool hasWave(CustomPaint w) {
    final p = w.painter;
    if (p == null || !p.runtimeType.toString().contains('StaticBlurred')) {
      return false;
    }
    return (p as dynamic).waveParams != null;
  }

  Iterable<CustomPaint> viewPaints(WidgetTester tester) =>
      tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byType(BlurredLyricView),
          matching: find.byType(CustomPaint),
        ),
      );

  testWidgets('切歌（新曲行号不同）不误触发波浪，随后第一次换句仍走波浪', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 16)); // index 4
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      scrollDuration: const Duration(milliseconds: 480),
    );
    await tester.pumpWidget(_host(controller, style: style));
    await tester.pumpAndSettle();

    bool waveActive() => viewPaints(tester).any(hasWave);

    // 切歌：新模型行距 10s，loadLyricModel 用旧进度 16s 映射到 index 1（≠ 旧行 4）。
    controller.loadLyricModel(
      flm.LyricModel(
        lines: List.generate(30, (i) {
          final start = Duration(seconds: i * 10);
          return flm.LyricLine(
            start: start,
            end: start + const Duration(seconds: 10),
            text: '新歌第 $i 句',
          );
        }),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(controller.activeIndexNotifiter.value, isNot(4));
    expect(waveActive(), isFalse, reason: '切歌/重载歌词后的同步索引变化不应触发换句波浪');

    // 随后真实进度推进到下一行：应正常走波浪。
    await tester.pumpAndSettle();
    final index = controller.activeIndexNotifiter.value;
    controller.setProgress(Duration(seconds: (index + 1) * 10));
    await tester.pump(const Duration(milliseconds: 16));
    expect(waveActive(), isTrue, reason: '切歌抑制解除后，下一次自然换句应正常走波浪');
    await tester.pumpAndSettle();
  });

  testWidgets('取消波浪（拖动浏览）后 painter 不残留旧 waveParams', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 16));
    final style = _style().copyWith(enableSwitchAnimation: true);
    await tester.pumpWidget(_host(controller, style: style));
    await tester.pumpAndSettle();

    controller.setProgress(const Duration(seconds: 20));
    await tester.pump(const Duration(milliseconds: 300));
    expect(viewPaints(tester).any(hasWave), isTrue, reason: '换句后波浪应已启动');

    final center = tester.getCenter(find.byType(BlurredLyricView));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      viewPaints(tester).any(hasWave),
      isFalse,
      reason: '拖动取消波浪后 painter 必须立即丢弃 waveParams，不能冻结行间距偏移',
    );
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('波浪中途改变视口高度，结束后当前行仍落在锚点目标偏移', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 16));
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      anchorPosition: 0.43,
      scrollDuration: const Duration(milliseconds: 500),
      fadeRange: fl.FadeRange(top: 0, bottom: 0),
    );
    var height = 600.0;
    Widget build() => MaterialApp(
      home: Center(
        child: BlurredLyricView(
          controller: controller,
          width: 360,
          height: height,
          playing: false,
          style: style,
        ),
      ),
    );
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();

    controller.setProgress(const Duration(seconds: 20));
    await tester.pump(const Duration(milliseconds: 300));
    height = 420;
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();

    final state = tester.state(find.byType(BlurredLyricView)) as dynamic;
    final scrollY = (state.scrollY as num).toDouble();
    final target = (state.calcActiveLineOffsetY() as num).toDouble();
    expect(scrollY, closeTo(target, 2.0), reason: '波浪结束后应按最终布局对齐锚点');
  });

  testWidgets('点按跳转等待 seek 期间用户拖动浏览，seek 落地不抢滚动', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model(count: 40));
    controller.setProgress(const Duration(seconds: 40)); // index 10
    var tapPending = false;
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      fadeRange: fl.FadeRange(top: 0, bottom: 0),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: BlurredLyricView(
            controller: controller,
            width: 360,
            height: 600,
            playing: false,
            style: style,
            isTapJumpPending: () => tapPending,
            onTapJumpConsumed: () => tapPending = false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    double readScrollY() {
      for (final w in viewPaints(tester)) {
        final p = w.painter;
        if (p != null && p.runtimeType.toString().contains('StaticBlurred')) {
          return ((p as dynamic).scrollYListenable.value as num).toDouble();
        }
      }
      throw StateError('no static painter');
    }

    tapPending = true;
    controller.stopSelection();
    final center = tester.getCenter(find.byType(BlurredLyricView));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.moveBy(const Offset(0, -120));
    await tester.pump(const Duration(milliseconds: 32));
    final afterDrag = readScrollY();
    expect(controller.isSelectingNotifier.value, isTrue);

    // seek 在拖动过程中落地：不应启动 tapJump 波浪把视口拉走。
    controller.setProgress(const Duration(seconds: 80));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(controller.isSelectingNotifier.value, isTrue);
    expect(tapPending, isFalse);
    expect(viewPaints(tester).any(hasWave), isFalse);
    expect(readScrollY(), closeTo(afterDrag, 5.0));

    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('重载歌词不提前消耗 snap，真正同步落位不走波浪', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model(count: 30));
    controller.setProgress(const Duration(seconds: 16));
    var snap = false;
    final style = _style().copyWith(enableSwitchAnimation: true);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: BlurredLyricView(
            controller: controller,
            width: 360,
            height: 600,
            playing: false,
            style: style,
            isSnapPending: () => snap,
            onSnapConsumed: () => snap = false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 与修复后的 _LyricViewportState 顺序一致：先重载歌词，再 markSnap -> 同步 -> clearSnap。
    controller.loadLyricModel(
      flm.LyricModel(
        lines: List.generate(30, (i) {
          final start = Duration(seconds: i * 10);
          return flm.LyricLine(
            start: start,
            end: start + const Duration(seconds: 10),
            text: '新歌第 $i 句',
          );
        }),
      ),
    );
    expect(snap, isFalse);
    snap = true;
    controller.setProgress(const Duration(seconds: 35));
    await tester.pump(const Duration(milliseconds: 32));
    expect(snap, isFalse, reason: 'snap 应由最终同步落位消费');
    expect(viewPaints(tester).any(hasWave), isFalse, reason: '落位不应触发换句波浪');
    expect(controller.activeIndexNotifiter.value, 3);
    await tester.pumpAndSettle();
  });

  testWidgets('maxBlurSigma 为 0 时换句活动层不做模糊', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 16));
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      fadeRange: fl.FadeRange(top: 0, bottom: 0),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: BlurredLyricView(
            controller: controller,
            width: 640,
            height: 360,
            playing: false,
            maxBlurSigma: 0, // 故意不传 blurStep（默认非 0），验证 maxBlurSigma 兜底
            style: style,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    controller.setProgress(const Duration(seconds: 20));
    await tester.pump(const Duration(milliseconds: 80));
    var sawBlurLayer = false;
    for (final w in viewPaints(tester)) {
      final p = w.painter;
      if (p == null || !p.runtimeType.toString().contains('ActiveLyric')) {
        continue;
      }
      final canvas = TestRecordingCanvas();
      p.paint(canvas, w.size);
      for (final inv in canvas.invocations) {
        if (inv.invocation.memberName == #saveLayer) {
          final args = inv.invocation.positionalArguments;
          final paint = args.length > 1 ? args[1] : null;
          if (paint is Paint && paint.imageFilter != null) {
            sawBlurLayer = true;
          }
        }
      }
    }
    expect(
      sawBlurLayer,
      isFalse,
      reason: 'maxBlurSigma=0 时不应对活动行做模糊 saveLayer',
    );
    await tester.pumpAndSettle();
  });

  testWidgets('非动画模式下旧当前行离开当前句后回到普通颜色', (tester) async {
    flm.LyricModel model() => flm.LyricModel(
      lines: List.generate(12, (i) {
        final start = Duration(seconds: i * 4);
        return flm.LyricLine(
          start: start,
          end: start + const Duration(seconds: 4),
          text: 'MMMM',
          words: [
            flm.LyricWord(
              text: 'MMMM',
              start: start,
              end: start + const Duration(seconds: 4),
            ),
          ],
        );
      }),
    );

    Future<int> countRedPixels({required int mountIndex, int? switchTo}) async {
      final controller = fl.LyricController();
      controller.loadLyricModel(model());
      controller.setProgress(Duration(seconds: mountIndex * 4 + 1));
      final style = fl.LyricStyles.default1.copyWith(
        textStyle: const TextStyle(fontSize: 19, color: Color(0xFF00FF00)),
        activeStyle: const TextStyle(fontSize: 28, color: Color(0xFFFF0000)),
        enableSwitchAnimation: false,
        fadeRange: fl.FadeRange(top: 0, bottom: 0),
        scrollDuration: const Duration(milliseconds: 100),
      );
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: RepaintBoundary(
              key: key,
              child: Container(
                color: const Color(0xFF000000),
                child: BlurredLyricView(
                  controller: controller,
                  width: 400,
                  height: 600,
                  playing: false,
                  maxBlurSigma: 0,
                  style: style,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (switchTo != null) {
        controller.setProgress(Duration(seconds: switchTo * 4 + 1));
        await tester.pumpAndSettle();
      }
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      var red = 0;
      await tester.runAsync(() async {
        final img = await boundary.toImage(pixelRatio: 1.0);
        final data = (await img.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        for (var i = 0; i < data.lengthInBytes; i += 4) {
          final r = data.getUint8(i);
          final g = data.getUint8(i + 1);
          final b = data.getUint8(i + 2);
          if (r > 200 && g < 80 && b < 80) red++;
        }
        img.dispose();
      });
      controller.dispose();
      return red;
    }

    final switchedRed = await countRedPixels(mountIndex: 4, switchTo: 5);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    final freshRed = await countRedPixels(mountIndex: 5);

    expect(
      switchedRed,
      lessThan(freshRed * 1.2),
      reason: '非动画模式下旧当前行不应保留高亮色（switched=$switchedRed, fresh=$freshRed）',
    );
  });

  testWidgets('切歌落位后当前句立即放大清晰（不播 mixin 缩小模糊动画）', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 80)); // index 20
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      switchEnterDuration: const Duration(milliseconds: 460),
      switchExitDuration: const Duration(milliseconds: 500),
      scrollDuration: const Duration(milliseconds: 500),
      fadeRange: fl.FadeRange(top: 0, bottom: 0),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: BlurredLyricView(
            controller: controller,
            width: 360,
            height: 600,
            playing: false,
            maxBlurSigma: 3.4,
            blurStep: 1.2,
            style: style,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    controller.loadLyricModel(
      flm.LyricModel(
        lines: List.generate(30, (i) {
          final start = Duration(seconds: i * 10);
          return flm.LyricLine(
            start: start,
            end: start + const Duration(seconds: 10),
            text: '新歌第 $i 句',
          );
        }),
      ),
    );
    controller.setProgress(const Duration(seconds: 35)); // 落位到 index 3
    await tester.pump(const Duration(milliseconds: 80));

    var hasBlur = false;
    var sawShrunkActive = false;
    for (final w in viewPaints(tester)) {
      final p = w.painter;
      if (p == null || !p.runtimeType.toString().contains('ActiveLyric')) {
        continue;
      }
      final canvas = TestRecordingCanvas();
      p.paint(canvas, w.size);
      for (final inv in canvas.invocations) {
        if (inv.invocation.memberName == #scale) {
          final s = (inv.invocation.positionalArguments.first as num)
              .toDouble();
          if ((s - 1.0).abs() > 0.01) sawShrunkActive = true;
        } else if (inv.invocation.memberName == #saveLayer) {
          final args = inv.invocation.positionalArguments;
          final paint = args.length > 1 ? args[1] : null;
          if (paint is Paint && paint.imageFilter != null) hasBlur = true;
        }
      }
    }
    expect(hasBlur, isFalse, reason: '切歌落位后当前句不应带进场模糊');
    expect(
      sawShrunkActive,
      isFalse,
      reason: '切歌落位后当前句应立即 1.0 放大，不能按 ratio 缩小再长大',
    );
    expect(viewPaints(tester).any(hasWave), isFalse, reason: '切歌落位不应触发波浪');

    // 落位稳定后下一次自然换句仍正常走波浪。
    await tester.pumpAndSettle();
    controller.setProgress(const Duration(seconds: 45)); // index 3 -> 4
    await tester.pump(const Duration(milliseconds: 16));
    expect(viewPaints(tester).any(hasWave), isTrue);
    await tester.pumpAndSettle();
  });

  testWidgets('视口高度变化当帧即使用新高度布局绘制（不晚一帧）', (tester) async {
    final controller = fl.LyricController();
    addTearDown(controller.dispose);
    controller.loadLyricModel(_model());
    controller.setProgress(const Duration(seconds: 40));
    final style = _style().copyWith(
      enableSwitchAnimation: true,
      anchorPosition: 0.43,
      fadeRange: fl.FadeRange(top: 0, bottom: 0),
    );
    var height = 600.0;
    Widget build() => MaterialApp(
      home: Center(
        child: BlurredLyricView(
          controller: controller,
          width: 360,
          height: height,
          playing: false,
          style: style,
        ),
      ),
    );
    await tester.pumpWidget(build());
    await tester.pumpAndSettle();

    height = 500;
    await tester.pumpWidget(build());
    // 此时尚未执行下一次 pump：pumpWidget 返回即代表本帧已完成绘制（postFrame
    // 虽已修改 state.layout 字段，但本帧 paint 使用的 painter 仍是旧引用）。
    for (final cp in tester.widgetList<CustomPaint>(
      find.descendant(
        of: find.byType(BlurredLyricView),
        matching: find.byType(CustomPaint),
      ),
    )) {
      final p = cp.painter as dynamic;
      expect(
        (p.layout.viewSize as Size).height,
        closeTo(500, 0.01),
        reason: '高度变化当帧 painter 就应使用新高度布局（cp.size=${cp.size}）',
      );
      expect(cp.size.height, closeTo(500, 0.01));
    }
    await tester.pumpAndSettle();

    final state = tester.state(find.byType(BlurredLyricView)) as dynamic;
    final scrollY = (state.scrollY as num).toDouble();
    final target = (state.calcActiveLineOffsetY() as num).toDouble();
    expect(scrollY, closeTo(target, 2.0));
  });
}
