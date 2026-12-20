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
      final kbps = substitute.kbps;
      return (
        substitute,
        kbps != null && kbps <= 128 ? AudioQuality.standard : requested,
      );
    }
    return (PlayUrl(url: '', hash: song.hash), requested);
  }
}
