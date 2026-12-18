import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/core/lyric_timeline.dart';
import 'package:kgka_music_hl/models/music_models.dart';

void main() {
  const lines = [
    LyricLine(time: Duration(seconds: 1), text: 'A'),
    LyricLine(time: Duration(seconds: 3), text: 'B'),
    LyricLine(
      time: Duration(seconds: 3),
      text: 'C',
      duration: Duration(milliseconds: 700),
    ),
    LyricLine(time: Duration(seconds: 5), text: 'D'),
  ];

  test('空歌词没有行号，首句前保持首句，同一时间取最后一行', () {
    expect(lyricIndexAt([], Duration.zero), -1);
    expect(lyricIndexAt(lines, const Duration(seconds: -1)), 0);
    expect(lyricIndexAt(lines, const Duration(milliseconds: 2999)), 0);
    expect(lyricIndexAt(lines, const Duration(seconds: 3)), 2);
    expect(lyricIndexAt(lines, const Duration(seconds: 99)), 3);
  });

  test('长歌词向前和向后跳转，在每句边界都能定位', () {
    final rows = List.generate(
      500,
      (i) => LyricLine(
        time: Duration(milliseconds: i * 500),
        text: '$i',
      ),
    );
    for (var i = rows.length - 1; i > 0; i--) {
      expect(lyricIndexAt(rows, rows[i].time), i);
      expect(
        lyricIndexAt(rows, rows[i].time - const Duration(microseconds: 1)),
        i - 1,
      );
    }
  });

  test('逐字时长优先，缺失时依次取下一行或曲尾，未知终点保持为空', () {
    const end = Duration(seconds: 8);
    expect(lyricDurationAt(lines, 0, end), const Duration(seconds: 2));
    expect(lyricDurationAt(lines, 1, end), const Duration(seconds: 5));
    expect(lyricDurationAt(lines, 2, end), const Duration(milliseconds: 700));
    expect(lyricDurationAt(lines, 3, end), const Duration(seconds: 3));
    expect(lyricDurationAt(lines, 3, Duration.zero), isNull);
    expect(lyricDurationAt([], -1, end), isNull);
  });
}
