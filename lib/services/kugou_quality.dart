import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../core/api_client.dart';
import '../models/music_models.dart';
import 'music_api.dart';

/// 单次取链内逐档尝试，不把低档结果带到下次点歌。
extension KugouQuality on MusicApi {
  Future<(PlayUrl, AudioQuality)> resolveKugou(
    Song song,
    AudioQuality requested, {
    bool allowFallback = true,
    bool hashOnly = false,
    bool Function()? cancelled,
  }) async {
    PlayUrl? substitute;
    for (var index = requested.index; index >= 0; index--) {
      final quality = AudioQuality.values[index];
      if (cancelled?.call() == true) break;
      try {
        final result = await songUrl(
          song,
          quality: quality,
          hashOnly: hashOnly,
        );
        if (result.url.isEmpty) {
          if (!allowFallback || substitute != null) break;
          continue;
        }
        if (quality == AudioQuality.lossless && result.isLossy) {
          if (!allowFallback) throw ApiException('未取得无损音源');
          substitute = result;
          if ((result.kbps ?? 0) >= 320) return (result, AudioQuality.high);
          continue;
        }
        if (substitute != null &&
            (substitute.kbps ?? 0) > (result.kbps ?? 0) &&
            result.kbps != null) {
          break;
        }
        return (result, quality);
      } catch (error) {
        if (!allowFallback ||
            index == 0 ||
            error is IOException ||
            error is TimeoutException ||
            error is http.ClientException ||
            error is ApiException ||
            (error is Error && error is! StateError)) {
          rethrow;
        }
        if (substitute != null) break;
      }
    }
    if (substitute != null) {
      // 高品请求未能提供更好的地址时，保留已有的有损音源。
      // 未提供码率时按标准档处理，避免误入无损缓存或被下载器拒绝。
      return (
        substitute,
        (substitute.kbps ?? 0) > 128 ? AudioQuality.high : AudioQuality.standard,
      );
    }
    return (PlayUrl(url: '', hash: song.hash), requested);
  }
}
