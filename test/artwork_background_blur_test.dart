import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/pages/player_page.dart';
import 'package:kgka_music_hl/ui/widgets/baked_cover_image.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放器背景模糊：设置值如何换算成 BakedCoverImage 的烘焙参数。
///
/// 公式：烘焙图 sigma = 屏幕逻辑像素 × 烘焙尺寸 / 屏幕长边。
/// 有模糊时用 360 小图；0 时用 720 且不套模糊滤镜（否则放大会糊）。
Song _song(String hash) => Song(
  id: hash,
  title: '测试',
  artist: '测试',
  hash: hash,
  coverUrl: 'https://x/$hash.jpg',
  source: SongSource.netease,
);

Future<void> _pumpBackground(
  WidgetTester tester, {
  required double blur,
  Size size = const Size(400, 800),
}) async {
  SharedPreferences.setMockInitialValues({'theme.player_bg_blur': blur});
  final controller = ThemeController();
  await controller.load();
  tester.view.physicalSize = size * tester.view.devicePixelRatio;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: ArtworkBackground(song: _song('A'))),
    ),
  );
  await tester.pump();
}

BakedCoverImage _baked(WidgetTester tester) => tester.widget<BakedCoverImage>(
  find.descendant(
    of: find.byType(ArtworkBackground),
    matching: find.byType(BakedCoverImage),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('默认 30px：烘焙尺寸 360、sigma 按屏幕长边换算', (tester) async {
    await _pumpBackground(tester, blur: 30);

    final baked = _baked(tester);
    expect(baked.decodeWidth, 360);
    expect(baked.decodeHeight, 360);
    // 默认逻辑尺寸 800x600（长边 800）：30 * 360 / 800 = 13.5。
    expect(baked.blurSigma, closeTo(30 * 360 / 800, 0.0001));
    expect(baked.filterQuality, FilterQuality.low);
    expect(baked.colorFilter, isNotNull, reason: '去饱和滤镜保持不变');
  });

  testWidgets('桌面微调窗口时复用模糊参数', (tester) async {
    await _pumpBackground(tester, blur: 30);
    final before = _baked(tester).blurSigma;
    tester.view.physicalSize =
        const Size(400, 801) * tester.view.devicePixelRatio;
    await tester.pump();
    expect(_baked(tester).blurSigma, before);
    tester.view.physicalSize =
        const Size(400, 1000) * tester.view.devicePixelRatio;
    await tester.pump();
    expect(_baked(tester).blurSigma, lessThan(before));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('0px：不套模糊滤镜，保留 720 解码尺寸', (tester) async {
    await _pumpBackground(tester, blur: 0);

    final baked = _baked(tester);
    expect(baked.decodeWidth, 720);
    expect(baked.decodeHeight, 720);
    expect(baked.blurSigma, 0.0);
    expect(baked.filterQuality, FilterQuality.medium);
  });

  testWidgets('模糊值越大，烘焙 sigma 越大', (tester) async {
    await _pumpBackground(tester, blur: 10);
    final small = _baked(tester).blurSigma;

    await _pumpBackground(tester, blur: 60);
    final large = _baked(tester).blurSigma;

    expect(large, greaterThan(small));
    expect(large, closeTo(60 * 360 / 800, 0.0001));
  });

  testWidgets('设置页改滑块后背景重建并跟随新值', (tester) async {
    await _pumpBackground(tester, blur: 30);
    expect(_baked(tester).blurSigma, closeTo(30 * 360 / 800, 0.0001));

    // 与设置页滑块松手后相同：写入新值并 notifyListeners。
    await ThemeController.instance.setPlayerBackgroundBlur(60);
    await tester.pump();

    expect(_baked(tester).blurSigma, closeTo(60 * 360 / 800, 0.0001));
  });

  testWidgets('旧版关闭视觉特效的用户升级后默认不模糊（0）', (tester) async {
    SharedPreferences.setMockInitialValues({
      'theme.liquid_glass_enabled': false,
    });
    final controller = ThemeController();
    await controller.load();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ArtworkBackground(song: _song('A'))),
      ),
    );
    await tester.pump();

    final baked = _baked(tester);
    expect(baked.blurSigma, 0.0);
    expect(baked.decodeWidth, 720);
  });
}
