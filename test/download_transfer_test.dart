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
    target = File('${dir.path}/${service.fileNameFor(song, quality)}');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  });
  tearDown(() async {
    service.dispose();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  for (final status in [206, 200, 416]) {
    test('断点续传 HTTP $status 后完整保留音频', () async {
      await File('${target.path}.part').writeAsBytes(audio.take(200).toList());
      final ranges = <String?>[];
      server.listen((req) async {
        ranges.add(req.headers.value('range'));
        final res = req.response;
        res.statusCode = ranges.length == 1 ? status : 200;
        if (res.statusCode == 206) {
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
      });
      final file = File(await download());
      expect(await file.readAsBytes(), audio);
      expect(ranges, status == 416 ? ['bytes=200-', null] : ['bytes=200-']);
    });
  }

  for (final bad in ['json', 'empty', 'range', 'short']) {
    test('拒绝 $bad 且不覆盖旧歌', () async {
      await target.writeAsBytes(audio);
      if (bad == 'range' || bad == 'short') {
        await File(
          '${target.path}.part',
        ).writeAsBytes(audio.take(200).toList());
      }
      server.listen((req) async {
        final res = req.response;
        if (bad == 'json') res.write('{"error":"expired"}');
        if (bad == 'range' || bad == 'short') {
          res.statusCode = 206;
          res.headers.set(
            'Content-Range',
            bad == 'range' ? 'bytes 0-9/10' : 'bytes 200-299/300',
          );
          res.add(audio.sublist(0, 10));
        }
        await res.close();
      });
      await expectLater(download(), throwsA(anything));
      expect(await target.readAsBytes(), audio);
    });
  }
  test('断点续传时拒绝带合法区间的 JSON 错误页，保留原断点', () async {
    final part = File('${target.path}.part');
    final prefix = audio.take(200).toList();
    await part.writeAsBytes(prefix);
    server.listen((req) async {
      final res = req.response;
      res.statusCode = 206;
      res.headers.set('Content-Range', 'bytes 200-201/202');
      res.headers.contentType = ContentType.json;
      res.write('{}');
      await res.close();
    });
    await expectLater(download(), throwsFormatException);
    expect(await part.readAsBytes(), prefix);
    expect(await target.exists(), isFalse);
  });
  test('成功下载也不能覆盖未纳入索引的同名文件', () async {
    await target.writeAsString('old');
    server.listen((r) {
      r.response.add(audio);
      r.response.close();
    });
    final saved = await download();
    expect(saved, isNot(target.path));
    expect(await File(saved).readAsBytes(), audio);
    expect(await target.readAsString(), 'old');
  });
  test('取消排队中的第四首后不发出请求', () async {
    final started = Completer<void>(), release = Completer<void>();
    final paths = <String>[];
    server.listen((req) async {
      paths.add(req.uri.path);
      if (paths.length == 3) started.complete();
      await release.future;
      req.response.add(audio);
      await req.response.close();
    });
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
