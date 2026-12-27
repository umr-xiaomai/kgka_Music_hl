import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';

class _Storage extends DownloadService {
  _Storage(this.dir);
  final Directory dir;

  @override
  Future<Directory> downloadDir() async => dir;
}

void main() {
  const song = Song(id: 'r', hash: 'resume', title: '断流', artist: '歌手');
  const quality = AudioQuality.standard;
  final audio = File('test/fixtures/lyrics.mp3').readAsBytesSync();
  late Directory root;
  late Directory dir;
  late DownloadService service;
  late String target;
  late HttpServer server;
  final requests = <(String?, String?)>[];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ka_boundary_');
    addTearDown(() => root.delete(recursive: true));
    dir = await Directory('${root.path}/music').create();
    service = _Storage(dir);
    addTearDown(service.dispose);
    target = '${dir.path}/${service.fileNameFor(song, quality)}';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    requests.clear();
    server.listen((request) async {
      requests.add((
        request.headers.value('range'),
        request.headers.value('if-range'),
      ));
      final response = request.response;
      response.headers.set('ETag', '"v1"');
      response.contentLength = audio.length;
      response.add(audio);
      await response.close();
    });
  });

  Future<String> download() => service.download(
    song: song,
    quality: quality,
    url: 'http://127.0.0.1:${server.port}/audio',
    onProgress: (_, _) {},
  );

  for (final suffix in ['.part', '.part.etag']) {
    test('DL-02 $suffix 是符号链接时不改写外部文件，移除链接后可重试', () async {
      final personal = await File(
        '${root.path}/user.lrc',
      ).writeAsString('个人歌词');
      final link = await Link('$target$suffix').create(personal.path);
      await expectLater(download(), throwsA(anything));
      expect(await personal.readAsString(), '个人歌词');
      expect(await link.target(), personal.path);
      expect(await File(target).exists(), isFalse);

      await link.delete();
      expect(await download(), target);
      expect(requests.last, (null, null));
      expect(await File(target).readAsBytes(), audio);
      expect(dir.listSync().single.path, target);
    }, skip: Platform.isWindows);

    test('DL-02 $suffix 被目录占用时不清理目录内容', () async {
      final blocked = await Directory('$target$suffix').create();
      final personal = await File('${blocked.path}/keep').writeAsString('保留');
      await expectLater(download(), throwsA(anything));
      expect(await personal.readAsString(), '保留');
      expect(await File(target).exists(), isFalse);
    });
  }

  test('DL-02 没有有效资源标识时从头下载，避开同名音频和歌词', () async {
    final stem = target.substring(0, target.lastIndexOf('.'));
    final old = await File(target).writeAsString('原文件');
    final lyric = await File('$stem (1).lrc').writeAsString('个人歌词');
    await File('$target.part').writeAsBytes(audio.sublist(0, 200));
    await File('$target.part.etag').writeAsString('损坏的断点');
    final path = await download();
    expect(requests, [(null, null)]);
    expect(path, '$stem (2).mp3');
    expect(await File(path).readAsBytes(), audio);
    expect(await old.readAsString(), '原文件');
    expect(await lyric.readAsString(), '个人歌词');
    expect(dir.listSync(), hasLength(3));
  });

  test('托管删除仅允许下载目录直属文件，拒绝根目录、子目录文件和目录外路径', () async {
    final outside = await File('${root.path}/outside.mp3').writeAsBytes(audio);
    final album = await Directory('${dir.path}/album').create();
    final nested = await outside.copy('${album.path}/copy.mp3');
    final managed = await outside.copy(target);
    for (final path in [dir.path, album.path, nested.path, outside.path]) {
      expect(
        await service.deleteManagedDownloadFile(path),
        isFalse,
        reason: path,
      );
    }
    expect(await service.deleteManagedDownloadFile(managed.path), isTrue);
    expect(await managed.exists(), isFalse);
    expect(await outside.readAsBytes(), audio);
    expect(await nested.readAsBytes(), audio);
  });

  test('托管删除不跟随指向目录外歌曲的符号链接', () async {
    final personal = await File('${root.path}/outside.mp3').writeAsBytes(audio);
    final link = await Link(target).create(personal.path);
    expect(await service.deleteManagedDownloadFile(target), isFalse);
    expect(await link.target(), personal.path);
    expect(await personal.readAsBytes(), audio);
  }, skip: Platform.isWindows);
}
