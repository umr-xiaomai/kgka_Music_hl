import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/download_controller.dart';
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/download_service.dart';
import 'package:kgka_music_hl/services/music_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OfflineApi extends MusicApi {
  _OfflineApi() : super(ApiClient());

  @override
  Future<PlayUrl> songUrl(
    Song song, {
    AudioQuality quality = AudioQuality.standard,
    bool hashOnly = false,
  }) async => throw const SocketException('offline');
}

const _quality = AudioQuality.standard;
const _track = Song(
  id: '1',
  title: '歌曲',
  artist: '歌手',
  hash: '0123456789abcdef0123456789abcdef',
);
const _other = Song(
  id: '2',
  title: '第二首',
  artist: '歌手',
  hash: '22222222222222222222222222222222',
);

Future<File> _fixture(String path) =>
    File('test/fixtures/lyrics.mp3').copy(path);

Map<String, dynamic> _row(Song song, File file) => {
  'song': song.toCache(),
  'quality': _quality.apiValue,
  'filePath': file.path,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory dir;
  late DownloadService service;
  late DownloadController controller;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('ka_recovery_');
    dir = await Directory('${root.path}/KA Music').create();
    SharedPreferences.setMockInitialValues({
      'settings.custom_download_dir': dir.path,
    });
    service = DownloadService();
    controller = DownloadController(service, _OfflineApi());
  });

  tearDown(() async {
    controller.dispose();
    service.dispose();
    await root.delete(recursive: true);
  });

  test('启动扫描保留托管目录内个人备份文件', () async {
    final backup = await Directory('${dir.path}/.ka_pending_backup').create();
    final recording = await File(
      '${backup.path}/original.txt',
    ).writeAsString('personal');
    await controller.initialize();

    expect(await recording.readAsString(), 'personal');
  });

  test('空索引扫描旧音频为本地条目，清空下载不删除未记录文件', () async {
    final old = await _fixture('${dir.path}/歌手-歌曲.mp3');
    final other = await _fixture('${dir.path}/other.mp3');
    await controller.initialize();

    expect(controller.downloadedSongs, hasLength(2));
    expect(
      controller.downloadEntries.every((entry) => entry.discovered),
      isTrue,
    );
    final local = controller.downloadedSongs.firstWhere(
      (song) => song.id == old.path,
    );
    expect(await controller.localPathFor(local, _quality), old.path);
    await controller.clearAllDownloads();

    expect(await old.exists(), isTrue);
    expect(await other.exists(), isTrue);
  });

  test('旧下载索引无需凭据即可直接单删和清空', () async {
    final first = await _fixture('${dir.path}/first.mp3');
    final second = await _fixture('${dir.path}/second.mp3');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([_row(_track, first), _row(_other, second)]),
    );
    await controller.initialize();

    expect(await controller.deleteDownload(_track), isTrue);
    expect(await first.exists(), isFalse);
    expect(await second.exists(), isTrue);
    expect(controller.isDownloaded(_track), isFalse);
    expect(controller.isDownloaded(_other), isTrue);

    expect(await controller.clearAllDownloads(), 0);
    expect(await second.exists(), isFalse);
  });

  test('单删老下载不影响同目录个人文件', () async {
    final audio = await _fixture('${dir.path}/managed.mp3');
    final lyric = await File('${dir.path}/managed.lrc').writeAsString('个人歌词');
    final note = await File('${dir.path}/notes.txt').writeAsString('笔记');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([_row(_track, audio)]),
    );
    await controller.initialize();

    expect(await controller.deleteDownload(_track), isTrue);
    expect(await lyric.exists(), isFalse);
    expect(await note.readAsString(), '笔记');
    expect(await audio.exists(), isFalse);
    expect(controller.downloadEntries, isEmpty);
  });

  test('索引损坏只跳过异常项，其他旧下载仍可删除', () async {
    final good = await _fixture('${dir.path}/good.mp3');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([
        _row(_track, good),
        {'song': null},
        {'quality': _quality.apiValue, 'filePath': good.path},
      ]),
    );
    await controller.initialize();

    expect(controller.isDownloaded(_track), isTrue);
    expect(controller.downloadEntries, hasLength(1));
    expect(await controller.deleteDownload(_track), isTrue);
    expect(await good.exists(), isFalse);
  });

  test('自定义下载目录暂不可用时标记部分扫描，恢复后重新可播放', () async {
    final file = await _fixture('${dir.path}/back.mp3');
    final away = await dir.rename('${root.path}/away');
    await controller.initialize();
    expect(controller.partialScan, isTrue);
    await away.rename(dir.path);
    await controller.rescanDownloads();

    expect(controller.partialScan, isFalse);
    final local = controller.downloadedSongs.single;
    expect(local.id, file.path);
    expect(await controller.localPathFor(local, _quality), file.path);
  });

  test('下载目录外路径被拒绝删除，索引仍保留', () async {
    final outside = await Directory('${root.path}/outside').create();
    final file = await _fixture('${outside.path}/outside.mp3');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'ka_music_downloads_index',
      jsonEncode([_row(_track, file)]),
    );
    await controller.initialize();

    expect(await controller.deleteDownload(_track), isFalse);
    expect(await file.exists(), isTrue);
    expect(controller.isDownloaded(_track), isTrue);
  });
}
