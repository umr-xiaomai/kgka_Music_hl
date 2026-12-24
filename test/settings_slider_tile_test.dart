import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/ui/widgets/settings_tiles.dart';

/// SettingsSliderTile：数值型设置条目。
///
/// 锁住两条行为：
/// 1. 拖动过程中只更新本地显示，不触发 [onChanged]（不写盘、不全局重建）；
/// 2. 松手（onChangeEnd）时把最终值交给调用方。
void main() {
  Widget host({
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: SettingsSliderTile(
          icon: Icons.blur_on_rounded,
          title: '播放器背景模糊',
          subtitle: '仅播放页封面背景',
          value: value,
          min: 0,
          max: 80,
          step: 5,
          unit: 'px',
          onChanged: onChanged,
        ),
      ),
    );
  }

  testWidgets('显示初始值与单位', (tester) async {
    await tester.pumpWidget(host(value: 30, onChanged: (_) {}));

    expect(find.text('播放器背景模糊'), findsOneWidget);
    expect(find.text('仅播放页封面背景'), findsOneWidget);
    expect(find.text('30px'), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);
  });

  testWidgets('刻度数为 (max-min)/step = 16', (tester) async {
    await tester.pumpWidget(host(value: 30, onChanged: (_) {}));
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.divisions, 16);
    expect(slider.min, 0);
    expect(slider.max, 80);
  });

  testWidgets('拖动只改显示，松手才触发 onChanged', (tester) async {
    final changes = <double>[];
    await tester.pumpWidget(host(value: 30, onChanged: changes.add));

    // 按住滑块并向右拖动一段距离（不松手）。
    final slider = find.byType(Slider);
    final center = tester.getCenter(slider);
    final gesture = await tester.startGesture(center);
    await gesture.moveBy(const Offset(120, 0));
    await tester.pump();

    // 拖动中：onChanged 还没被调用，但显示值已经跟随变化。
    expect(changes, isEmpty, reason: '拖动过程中不应写盘/通知');
    expect(find.text('30px'), findsNothing, reason: '拖动时本地显示应跟随');

    await gesture.up();
    await tester.pump();

    expect(changes, hasLength(1), reason: '松手只触发一次');
    expect(changes.single, greaterThan(30));
    expect(changes.single % 5, 0, reason: '滑条离散刻度必须落在 5 的倍数上');
  });

  testWidgets('外部值变化时同步显示', (tester) async {
    await tester.pumpWidget(host(value: 30, onChanged: (_) {}));
    await tester.pumpWidget(host(value: 55, onChanged: (_) {}));
    expect(find.text('55px'), findsOneWidget);
  });

  testWidgets('超界外部值被夹到范围内', (tester) async {
    await tester.pumpWidget(host(value: 200, onChanged: (_) {}));
    expect(find.text('80px'), findsOneWidget);
  });

  testWidgets('自定义 valueLabel 优先于默认数值+单位', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsSliderTile(
            icon: Icons.blur_on_rounded,
            title: '模糊',
            value: 0,
            min: 0,
            max: 80,
            step: 5,
            unit: 'px',
            valueLabel: (v) => v == 0 ? '关闭' : '${v.round()}px',
            onChanged: (_) {},
          ),
        ),
      ),
    );
    expect(find.text('关闭'), findsOneWidget);
  });
}
