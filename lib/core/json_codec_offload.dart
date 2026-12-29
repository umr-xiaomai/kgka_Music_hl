import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

dynamic _decodeJsonEntry(String source) => jsonDecode(source);

dynamic _decodeUtf8JsonEntry((Uint8List, bool) args) =>
    jsonDecode(utf8.decode(args.$1, allowMalformed: args.$2));

String _encodeJsonEntry(Object? value) => jsonEncode(value);

/// Shared thresholded JSON codec offload helper.
///
/// Offloads large JSON decoding (>= 128 KiB) and large JSON encoding
/// (>= 200 items heuristic) to a background isolate via [compute], while
/// keeping small payloads synchronous on the calling isolate to preserve
/// `FakeAsync` / `pumpAndSettle` determinism and avoid isolate overhead.
class JsonCodecOffload {
  const JsonCodecOffload._();

  /// Minimum string code-unit length or byte length to offload decoding.
  static const int decodeThresholdBytes = 128 * 1024;

  /// Minimum collection item count heuristic to offload encoding.
  static const int encodeItemThreshold = 200;

  /// Returns whether decoding [source] meets the isolate offload threshold.
  static bool shouldOffloadDecodeString(String source) =>
      source.length >= decodeThresholdBytes;

  /// Returns whether UTF-8 + JSON decoding [bytes] meets the offload threshold.
  static bool shouldOffloadDecodeBytes(Uint8List bytes) =>
      bytes.length >= decodeThresholdBytes;

  /// Cheap, non-serializing size heuristic for deciding whether to offload
  /// [jsonEncode] to a background isolate.
  static bool shouldOffloadEncode(Object? value, {int maxDepth = 3}) {
    if (value is List) {
      if (value.length >= encodeItemThreshold) return true;
      if (maxDepth <= 0) return false;
      for (final item in value) {
        if (item is List && item.length >= encodeItemThreshold) return true;
        if (item is String && item.length >= decodeThresholdBytes) return true;
      }
      return false;
    }
    if (value is Map) {
      if (value.length >= encodeItemThreshold) return true;
      if (maxDepth <= 0) return false;
      for (final v in value.values) {
        if (v is String && v.length >= decodeThresholdBytes) return true;
        if (v is List || v is Map) {
          if (shouldOffloadEncode(v, maxDepth: maxDepth - 1)) return true;
        }
      }
      return false;
    }
    if (value is String) {
      return value.length >= decodeThresholdBytes;
    }
    return false;
  }

  /// Returns true if [bytes] is empty or contains only ASCII whitespace.
  static bool isBlankUtf8(Uint8List bytes) {
    for (var i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      if (b != 0x20 && b != 0x09 && b != 0x0a && b != 0x0d) {
        return false;
      }
    }
    return true;
  }

  static bool _isInFakeAsyncZone() {
    var isFake = false;
    assert(() {
      final timer = Zone.current.createTimer(Duration.zero, () {});
      timer.cancel();
      isFake = timer.runtimeType.toString().contains('Fake');
      return true;
    }());
    return isFake;
  }

  /// Decodes a JSON string, offloading to [compute] when large.
  static Future<dynamic> decodeJson(String source) {
    if (shouldOffloadDecodeString(source) && !_isInFakeAsyncZone()) {
      return compute(_decodeJsonEntry, source);
    }
    return Future<dynamic>.sync(() => jsonDecode(source));
  }

  /// Decodes UTF-8 bytes and parses JSON, offloading to [compute] when large.
  static Future<dynamic> decodeUtf8Json(
    Uint8List bytes, {
    bool allowMalformed = false,
  }) {
    if (shouldOffloadDecodeBytes(bytes) && !_isInFakeAsyncZone()) {
      return compute(_decodeUtf8JsonEntry, (bytes, allowMalformed));
    }
    return Future<dynamic>.sync(
      () => jsonDecode(utf8.decode(bytes, allowMalformed: allowMalformed)),
    );
  }

  /// Encodes a JSON-compatible object, offloading to [compute] when large.
  static Future<String> encodeJson(Object? value) {
    if (shouldOffloadEncode(value) && !_isInFakeAsyncZone()) {
      return compute(_encodeJsonEntry, value);
    }
    return Future<String>.sync(() => jsonEncode(value));
  }
}
