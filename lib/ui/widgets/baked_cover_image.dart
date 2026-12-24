import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../services/cover_service.dart';
import '../../services/netease_image_provider.dart';

/// 把颜色滤镜与高斯模糊一次性烘焙进缓存图片的全屏背景图。
///
/// 为什么不在渲染时做：
/// - `ColorFiltered` 会引入独立的 `ColorFilterLayer`，播放页滑入/滑出
///   过渡期间每帧都会被重新离屏合成，真机（Impeller）实测单帧 30~50ms；
/// - `Paint.colorFilter` / `Paint.imageFilter` 在动画中虽然很快，但真机
///   上图片图层销毁时仍会出现约 50ms 的 raster 尖峰；
/// - 背景封面在播放期间是静态的，把去饱和 + 模糊预烘焙成一张小图后，
///   动画期间每帧只绘制一张普通贴图（约 2~4ms），且与原
///   `ImageFiltered` + `ColorFiltered` 的视觉效果一致。
class BakedCoverImage extends StatefulWidget {
  const BakedCoverImage({
    super.key,
    required this.url,
    this.colorFilter,
    this.blurSigma = 0,
    this.decodeWidth = 720,
    this.decodeHeight = 720,
    this.fit = BoxFit.cover,
    this.filterQuality = FilterQuality.low,
  });

  final String url;
  final ColorFilter? colorFilter;

  /// 烘焙时应用到源图上的高斯模糊半径（解码后图片像素）。
  final double blurSigma;
  final int decodeWidth;
  final int decodeHeight;
  final BoxFit fit;
  final FilterQuality filterQuality;

  @override
  State<BakedCoverImage> createState() => _BakedCoverImageState();
}

class _BakedCoverImageState extends State<BakedCoverImage> {
  ui.Image? _image;
  int _generation = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _load();
  }

  @override
  void didUpdateWidget(covariant BakedCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.decodeWidth != widget.decodeWidth ||
        oldWidget.decodeHeight != widget.decodeHeight ||
        oldWidget.blurSigma != widget.blurSigma ||
        oldWidget.colorFilter != widget.colorFilter) {
      _load();
    }
  }

  @override
  void dispose() {
    _generation++;
    final old = _image;
    _image = null;
    _disposeAfterFrame(old);
    super.dispose();
  }

  String get _cacheKey =>
      '${widget.url}|${widget.decodeWidth}x${widget.decodeHeight}'
      '|${widget.blurSigma.toStringAsFixed(2)}|${widget.colorFilter}';

  void _load() {
    final generation = ++_generation;
    final cached = _BakedCoverCache.peek(_cacheKey);
    if (cached != null) {
      final old = _image;
      _image = cached;
      _disposeAfterFrame(old);
      return;
    }
    final url = widget.url;
    final decodeWidth = widget.decodeWidth;
    final decodeHeight = widget.decodeHeight;
    final blurSigma = widget.blurSigma;
    final colorFilter = widget.colorFilter;
    unawaited(() async {
      try {
        final image = await _BakedCoverCache.obtain(
          _cacheKey,
          () => _bakeCover(
            url: url,
            decodeWidth: decodeWidth,
            decodeHeight: decodeHeight,
            blurSigma: blurSigma,
            colorFilter: colorFilter,
          ),
        );
        if (!mounted || generation != _generation) {
          image.dispose();
          return;
        }
        setState(() {
          final old = _image;
          _image = image;
          _disposeAfterFrame(old);
        });
      } catch (_) {
        // 加载或烘焙失败时保持空白，由外层渐变兜底背景显示。
      }
    }());
  }

  void _disposeAfterFrame(ui.Image? image) {
    if (image == null) return;
    SchedulerBinding.instance.addPostFrameCallback(
      (_) => image.dispose(),
      debugLabel: 'BakedCoverImage.disposeOld',
    );
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) return const SizedBox.expand();
    return SizedBox.expand(
      child: CustomPaint(
        painter: _BakedCoverPainter(
          image: image,
          fit: widget.fit,
          filterQuality: widget.filterQuality,
        ),
      ),
    );
  }
}

class _BakedCoverPainter extends CustomPainter {
  const _BakedCoverPainter({
    required this.image,
    required this.fit,
    required this.filterQuality,
  });

  final ui.Image image;
  final BoxFit fit;
  final FilterQuality filterQuality;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    paintImage(
      canvas: canvas,
      rect: Offset.zero & size,
      image: image,
      fit: fit,
      filterQuality: filterQuality,
    );
  }

  @override
  bool shouldRepaint(covariant _BakedCoverPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.fit != fit ||
        oldDelegate.filterQuality != filterQuality;
  }
}

/// 烘焙结果的小型 LRU 缓存（持有原图句柄；组件侧使用 clone）。
class _BakedCoverCache {
  static const _maxEntries = 6;
  static final LinkedHashMap<String, ui.Image> _images = LinkedHashMap();
  static final Map<String, Future<ui.Image>> _inflight = {};

  static ui.Image? peek(String key) {
    final image = _images.remove(key);
    if (image == null) return null;
    _images[key] = image;
    return image.clone();
  }

