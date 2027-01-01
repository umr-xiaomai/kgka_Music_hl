import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';

class _Service extends DownloadService {
  _Service(this.dir);
  final Directory dir;
  @override
  Future<Directory> downloadDir() async => dir;
}

void main() {
  const song = Song(id: 'song', hash: 'hash', title: '歌曲', artist: '歌手');
  const quality = AudioQuality.standard;
  late Directory dir;
  late DownloadService service;
  late HttpServer server;
  late void Function(HttpRequest) respond;
  late File target;
  final audio = File('test/fixtures/lyrics.mp3').readAsBytesSync();
  Future<String> download([Song track = song]) => service.download(
    song: track,
    quality: quality,
    url: 'http://127.0.0.1:${server.port}/${track.id}',
    onProgress: (_, _) {},
  );
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ka_transfer_');
    service = _Service(dir);
    target = File(
      '${dir.path}${Platform.pathSeparator}${service.fileNameFor(song, quality)}',
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) => respond(req));
  });
  tearDown(() async {
    service.dispose();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  // 用真实的首次 HTTP 响应生成断点，模拟写入第一块后被中断。
  Future<void> interrupt({String? etag = '"v1"'}) async {
    final first = Completer<void>();
    respond = (req) async {
      if (etag != null) req.response.headers.set('ETag', etag);
      req.response.add(audio.take(200).toList());
      await req.response.close();
      first.complete();
    };
    await expectLater(
      service.download(
        song: song,
        quality: quality,
        url: 'http://127.0.0.1:${server.port}/song',
        onProgress: (_, _) => throw const SocketException('interrupted'),
      ),
      throwsA(isA<SocketException>()),
    );
    await first.future;
    expect(await File('${target.path}.part').length(), 200);
  }

  test('没有资源标识的旧版断点不能拼接到新音频', () async {
    await File('${target.path}.part').writeAsBytes([1, 2, 3]);
    final ranges = <String?>[];
    respond = (req) async {
      ranges.add(req.headers.value('range'));
      req.response.add(audio);
      await req.response.close();
    };
    final file = File(await download());
    expect(ranges, [null]);
    expect(await file.readAsBytes(), audio);
  });

  for (final status in [206, 200, 416]) {
    test('断点续传 HTTP $status 后完整保留音频', () async {
      await interrupt();
      final ranges = <String?>[];
      final validators = <String?>[];
      respond = (req) async {
        ranges.add(req.headers.value('range'));
        validators.add(req.headers.value('if-range'));
        final res = req.response;
        res.statusCode = ranges.length == 1 ? status : 200;
        if (res.statusCode == 206) {
          res.headers.set('ETag', '"v1"');
          res.headers.set(
            'Content-Range',
            'bytes 200-${audio.length - 1}/${audio.length}',
          );
          res.contentLength = audio.length - 200;
          res.add(audio.sublist(200));
        } else if (res.statusCode == 200) {
          res.contentLength = audio.length;
          res.add(audio);
        }
        await res.close();
      };
      final file = File(await download());
      expect(await file.readAsBytes(), audio);
      expect(ranges, status == 416 ? ['bytes=200-', null] : ['bytes=200-']);
      expect(validators, status == 416 ? ['"v1"', null] : ['"v1"']);
      expect(dir.listSync(), hasLength(1));
    });
  }

  for (final etag in [null, 'W/"weak"', '"v1"']) {
    test('服务器资源变化或没有强校验值时重下完整文件 $etag', () async {
      await interrupt(etag: etag);
      final next = [...audio]..[150] ^= 1;
      final ranges = <String?>[];
      respond = (req) async {
        final range = req.headers.value('range');
        ranges.add(range);
        final res = req.response;
        res.headers.set('ETag', '"v2"');
        if (range != null && ranges.length == 1) {
          res.statusCode = 206;
          res.headers.set(
            'Content-Range',
            'bytes 200-${next.length - 1}/${next.length}',
          );
          res.add(next.sublist(200));
        } else {
          res.add(next);
        }
        await res.close();
      };
      final file = File(await download());
      expect(await file.readAsBytes(), next);
      expect(ranges, etag == '"v1"' ? ['bytes=200-', null] : [null]);
    });
  }

  for (final bad in ['json', 'empty', 'range', 'short']) {
    test('拒绝 $bad 且不覆盖旧歌', () async {
      await target.writeAsBytes(audio);
      if (bad == 'range' || bad == 'short') {
        await interrupt();
      }
      respond = (req) async {
        final res = req.response;
        if (bad == 'json') res.write('{"error":"expired"}');
        if (bad == 'range' || bad == 'short') {
          res.statusCode = 206;
          res.headers.set('ETag', '"v1"');
          res.headers.set(
            'Content-Range',
            bad == 'range' ? 'bytes 0-9/10' : 'bytes 200-299/300',
          );
          res.add(audio.sublist(0, 10));
        }
        await res.close();
      };
      await expectLater(download(), throwsA(anything));
      expect(await target.readAsBytes(), audio);
    });
  }
  test('断点续传时拒绝带合法区间的 JSON 错误页，保留原断点', () async {
    final part = File('${target.path}.part');
    final prefix = audio.take(200).toList();
    await interrupt();
    respond = (req) async {
      final res = req.response;
      res.statusCode = 206;
      res.headers.set('ETag', '"v1"');
      res.headers.set('Content-Range', 'bytes 200-201/202');
      res.headers.contentType = ContentType.json;
      res.write('{}');
      await res.close();
    };
    await expectLater(download(), throwsFormatException);
    expect(await part.readAsBytes(), prefix);
    expect(await target.exists(), isFalse);
  });
  test('成功下载也不能覆盖未纳入索引的同名文件', () async {
    await target.writeAsString('old');
    respond = (r) {
      r.response.add(audio);
      r.response.close();
    };
    final saved = await download();
    expect(saved, isNot(target.path));
    expect(await File(saved).readAsBytes(), audio);
    expect(await target.readAsString(), 'old');
  });
  test('取消排队中的第四首后不发出请求', () async {
    final started = Completer<void>(), release = Completer<void>();
    final paths = <String>[];
    respond = (req) async {
      paths.add(req.uri.path);
      if (paths.length == 3) started.complete();
      await release.future;
      req.response.add(audio);
      await req.response.close();
    };
    final jobs = [
      for (var i = 0; i < 3; i++)
        download(Song(id: '$i', hash: '$i', title: '$i', artist: '歌手')),
    ];
    await started.future.timeout(const Duration(seconds: 4));
    final last = expectLater(download(), throwsA(anything));
    await service.cancel(service.cacheKeyFor(song, quality));
    release.complete();
    await Future.wait(jobs);
    await last;
    expect(paths, hasLength(3));
    expect(target.existsSync(), isFalse);
  });
}
