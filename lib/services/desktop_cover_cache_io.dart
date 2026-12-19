import 'dart:io';
import 'dart:typed_data';

String? writeCachedCover(String directoryPath, Uint8List bytes) {
  // FNV-1a 64-bit 轻量哈希按封面字节去重（同专辑共用同一缓存图）。
  var hash = 0xcbf29ce484222325;
  final step = bytes.length > 4096 ? bytes.length ~/ 4096 : 1;
  for (var i = 0; i < bytes.length; i += step) {
    hash ^= bytes[i];
    hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
  }
  hash ^= bytes.length;
  final isPng =
      bytes.length >= 4 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47;
  final ext = isPng ? 'png' : 'jpg';
  final file = File(
    '$directoryPath${Platform.pathSeparator}cover_${hash.toRadixString(16)}.$ext',
  );
  try {
    if (!file.existsSync() || file.lengthSync() == 0) {
      final temp = File('${file.path}.tmp.$pid');
      temp.writeAsBytesSync(bytes, flush: true);
      temp.renameSync(file.path);
    }
    return file.uri.toString();
  } catch (_) {
    return null;
  }
}
