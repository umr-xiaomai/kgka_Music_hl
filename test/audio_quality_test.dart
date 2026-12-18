import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';

/// P0 音质策略单元测试：
/// - PlayUrl 解析服务端实际返回的码率/格式
/// - actualQualityLabel 人类可读推断
/// - PlayerController.downloadQuality 与 audioQuality 独立
void main() {
  group('PlayUrl 实际码率解析', () {
    test('解析 br/ext 字段', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.flac'],
        'hash': 'ABC123',
        'br': 999,
        'ext': 'flac',
      });
      expect(url.actualBr, 999);
      expect(url.actualFormat, 'flac');
      expect(url.actualQualityLabel, 'FLAC');
    });

    test('br=320 映射为 320K 标签', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'ABC',
        'br': 320,
        'ext': 'mp3',
      });
      expect(url.actualQualityLabel, '320K');
    });

    test('br=128 映射为 128K 标签', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'ABC',
        'br': 128,
        'ext': 'mp3',
      });
      expect(url.actualQualityLabel, '128K');
    });

    test('无 br 且直链无扩展名时返回空标签（不误报）', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song'],
        'hash': 'ABC',
      });
      expect(url.actualBr, isNull);
      expect(url.actualFormat, isNull);
      expect(url.actualQualityLabel, '');
    });

    test('服务端把无损降级为 320K 时可被识别', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'ABC',
        'br': 320,
        'ext': 'mp3',
      });
      // 请求的是 FLAC 但服务端只给了 320K mp3 —— 这就是「假无损」
      expect(url.actualQualityLabel, '320K');
      expect(url.actualFormat, isNot('flac'));
    });
  });

  group('酷狗直链格式推断（服务端不回码率）', () {
    test('无 ext 字段时从直链后缀推断容器格式', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/path/song.flac?sign=abc&t=1'],
        'hash': 'H',
      });
      expect(url.actualBr, isNull);
      expect(url.actualFormat, 'flac');
    });

    test('请求无损却拿到 mp3 时提示降级', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
      });
      expect(url.labelFor(AudioQuality.lossless), 'MP3');
    });

    test('请求无损确实拿到 flac 时不提示降级', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.flac'],
        'hash': 'H',
      });
      expect(url.labelFor(AudioQuality.lossless), '');
    });

    test('请求 320K 拿到 mp3 不产生无意义提示', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
      });
      expect(url.labelFor(AudioQuality.high), '');
    });

    test('码率优先于格式推断', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
        'br': 320,
      });
      expect(url.labelFor(AudioQuality.lossless), '320K');
    });

    test('请求 320K 却拿到 flac 属升级，不提示', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.flac'],
        'hash': 'H',
      });
      expect(url.labelFor(AudioQuality.high), '');
    });

    test('请求 320K 实际只有 128K 时提示降级', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
        'br': 128,
      });
      expect(url.labelFor(AudioQuality.high), '128K');
    });

    test('请求无损实际 flac（br 已升格）不提示', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.flac'],
        'hash': 'H',
        'br': 999,
      });
      expect(url.labelFor(AudioQuality.lossless), '');
    });
  });

  group('音质档位枚举', () {
    test('apiValue 正确', () {
      expect(AudioQuality.standard.apiValue, '128');
      expect(AudioQuality.high.apiValue, '320');
      expect(AudioQuality.lossless.apiValue, 'flac');
    });

    test('fromApiValue 回退到 standard', () {
      expect(AudioQuality.fromApiValue('128'), AudioQuality.standard);
      expect(AudioQuality.fromApiValue('320'), AudioQuality.high);
      expect(AudioQuality.fromApiValue('flac'), AudioQuality.lossless);
      expect(AudioQuality.fromApiValue(null), AudioQuality.standard);
      expect(AudioQuality.fromApiValue('unknown'), AudioQuality.standard);
    });

    test('索引排序：standard < high < lossless', () {
      expect(AudioQuality.standard.index < AudioQuality.high.index, isTrue);
      expect(AudioQuality.high.index < AudioQuality.lossless.index, isTrue);
    });
  });

  group('网易云 br bps 单位归一', () {
    test('br=320000 (bps) 归一为 320K', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
        'br': 320000,
      });
      expect(url.actualQualityLabel, '320K');
    });

    test('br=128000 (bps) 归一为 128K', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
        'br': 128000,
      });
      expect(url.actualQualityLabel, '128K');
    });

    test('br=999000 (bps) 归一为 FLAC', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.flac'],
        'hash': 'H',
        'br': 999000,
      });
      expect(url.actualQualityLabel, 'FLAC');
    });

    test('请求无损但服务端返回 128000 bps 时识别假无损', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
        'br': 128000,
      });
      expect(url.labelFor(AudioQuality.lossless), '128K');
    });

    test('请求 320K 但服务端返回 320000 bps 时不提示（相等）', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
        'hash': 'H',
        'br': 320000,
      });
      expect(url.labelFor(AudioQuality.high), '');
    });
  });
}
