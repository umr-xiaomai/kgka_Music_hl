import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';

void main() {
  // 同一档位的两个返回单位。实际音质始终可查，提示只在低于请求时显示。
  for (final (kbps, ext, actual, highHint, losslessHint) in const [
    (128, 'mp3', '128K', '128K', '128K'),
    (320, 'mp3', '320K', '', '320K'),
    (999, 'flac', 'FLAC', '', ''),
  ]) {
    test('收到 $actual 时，kbps 和 bps 两种响应的实际音质与降级提示一致', () {
      for (final br in [kbps, kbps * 1000]) {
        final url = PlayUrl.fromJson({
          'url': [
            br == kbps
                ? 'https://example.com/song'
                : 'https://example.com/song.$ext',
          ],
          'hash': 'H',
          'br': br,
          if (br == kbps) 'ext': ext,
        });
        expect(url.actualBr, br);
        expect(url.actualFormat, ext, reason: 'br=$br');
        expect(url.actualQualityLabel, actual, reason: 'br=$br');
        expect(url.labelFor(AudioQuality.high), highHint, reason: 'br=$br');
        expect(
          url.labelFor(AudioQuality.lossless),
          losslessHint,
          reason: 'br=$br',
        );
      }
    });
  }

  test('直链缺少码率时，只有请求无损却收到 MP3 才提示降级', () {
    for (final (suffix, format, hint) in const [
      ('.flac?sign=abc&t=1', 'flac', ''),
      ('.mp3', 'mp3', 'MP3'),
      ('', null, ''),
    ]) {
      final url = PlayUrl.fromJson({
        'url': ['https://example.com/song$suffix'],
        'hash': 'H',
      });
      expect(url.actualBr, isNull);
      expect(url.actualFormat, format, reason: url.url);
      expect(url.actualQualityLabel, isEmpty, reason: url.url);
      expect(url.labelFor(AudioQuality.high), isEmpty, reason: url.url);
      expect(url.labelFor(AudioQuality.lossless), hint, reason: url.url);
    }
  });

  test('音质档位按标准、高品质、无损升序排列，旧配置和接口值可往返', () {
    const values = {
      AudioQuality.standard: '128',
      AudioQuality.high: '320',
      AudioQuality.lossless: 'flac',
    };
    expect(AudioQuality.values, orderedEquals(values.keys));
    for (final entry in values.entries) {
      expect(entry.key.apiValue, entry.value);
      expect(AudioQuality.fromApiValue(entry.value), entry.key);
    }
    expect(AudioQuality.fromApiValue(null), AudioQuality.standard);
    expect(AudioQuality.fromApiValue('unknown'), AudioQuality.standard);
  });
}
