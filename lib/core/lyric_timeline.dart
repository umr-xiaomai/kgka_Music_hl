import '../models/music_models.dart';

/// 歌词解析器按时间升序输出。首句之前显示首句，同一时刻取最后一句。
int lyricIndexAt(List<LyricLine> lines, Duration position) {
  if (lines.isEmpty) return -1;
  var low = 0;
  var high = lines.length;
  while (low < high) {
    final mid = (low + high) ~/ 2;
    if (lines[mid].time <= position) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  return low == 0 ? 0 : low - 1;
}

/// 保留原歌词提供的时长。缺失时依次尝试下一句起点和歌曲终点。
Duration? lyricDurationAt(
  List<LyricLine> lines,
  int index,
  Duration songDuration,
) {
  if (index < 0 || index >= lines.length) return null;
  final line = lines[index];
  if (line.duration != null) return line.duration;
  if (index + 1 < lines.length) {
    final gap = lines[index + 1].time - line.time;
    if (gap > Duration.zero) return gap;
  }
  return songDuration > line.time ? songDuration - line.time : null;
}
