import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 只替代外部曲库。传输、目录扫描、文件检查和索引都使用实际实现。
class _Catalog extends MusicApi {
  _Catalog(super.client, this.url);
  final String url;
  Completer<void>? lyricsStarted;
  Completer<void>? releaseLyrics;

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => PlayUrl(url: url, hash: song.hash);

  @override
  Future<Song?> songDetail(Song song) async => song;

  @override
  Future<List<LyricLine>> lyrics(Song song) async {
    lyricsStarted?.complete();
    final release = releaseLyrics;
    if (release != null) await release.future;
    return const [];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const song = Song(id: 's', hash: 'abcdef123456', title: '断点', artist: '歌手');
  const quality = AudioQuality.standard;
  const tag = '"v1"';
  const start = (null, null);
  const resume = ('bytes=200-', tag);
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  // Ogg 签名让合成数据通过格式检查，写标签不会修改用于逐字节比较的内容。
  final original = [
    ...ascii.encode('OggS'),
    for (var i = 4; i < 1024; i++) i % 251,
  ];
  final requests = <(String?, String?)>[];
  late Directory dir;
  late DownloadService service;
  late DownloadController controller;
  late ApiClient client;
  late _Catalog catalog;
  late String url;
  late FutureOr<void> Function(HttpResponse) respond;

  Future<void> open() async {
    service = DownloadService();
    catalog = _Catalog(client, url);
    controller = DownloadController(service, catalog);
    await controller.initialize();
  }

  Future<void> restart() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = {for (final key in prefs.getKeys()) key: prefs.get(key)!};
    controller.dispose();
    service.dispose();
    SharedPreferences.setMockInitialValues(saved);
    await open();
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('ka_resume_');
    addTearDown(() => root.delete(recursive: true));
    dir = await Directory('${root.path}/music').create();
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': dir.path,
    });
    messenger.setMockMethodCallHandler(paths, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    url = 'http://127.0.0.1:${server.port}/file.ogg';
    requests.clear();
    server.listen((request) async {
      requests.add((
        request.headers.value('range'),
        request.headers.value('if-range'),
      ));
      if (requests.length == 1) {
        // 真实断流，客户端读到声明的总长，但只收到前 200 字节。
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.add(
          ascii.encode(
            'HTTP/1.1 200 OK\r\nETag: $tag\r\nContent-Length: 1024\r\n'
            'Connection: close\r\n\r\n',
          ),
        );
        socket.add(original.sublist(0, 200));
        await socket.flush();
        await socket.close();
        return;
      }
      await respond(request.response);
      await request.response.close();
    });
    client = ApiClient();
    addTearDown(client.close);
    await open();
    addTearDown(() {
      controller.dispose();
      service.dispose();
    });
    final part = File('${dir.path}/${service.fileNameFor(song, quality)}.part');
    await controller.download(song, quality);
    expect(controller.entryFor(song)?.status, DownloadStatus.failed);
    expect(await part.readAsBytes(), original.take(200));
    await restart();
  });

  void full(HttpResponse response, List<int> bytes, {String etag = tag}) {
    response.headers.set('ETag', etag);
    response.contentLength = bytes.length;
    response.add(bytes);
  }

  void partial(HttpResponse response, List<int> bytes, {String? etag = tag}) {
    response.statusCode = 206;
    if (etag != null) response.headers.set('ETag', etag);
    response.headers.set(
      'Content-Range',
      'bytes 200-${bytes.length - 1}/${bytes.length}',
    );
    response.contentLength = bytes.length - 200;
    response.add(bytes.sublist(200));
  }

  Future<void> expectComplete(List<int> expected) async {
    final entry = controller.entryFor(song)!;
    expect(entry.status, DownloadStatus.downloaded, reason: entry.error);
    expect(dir.listSync().map((f) => f.path), [entry.filePath]);
    await restart();
    final path = await controller.localPathFor(song, AudioQuality.high);
    expect(path, entry.filePath);
    expect(await File(path!).readAsBytes(), expected);
  }

  Future<void> expectUnpublished() async {
    expect(controller.entryFor(song)?.status, DownloadStatus.failed);
    expect(controller.progressListenableFor(song).value, 0);
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(prefs.getString('ka_music_downloads_index') ?? '[]'),
      isEmpty,
    );
    expect(await controller.localPathFor(song, quality), isNull);
    await restart();
    expect(controller.downloadedSongs, isEmpty);
    expect(await controller.localPathFor(song, quality), isNull);
  }

  for (final status in [206, 200]) {
    test('DL-02 重建后拒绝同一强 ETag 的 512/1024 残件，HTTP $status 清理断点后从头重试', () async {
      final short = original.sublist(0, 512);
      respond = (response) {
        if (status == 206) {
          partial(response, short);
        } else {
          full(response, short);
        }
      };
      await controller.download(song, quality);
      expect(requests, [start, resume]);
      await expectUnpublished();
      expect(dir.listSync(), isEmpty, reason: '不得遗留成品、.part 或 .part.etag');

      respond = (response) => full(response, original);
      await controller.download(song, quality);
      expect(requests, [start, resume, start]);
      await expectComplete(original);
    });
  }

  test('DL-02 服务在追加或上报进度前拒绝变大的续传总长', () async {
    respond = (response) => partial(response, [...original, 42]);
    final progress = <int>[];
    await expectLater(
      service.download(
        song: song,
        quality: quality,
        url: url,
        onProgress: (received, _) => progress.add(received),
      ),
      throwsFormatException,
    );
    expect(requests, [start, resume]);
    expect(progress, isEmpty);
    expect(dir.listSync(), isEmpty);
  });

  test('DL-02 重建后同一强 ETag 的 206 只补齐余下 824 字节', () async {
    respond = (response) => partial(response, original);
    await controller.download(song, quality);
    expect(requests, [start, resume]);
    await expectComplete(original);
  });

  final replacement = original.sublist(0, 768)..[100] ^= 1;
  void newVersion(HttpResponse response) =>
      full(response, replacement, etag: '"v2"');

  test('DL-02 资源地址变化时从头下载，不复用同名断点', () async {
    url = '$url?version=2';
    await restart();
    respond = newVersion;
    await controller.download(song, quality);
    expect(requests, [start, start]);
    await expectComplete(replacement);
  });

  test('DL-02 忽略 Range 的完整 200 可独立替换旧版本和总长', () async {
    respond = newVersion;
    await controller.download(song, quality);
    expect(requests, [start, resume]);
    await expectComplete(replacement);
  });

  for (final reason in ['416', '"v2"', 'W/"v1"', null]) {
    test('DL-02 收到 ${reason ?? "无 ETag 的 206"} 时只回退一次，不拼接两个版本', () async {
      respond = (response) {
        if (requests.length > 2) {
          newVersion(response);
        } else if (reason == '416') {
          response.statusCode = 416;
        } else {
          partial(response, original, etag: reason);
        }
      };
      await controller.download(song, quality);
      expect(requests, [start, resume, start]);
      await expectComplete(replacement);
    });
  }

  for (final bad in ['错误区间', 'HTML', '无类型 HTML', '无类型 HTML 带 UTF-8 BOM']) {
    test('DL-02 有效强 ETag 下拒绝$bad，重建后不能离线命中', () async {
      respond = (response) {
        final body = switch (bad) {
          '错误区间' => original.sublist(199),
          '无类型 HTML 带 UTF-8 BOM' => utf8.encode(
            '\ufeff  <!DOCTYPE html><html>error</html>'.padRight(822),
          ),
          _ => ascii.encode('<html>error</html>'.padRight(824)),
        };
        if (bad == 'HTML') response.headers.contentType = ContentType.html;
        final offset = bad == '错误区间' ? 199 : 200;
        response.statusCode = 206;
        response.headers.set('ETag', tag);
        response.headers.set('Content-Range', 'bytes $offset-1023/1024');
        response.contentLength = body.length;
        response.add(body);
      };
      await controller.download(song, quality);
      expect(requests, [start, resume]);
      await expectUnpublished();
    });
  }

  test('DL-02 续传中取消并立即重试，旧响应迟到仍只发布新版', () async {
    final received = Completer<void>();
    final release = Completer<void>();
    final lateReply = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final progress = controller.progressListenableFor(song);
    progress.addListener(() {
      if (!received.isCompleted && progress.value > 0 && progress.value < 1) {
        received.complete();
      }
    });
    respond = (response) async {
      if (requests.length > 2) {
        newVersion(response);
        return;
      }
      response.bufferOutput = false;
      response.statusCode = 206;
      response.headers.set('ETag', tag);
      response.headers.set('Content-Range', 'bytes 200-1023/1024');
      response.contentLength = 824;
      response.add(original.sublist(200, 600));
      await response.flush();
      await release.future;
      response.add(original.sublist(600));
      lateReply.complete();
    };
    const timeout = Duration(seconds: 5);
    final previous = controller.download(song, quality);
    await received.future.timeout(timeout);
    await controller.cancelDownload(song);
    expect(controller.entryFor(song), isNull);
    expect(progress.value, 0);
    await Future.wait([
      previous,
      controller.download(song, quality),
    ]).timeout(timeout);
    release.complete();
    await lateReply.future.timeout(timeout);
    expect(requests, [start, resume, start]);
    await expectComplete(replacement);
  });

  test('下载完成后外部替换文件，等待详情期间放弃写标签并保留替换文件', () async {
    respond = (response) => full(response, original);
    final metadataStarted = Completer<void>();
    final releaseMetadata = Completer<void>();
    catalog
      ..lyricsStarted = metadataStarted
      ..releaseLyrics = releaseMetadata;

    final downloading = controller.download(song, quality);
    await metadataStarted.future.timeout(const Duration(seconds: 5));
    final target = dir.listSync().whereType<File>().singleWhere(
      (file) => !file.path.endsWith('.part'),
    );
    final external = [...original, 0x7f];
    await target.writeAsBytes(external, flush: true);
    releaseMetadata.complete();

    await downloading;
    expect(await target.readAsBytes(), external);
    expect(controller.entryFor(song)?.status, DownloadStatus.failed);
    expect(controller.downloadedSongs, isEmpty);
  });
}
