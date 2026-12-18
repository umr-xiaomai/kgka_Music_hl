import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/ui/widgets/toast.dart';

void main() {
  for (final timing in ['首帧前', '已显示', '后台完成', '后台替换']) {
    testWidgets('批量下载提示不残留：$timing', (tester) async {
      const text = '已加入下载队列 53 首';
      final change = tester.binding.handleAppLifecycleStateChanged;
      change(AppLifecycleState.resumed);
      await tester.pumpWidget(
        MaterialApp(navigatorKey: Toast.navigatorKey, home: const Scaffold()),
      );
      if (timing != '后台完成') Toast.success(text);
      if (timing == '已显示' || timing == '后台替换') {
        await tester.pumpAndSettle();
        expect(find.text(text), findsOneWidget);
      }
      change(AppLifecycleState.inactive);
      change(AppLifecycleState.hidden);
      change(AppLifecycleState.paused);
      if (timing.startsWith('后台')) Toast.success(text);
      await tester.pump(const Duration(seconds: 6));
      change(AppLifecycleState.hidden);
      change(AppLifecycleState.inactive);
      change(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text(text), findsNothing);
    });
  }
  testWidgets('旧提示的退场不能关闭新提示', (tester) async {
    await tester.pumpWidget(
      MaterialApp(navigatorKey: Toast.navigatorKey, home: const Scaffold()),
    );
    Toast.info('旧提示');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 1800));
    Toast.error('新提示');
    await tester.pumpAndSettle();
    expect(find.text('旧提示'), findsNothing);
    expect(find.text('新提示'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('新提示'), findsNothing);
  });
}
