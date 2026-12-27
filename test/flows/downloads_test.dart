import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kgka_music_hl/config/app_config.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/playback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('云盘下载中途取消后重试，重建控制器仍命中本地文件，移除只删除受管文件', () async {
    final root = await Directory.systemTemp.createTemp('ka_download_flow_');
    addTearDown(() => root.delete(recursive: true));
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    final dir = await Directory('${root.path}/music').create();
    final backup = await Directory('${dir.path}/.ka_pending_backup').create();
    final original = await File(
      'test/fixtures/lyrics.mp3',
    ).copy('${backup.path}/original.mp3');
    final bytes = await original.readAsBytes();
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': dir.path,
    });

    // 仅外部服务由回环服务器代替。解析、传输、取消、标签和索引使用实际实现。
    final prior = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prior);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    final previous = AppConfig.customBaseUrl;
    await AppConfig.saveCustomBaseUrl(base);
    addTearDown(() => AppConfig.saveCustomBaseUrl(previous));
    final requests = <String>[];
    final ranges = <(String?, String?)>[];
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    server.listen((request) async {
      final path = request.uri.path;
      requests.add(path);
      final response = request.response;
      if (path == '/audio.mp3') {
        ranges.add((
          request.headers.value('range'),
          request.headers.value('if-range'),
        ));
        response.headers.set('ETag', '"cloud-v1"');
        response.bufferOutput = false;
        if (!release.isCompleted) {
          // 首次响应足够大，避免小文件被 HTTP 实现合并成一次通知。
          final chunk = List<int>.filled(64 * 1024, 0);
          response.contentLength = chunk.length + bytes.length;
          response.add(chunk);
          await response.flush();
          await release.future;
        } else {
          response.contentLength = bytes.length;
        }
        response.add(bytes);
      } else {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'status': 1,
            'data': path == '/user/cloud/url' ? {'url': '$base/audio.mp3'} : {},
          }),
        );
      }
      await response.close();
    });

    DownloadController start(ApiClient client) {
      final service = DownloadService();
      final controller = DownloadController(service, MusicApi(client));
      addTearDown(client.close);
      addTearDown(service.dispose);
      addTearDown(controller.dispose);
      return controller;
    }

    const song = Song(
      id: 'cloud',
      hash: 'ABC',
      title: '云盘曲',
      artist: '歌手',
      isCloudDrive: true,
    );
    const quality = AudioQuality.high;
    final downloads = start(ApiClient());
    await downloads.initialize();
    final partial = Completer<void>();
    downloads.addListener(() {
      final progress = downloads.entryFor(song)?.progress ?? 0;
      if (!partial.isCompleted && progress > 0 && progress < 1) {
        partial.complete();
      }
    });
    final transfer = downloads.download(song, quality);
    await Future.any([
      partial.future,
      transfer,
    ]).timeout(const Duration(seconds: 5));
    expect(requests, contains('/user/cloud/url'));
    expect(
      partial.isCompleted,
      isTrue,
      reason: downloads.entryFor(song)?.error,
    );
    await downloads.cancelDownload(
      const Song(id: 'cloud', hash: 'abc', title: '云盘曲', artist: '歌手'),
    );
    release.complete();
    await transfer;
    expect(downloads.entryFor(song), isNull);
    expect(dir.listSync().whereType<File>(), isEmpty, reason: '取消后不应残留音频或断点文件');

    await downloads.download(song, quality);
    final entry = downloads.entryFor(song);
    expect(downloads.isDownloaded(song), isTrue, reason: entry?.error);
    final file = File(entry!.filePath!);
    expect(dir.listSync().whereType<File>().map((f) => f.path), [file.path]);
    expect(requests.where((path) => path == '/user/cloud/url'), hasLength(2));
    expect(requests, isNot(contains('/song/url')));
    expect(ranges, [(null, null), (null, null)], reason: '取消后重试必须从头请求');
    await server.close(force: true);

    // 关闭下载服务端，离线时元数据请求也不能获得地址。
    final offline = ApiClient(
      client: MockClient((_) async => http.Response('offline', 403)),
    );
    final restored = start(offline);
    await restored.initialize();

    expect((await restored.enqueueBatch([song], quality)).skipped, 1);
    await restored.clearPlayCache();
    expect(await file.exists(), isTrue);
    final rig = PlaybackRig(MusicApi(offline));
    try {
      rig.player.downloadController = restored;
      await rig.player.settingsRestored;
      await rig.player.playSong(song);
      expect(rig.player.errorMessage, isNull);
      expect(rig.audio.playing, isTrue);
      expect(
        await FileSystemEntity.identical(rig.audio.loadedUrl!, file.path),
        isTrue,
      );
    } finally {
      await rig.dispose();
    }
    final lyrics = await File(
      '${file.path.substring(0, file.path.lastIndexOf('.'))}.lrc',
    ).writeAsString('同名歌词');
    final personal = await File(
      '${dir.path}/personal.lrc',
    ).writeAsString('个人歌词');
    expect(await restored.deleteDownload(song), isTrue);
    expect(await restored.localPathFor(song, quality), isNull);
    expect(await file.exists(), isFalse);
    expect(await lyrics.exists(), isFalse);
    expect(await personal.readAsString(), '个人歌词');
    expect(await original.readAsBytes(), bytes);
  });
}
