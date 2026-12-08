import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kamusic/services/app_update_service.dart';
import 'package:kamusic/services/music_api.dart';

class _Api extends Fake implements MusicApi {
  _Api(this.release);

  final Future<Map<String, dynamic>?> Function() release;

  @override
  Future<Map<String, dynamic>?> latestForkRelease() => release();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  debugDefaultTargetPlatformOverride = TargetPlatform.android;

  Map<String, dynamic> release({
    required String tag,
    List<Map<String, dynamic>>? assets,
    String htmlUrl = 'https://github.com/kane250/KaMusic/releases/tag/v1',
  }) =>
      {
        'tag_name': tag,
        'html_url': htmlUrl,
        'body': '更新说明',
        'published_at': '2026-12-07T10:00:00Z',
        'assets': assets ?? const [],
      };

  test('forkVersionCode：major*10000 + minor*100 + patch', () {
    expect(AppUpdateService.forkVersionCode('1.0.0'), 10000);
    expect(AppUpdateService.forkVersionCode('1.0.1'), 10001);
    expect(AppUpdateService.forkVersionCode('1.2.3'), 10203);
    expect(AppUpdateService.forkVersionCode('abc'), 0);
    expect(AppUpdateService.forkVersionCode(''), 0);
  });

  test('更新的 Release 返回版本信息并优先 arm64 安装包', () async {
    final service = AppUpdateService(
      _Api(() async => release(tag: 'v1.4.2', assets: [
            {
              'name': 'KaMusic_1.4.2_arm.apk',
              'browser_download_url':
                  'https://github.com/kane250/KaMusic/releases/download/v1.4.2/arm.apk',
            },
            {
              'name': 'KaMusic_1.4.2_arm64.apk',
              'browser_download_url':
                  'https://github.com/kane250/KaMusic/releases/download/v1.4.2/arm64.apk',
            },
          ])),
    );

    final update = await service.checkForUpdate();

    expect(update, isNotNull);
    expect(update!.versionName, '1.4.2');
    expect(update.versionCode, 10402);
    expect(update.downloadUrl, contains('arm64.apk'));
    expect(update.forceUpdate, isFalse);
  });

  test('与当前版本相同或更旧时不提示更新', () async {
    final same = AppUpdateService(_Api(() async => release(tag: 'v1.4.1')));
    expect(await same.checkForUpdate(), isNull);

    final older = AppUpdateService(_Api(() async => release(tag: 'v1.3.3')));
    expect(await older.checkForUpdate(), isNull);
  });

  test('Release 无 tag 或无 APK 资产时退回发布页链接', () async {
    final noTag = AppUpdateService(
      _Api(() async => release(tag: '')),
    );
    expect(await noTag.checkForUpdate(), isNull);

    final noAsset = AppUpdateService(
      _Api(() async => release(tag: 'v1.4.2')),
    );
    final update = await noAsset.checkForUpdate();
    expect(update, isNotNull);
    expect(update!.downloadUrl, contains('/releases/tag/'));
  });

  test('网络异常按无更新处理', () async {
    final failing = AppUpdateService(
      _Api(() async => throw Exception('network down')),
    );
    expect(await failing.checkForUpdate(), isNull);
  });
}