  static Future<ui.Image> obtain(String key, Future<ui.Image> Function() bake) {
    final pending = _inflight[key];
    if (pending != null) {
      return pending.then((_) {
        final cached = peek(key);
        if (cached != null) return cached;
        return obtain(key, bake);
      });
    }
    final completer = Completer<ui.Image>();
    _inflight[key] = completer.future;
    bake().then(
      (image) {
        _inflight.remove(key);
        _images.remove(key)?.dispose();
        _images[key] = image;
        while (_images.length > _maxEntries) {
          final evictKey = _images.keys.first;
          _images.remove(evictKey)?.dispose();
        }
        // 只把缓存主句柄通过 _images 持有；每个调用方各自获取独立 clone，
        // 避免并发调用方共享同一 clone 时一方先 dispose 导致另一方异常。
        completer.complete(image.clone());
      },
      onError: (Object error, StackTrace stackTrace) {
        _inflight.remove(key);
        completer.completeError(error, stackTrace);
      },
    );
    return completer.future;
  }
}

Future<ui.Image> _bakeCover({
  required String url,
  required int decodeWidth,
  required int decodeHeight,
  required double blurSigma,
  required ColorFilter? colorFilter,
}) async {
  final provider = _resolveProvider(url, decodeWidth, decodeHeight);
  final imageInfo = await _firstImageInfo(provider);
  final source = imageInfo.image.clone();
  try {
    return await _bakeImage(
      source,
      blurSigma: blurSigma,
      colorFilter: colorFilter,
    );
  } finally {
    source.dispose();
    imageInfo.dispose();
  }
}

ImageProvider _resolveProvider(String url, int decodeWidth, int decodeHeight) {
  if (!kIsWeb && url.startsWith('content://')) {
    final targetPx = (decodeWidth > decodeHeight ? decodeWidth : decodeHeight)
        .clamp(128, 720);
    return ResizeImage(
      _AndroidContentAlbumArtProvider(uri: url, sizePx: targetPx),
      width: decodeWidth,
      height: decodeHeight,
    );
  }
  if (!kIsWeb && url.startsWith('file://')) {
    return ResizeImage(
      FileImage(File.fromUri(Uri.parse(url))),
      width: decodeWidth,
      height: decodeHeight,
    );
  }
  final targetSize = decodeWidth / 2;
  final resolvedUrl = CoverService.sized(url, targetSize) ?? url;
  if (CoverService.isNeteaseImage(resolvedUrl)) {
    return ResizeImage.resizeIfNeeded(
      decodeWidth,
      decodeHeight,
      NeteaseImageProvider(resolvedUrl),
    );
  }
  return ResizeImage(
    NetworkImage(resolvedUrl),
    width: decodeWidth,
    height: decodeHeight,
  );
}

Future<ImageInfo> _firstImageInfo(ImageProvider provider) {
  final completer = Completer<ImageInfo>();
  late final ImageStreamListener listener;
  final stream = provider.resolve(ImageConfiguration.empty);
  listener = ImageStreamListener(
    (info, synchronousCall) {
      stream.removeListener(listener);
      if (completer.isCompleted) {
        info.dispose();
        return;
      }
      // ImageStreamCompleter 已为本监听器克隆独立句柄，直接转交调用方释放。
      completer.complete(info);
    },
    onError: (Object error, StackTrace? stackTrace) {
      stream.removeListener(listener);
      if (completer.isCompleted) return;
      completer.completeError(error, stackTrace ?? StackTrace.current);
    },
  );
  stream.addListener(listener);
  return completer.future;
}

Future<ui.Image> _bakeImage(
  ui.Image source, {
  required double blurSigma,
  required ColorFilter? colorFilter,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final paint = Paint();
  if (colorFilter != null) {
    paint.colorFilter = colorFilter;
  }
  if (blurSigma > 0) {
    paint.imageFilter = ui.ImageFilter.blur(
      sigmaX: blurSigma,
      sigmaY: blurSigma,
    );
  }
  canvas.drawImage(source, Offset.zero, paint);
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(source.width, source.height);
  } finally {
    picture.dispose();
  }
}

/// Android 本地音乐 `content://` 专辑封面的 ImageProvider，供全屏模糊背景复用。
class _AndroidContentAlbumArtProvider
    extends ImageProvider<_AndroidContentAlbumArtProvider> {
  const _AndroidContentAlbumArtProvider({
    required this.uri,
    required this.sizePx,
  });

  static const _channel = MethodChannel('kgka_music_hl/local_music');

  final String uri;
  final int sizePx;

  @override
  Future<_AndroidContentAlbumArtProvider> obtainKey(
    ImageConfiguration configuration,
  ) {
    return SynchronousFuture<_AndroidContentAlbumArtProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    _AndroidContentAlbumArtProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: key.uri,
    );
  }

  Future<ui.Codec> _loadAsync(
    _AndroidContentAlbumArtProvider key,
    ImageDecoderCallback decode,
  ) async {
    final albumId = int.tryParse(key.uri.split('/').last);
    if (albumId == null || albumId <= 0) {
      throw StateError('Invalid album art URI: ${key.uri}');
    }
    final bytes = await _channel.invokeMethod<Uint8List>(
      'getAlbumArt',
      {'albumId': albumId, 'sizePx': key.sizePx},
    );
    if (bytes == null || bytes.isEmpty) {
      throw StateError('Empty album art for ${key.uri}');
    }
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) =>
      other is _AndroidContentAlbumArtProvider &&
      other.uri == uri &&
      other.sizePx == sizePx;

  @override
  int get hashCode => Object.hash(uri, sizePx);
}
