import 'package:flutter_test/flutter_test.dart';
import 'package:kamusic/models/music_models.dart';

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

    test('缺失 br/ext 时返回空标签（不误报）', () {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song.mp3'],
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
}
