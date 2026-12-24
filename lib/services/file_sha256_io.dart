import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('kgka_music_hl/download_digest');

/// 只负责读文件和计算 SHA-256。文件是否仍属当前任务由 DownloadOwnership 复核。
Future<String> fileSha256(String path, {Duration? idleTimeout}) async {
  if (idleTimeout != null && idleTimeout <= Duration.zero) {
    throw TimeoutException('Read timed out', idleTimeout);
  }
  // Android 端统一走原生硬件加速 MessageDigest（含按块空闲超时保护）。
  if (Platform.isAndroid) {
    try {
      final int? timeoutMs = idleTimeout == null
          ? null
          : (idleTimeout.inMilliseconds > 0 ? idleTimeout.inMilliseconds : 1);
      final Object args = timeoutMs == null
          ? path
          : <String, Object>{
              'path': path,
              'idleTimeoutMs': timeoutMs,
            };
      final bytes = await _channel.invokeMethod<Uint8List>('sha256', args);
      if (bytes == null || bytes.length != 32) {
        throw FileSystemException('Invalid SHA-256 response', path);
      }
      return Digest(bytes).toString();
    } on MissingPluginException {
      // 后台引擎可能尚未注册 Activity 的通道，仍须完整校验。
    } on PlatformException catch (error) {
      if (error.code == 'digest_timeout') {
        throw TimeoutException(error.message ?? 'Read timed out', idleTimeout);
      }
      throw FileSystemException(error.message ?? 'Cannot hash file', path);
    }
  }
  return Isolate.run(() => _readDigest(path, idleTimeout));
}

Future<String> _readDigest(String path, Duration? idleTimeout) async {
  final source = File(path).openRead();
  final bytes = idleTimeout == null ? source : source.timeout(idleTimeout);
  if (!_commonCryptoAvailable) {
    return (await sha256.bind(bytes).first).toString();
  }

  // Apple SDK CommonDigest.h 中 CC_SHA256_CTX 的布局为
  // CC_LONG count[2], hash[8], wbuf[16]。每次调用只传入当前块，指针不逃逸。
  final state = Uint32List(2 + 8 + 16);
  final result = Uint8List(32);
  void check(int status) {
    if (status != 1) throw FileSystemException('SHA-256 failed', path);
  }

  check(_init(state.address));
  await for (final chunk in bytes) {
    final block = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    check(_update(state.address, block.address, block.length));
  }
  check(_finish(result.address, state.address));
  return Digest(result).toString();
}

final _commonCryptoAvailable =
    (Platform.isMacOS || Platform.isIOS) &&
    const [
      'CC_SHA256_Init',
      'CC_SHA256_Update',
      'CC_SHA256_Final',
    ].every(DynamicLibrary.process().providesSymbol);

@Native<Int32 Function(Pointer<Uint32>)>(symbol: 'CC_SHA256_Init', isLeaf: true)
external int _init(Pointer<Uint32> state);

@Native<Int32 Function(Pointer<Uint32>, Pointer<Uint8>, Uint32)>(
  symbol: 'CC_SHA256_Update',
  isLeaf: true,
)
external int _update(Pointer<Uint32> state, Pointer<Uint8> data, int length);

@Native<Int32 Function(Pointer<Uint8>, Pointer<Uint32>)>(
  symbol: 'CC_SHA256_Final',
  isLeaf: true,
)
external int _finish(Pointer<Uint8> digest, Pointer<Uint32> state);
