import 'dart:async';
import 'dart:io';

import '../models/music_models.dart';

/// 一次完整顺播的临时副本。随播放流写入，磁盘停滞或失败只放弃缓存。
class PlaybackCapture {
  PlaybackCapture(this.song, this.quality, this.length, this._directory);

  final Song song;
  final AudioQuality quality;
  final int length;
  final Future<Directory> Function() _directory;
  final _chunks = StreamController<List<int>>();
  int _queued = 0;
  Completer<void>? _drained;
  int _received = 0;
  bool _cancelled = false;
  Future<File?>? _writer;
  Directory? _folder;
  File? _part;

  /// HEAD、探测区间、跳播和并发重读都不参与拼接。
  bool start() {
    if (_cancelled || _writer != null) return false;
    _writer = _write();
    return true;
  }

  void add(List<int> bytes) {
    if (_cancelled || _chunks.isClosed) return;
    _received += bytes.length;
    _queued += bytes.length;
    if (_received > length) {
      unawaited(discard());
      return;
    }
    _chunks.add(bytes);
  }

  // 收齐后不会再积压，让末块异步写完，播放器无需等待落盘。
  // 传输中积压达到 1 MiB 时短暂让 I/O 追上，超时只放弃副本。
  Future<void>? get backpressure {
    if (_cancelled || _received == length || _queued < 1024 * 1024) return null;
    final drained = _drained = Completer<void>();
    return drained.future.timeout(
      const Duration(milliseconds: 50),
      onTimeout: () {
        unawaited(discard());
      },
    );
  }

  void _resume() {
    _drained?.complete();
    _drained = null;
  }

  void finish() {
    if (_received != length) {
      unawaited(discard());
    } else if (!_chunks.isClosed) {
      unawaited(_chunks.close());
    }
  }

  Future<File?> get completed async {
    final file = await _writer;
    return _cancelled ? null : file;
  }

  Future<File?> _write() async {
    try {
      final root = await _directory();
      if (_cancelled) return null;
      final folder = _folder = await root.createTemp('.stream-');
      final part = _part = File('${folder.path}/audio.part');
      final output = await part.open(mode: FileMode.write);
      try {
        await for (final chunk in _chunks.stream) {
          if (_cancelled) break;
          await output.writeFrom(chunk);
          _queued -= chunk.length;
          if (_queued < 512 * 1024) _resume();
        }
      } finally {
        await output.close();
      }
      if (!_cancelled && await part.length() == length) return part;
    } catch (_) {
      // 临时目录不可用或磁盘已满时，不再接收后续块。
      unawaited(discard());
    }
    return null;
  }

  Future<void>? _cleanup;
  Future<void> discard() => _cleanup ??= _discard();

  Future<void> _discard() async {
    _cancelled = true;
    _resume();
    if (!_chunks.isClosed) unawaited(_chunks.close());
    await _writer;
    // 发布成功后 .part 已被移走，只清理由本次创建的临时路径。
    try {
      if (await _part?.exists() == true) await _part!.delete();
      await _folder?.delete();
    } on FileSystemException {
      // 系统也可能先行回收临时目录。
    }
  }
}
