import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';

void main() {
  test('跨音源同名歌曲的文件名必须不同，避免目标文件与 .part 互相覆盖', () {
    final service = DownloadService();
    const kugou = Song(
      id: '1',
      hash: 'KG_HASH',
      title: '晴天',
      artist: '周杰伦',
      source: SongSource.kugou,
    );
    const netease = Song(
      id: '2',
      hash: 'ne_2',
      title: '晴天',
      artist: '周杰伦',
      source: SongSource.netease,
    );

    final kugouName = service.fileNameFor(kugou, AudioQuality.high);
    final neteaseName = service.fileNameFor(netease, AudioQuality.high);

    expect(kugouName, '周杰伦-晴天.mp3');
    expect(neteaseName, '周杰伦-晴天[网易云].mp3');
    expect(kugouName, isNot(neteaseName));
  });
}
