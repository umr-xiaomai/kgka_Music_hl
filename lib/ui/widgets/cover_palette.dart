import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 从封面图提取代表色（偏向中间调的平均色），用于让卡片背景随封面变色。
class CoverPalette {
  CoverPalette._();

  static final Map<String, Future<Color?>> _cache = {};
  static const _maxCacheEntries = 200;

  /// 提取封面主色；加载失败或不支持的地址返回 null。
  static Future<Color?> colorFor(String? url) {
    if (url == null || url.isEmpty || url.startsWith('content://')) {
      return Future.value(null);
    }
    if (_cache.length > _maxCacheEntries) {
      _cache.clear();
    }
    return _cache.putIfAbsent(url, () => _extract(url));
  }

  static Future<Color?> _extract(String url) {
    final completer = Completer<Color?>();
    // 只取 64px 缩略图做取色：避免为了一张卡片的主色解码整张原图，
    // 否则封面较大时会占满图片缓存并造成掉帧。
    final provider = ResizeImage(
      NetworkImage(url),
      width: 64,
      height: 64,
      policy: ResizeImagePolicy.fit,
    );
    final stream = provider.resolve(const ImageConfiguration());
    late final ImageStreamListener listener;

    listener = ImageStreamListener(
      (info, _) async {
        stream.removeListener(listener);
        if (completer.isCompleted) return;
        try {
          final image = info.image;
          final width = image.width;
          final height = image.height;
          if (width <= 0 || height <= 0) {
            completer.complete(null);
            return;
          }
          final bytes = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          if (bytes == null) {
            completer.complete(null);
            return;
          }
          final data = bytes.buffer.asUint8List();
          final stepX = (width / 16).ceil().clamp(1, width);
          final stepY = (height / 16).ceil().clamp(1, height);
          var r = 0.0;
          var g = 0.0;
          var b = 0.0;
          var total = 0.0;
          // 只采样画面中心区域，避免边缘留白/黑边主导颜色。
          for (var y = height ~/ 4; y < height * 3 ~/ 4; y += stepY) {
            for (var x = width ~/ 4; x < width * 3 ~/ 4; x += stepX) {
              final idx = (y * width + x) * 4;
              if (idx + 3 >= data.length) continue;
              if (data[idx + 3] < 26) continue;
              final pr = data[idx].toDouble();
              final pg = data[idx + 1].toDouble();
              final pb = data[idx + 2].toDouble();
              final luminance = pr * .299 + pg * .587 + pb * .114;
              // 中间调权重更高，避免纯黑/纯白拉灰整体色调。
              final weight = 1.0 - (luminance - 128).abs() / 128 * .6;
              r += pr * weight;
              g += pg * weight;
              b += pb * weight;
              total += weight;
            }
          }
          if (total <= 0) {
            completer.complete(null);
            return;
          }
          completer.complete(
            Color.fromARGB(
              255,
              (r / total).round(),
              (g / total).round(),
              (b / total).round(),
            ),
          );
        } catch (_) {
          if (!completer.isCompleted) completer.complete(null);
        }
      },
      onError: (_, _) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete(null);
      },
    );
    stream.addListener(listener);
    return completer.future;
  }
}
