import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/widgets/settings_tiles.dart';
import 'package:kgka_music_hl/ui/widgets/song_action_sheets.dart';

const _song = Song(
  id: '1',
  title: '只有你',
  artist: '许嵩',
  hash: 'HASH_ONLY_YOU',
  albumName: '不如吃茶去',
);

Future<void> _openSheet(
  WidgetTester tester, {
  required List<SongSheetAction> actions,
  Size size = const Size(360, 784),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  ThemeController();
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => showSongActionSheet(
                context: context,
                song: _song,
                actions: actions,
              ),
              child: const Text('打开菜单'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开菜单'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('播放页操作菜单使用统一的设置卡片与图标样式', (tester) async {
    var speedTapped = 0;
    var detailTapped = 0;
    final actions = [
      SongSheetAction(
        icon: Icons.speed_rounded,
        title: '倍速',
        subtitle: '1x',
        isGrid: true,
        onTap: () => speedTapped++,
      ),
      SongSheetAction(
        icon: Icons.high_quality_rounded,
        title: '音质',
        subtitle: 'FLAC',
        isGrid: true,
        onTap: () {},
      ),
      SongSheetAction(
        icon: Icons.bedtime_rounded,
        title: '定时',
        isGrid: true,
        onTap: () {},
      ),
      SongSheetAction(
        icon: Icons.info_outline_rounded,
        title: '详细信息',
        subtitle: '专辑、发行年份、时长、音源',
        onTap: () => detailTapped++,
      ),
      SongSheetAction(
        icon: Icons.delete_outline_rounded,
        title: '移除下载',
        subtitle: '仅删除本地文件',
        danger: true,
        onTap: () {},
      ),
    ];

    await _openSheet(tester, actions: actions);

    expect(find.text('只有你'), findsOneWidget);
    expect(find.text('许嵩'), findsOneWidget);
    expect(find.byTooltip('分享歌曲'), findsOneWidget);
    expect(find.text('倍速'), findsOneWidget);
    expect(find.text('1x'), findsOneWidget);
    expect(find.text('详细信息'), findsOneWidget);
    // 网格与列表操作共用同一套图标容器；列表操作走设置页同款卡片。
    expect(find.byType(SettingsIcon), findsNWidgets(actions.length));
    expect(find.byType(SettingsCard), findsOneWidget);
    expect(find.byType(SettingsTile), findsNWidgets(2));
    expect(find.byType(SettingsDivider), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('倍速'));
    await tester.pumpAndSettle();
    expect(speedTapped, 1);

    await tester.tap(find.text('打开菜单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('详细信息'));
    await tester.pumpAndSettle();
    expect(detailTapped, 1);
  });

  testWidgets('矮屏上更多操作菜单可滚动并点到末尾条目', (tester) async {
    var lastTapped = 0;
    final actions = [
      for (var i = 0; i < 6; i++)
        SongSheetAction(
          icon: Icons.auto_awesome_rounded,
          title: '操作$i',
          isGrid: true,
          onTap: () {},
        ),
      for (var i = 0; i < 5; i++)
        SongSheetAction(
          icon: Icons.info_outline_rounded,
          title: '条目$i',
          subtitle: '说明$i',
          onTap: () {},
        ),
      SongSheetAction(
        icon: Icons.sports_esports_outlined,
        title: '最后一项',
        onTap: () => lastTapped++,
      ),
    ];

    await _openSheet(tester, actions: actions, size: const Size(360, 640));

    await tester.scrollUntilVisible(
      find.text('最后一项'),
      160,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('最后一项'));
    await tester.pumpAndSettle();
    expect(lastTapped, 1);
    expect(tester.takeException(), isNull);
  });
}
