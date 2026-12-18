import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';

void main() {
  final service = DownloadService();

  const kugou = Song(
    id: '1',
    hash: 'KG_HASH',
    title: '晴天',
    artist: '周杰伦',
    source: SongSource.kugou,
  );
  const neteaseA = Song(
    id: '2',
    hash: 'ne_2',
    title: '晴天',
    artist: '周杰伦',
    source: SongSource.netease,
  );
  const neteaseB = Song(
    id: '3',
    hash: 'ne_999',
    title: '晴天',
    artist: '周杰伦',
    source: SongSource.netease,
  );

  test('跨音源同名歌曲的文件名必须不同，避免目标文件与 .part 互相覆盖', () {
    final kugouName = service.fileNameFor(kugou, AudioQuality.high);
    final neteaseName = service.fileNameFor(neteaseA, AudioQuality.high);

    expect(kugouName, '周杰伦-晴天[高品]-KG_HASH.mp3');
    expect(neteaseName, '周杰伦-晴天[网易云][高品]-ne_2.mp3');
    expect(kugouName, isNot(neteaseName));
  });

  test('同一音源同名不同歌曲使用不同稳定标识', () {
    final a = service.fileNameFor(neteaseA, AudioQuality.standard);
    final b = service.fileNameFor(neteaseB, AudioQuality.standard);

    expect(a, isNot(b));
    expect(a, contains('ne_2'));
    expect(b, contains('ne_999'));
  });

  test('同一歌曲不同音质文件名不同（含无损降级为 MP3 的隔离）', () {
    final lossless = service.fileNameFor(kugou, AudioQuality.lossless);
    final standard = service.fileNameFor(kugou, AudioQuality.standard);

    expect(lossless, '周杰伦-晴天[无损]-KG_HASH.flac');
    expect(standard, '周杰伦-晴天[标准]-KG_HASH.mp3');
    // 无损被服务降级为 MP3 后只改扩展名，仍与标准音质不同名。
    final downgraded =
        '${lossless.substring(0, lossless.lastIndexOf('.'))}.mp3';
    expect(downgraded, isNot(standard));
  });

  test('可切换为「歌曲名-歌手」命名顺序（issue #195）', () {
    service.titleFirst = true;
    addTearDown(() => service.titleFirst = false);

    expect(
      service.fileNameFor(kugou, AudioQuality.high),
      '晴天-周杰伦[高品]-KG_HASH.mp3',
    );
    expect(
      service.fileNameFor(neteaseA, AudioQuality.high),
      '晴天-周杰伦[网易云][高品]-ne_2.mp3',
    );
  });

  test('同名两条下载落盘后删除其一不影响另一条', () async {
    final dir = await Directory.systemTemp.createTemp('ka_download_name_');
    addTearDown(() => dir.delete(recursive: true));
    final aName = service.fileNameFor(neteaseA, AudioQuality.high);
    final bName = service.fileNameFor(neteaseB, AudioQuality.high);
    final aFile = File('${dir.path}${Platform.pathSeparator}$aName');
    final bFile = File('${dir.path}${Platform.pathSeparator}$bName');
    await aFile.writeAsBytes([1, 2, 3]);
    await bFile.writeAsBytes([4, 5, 6]);

    expect(aFile.path, isNot(bFile.path));
    expect((await aFile.readAsBytes()), [1, 2, 3]);

    await aFile.delete();
    expect(await aFile.exists(), isFalse);
    expect(await bFile.exists(), isTrue, reason: '删除 A 不能误删 B 的下载');
    expect(await bFile.readAsBytes(), [4, 5, 6]);
  });
}
