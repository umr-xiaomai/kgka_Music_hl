import 'dart:collection';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/cover_service.dart';
import '../../services/netease_image_provider.dart';
import 'retryable_network_image.dart';

class Artwork extends StatelessWidget {
  const Artwork({
    super.key,
    this.url,
    required this.size,
    this.previewPixels,
    this.borderRadius = 8,
    this.icon = Icons.music_note_rounded,
  });

  final String? url;
  final double size;

  /// 播放页已为背景加载的原图尺寸。列表缩略图不额外请求预览。
  final int? previewPixels;

  final double borderRadius;
  final IconData icon;

  // 仅匹配酷狗专辑封面的尺寸段。接口模板入库时通常已展开为 480。
  static final _kugouCover = RegExp(
    r'^(https?://imge\.kugou\.com/stdmusic/)(?:\{size\}|\{SIZE\}|0|240|400|480)/',
  );

  static String _thumbnailUrl(String url, int pixels) {
    if (pixels > 150) return url;
    return url.replaceFirstMapped(_kugouCover, (match) => '${match[1]}150/');
  }

  /// 与封面组件共用解码尺寸和 ImageCache 键，取色不另发一次缩略图请求。
  static ImageProvider provider(String url, int width, int height) {
    final ImageProvider source;
    if (!kIsWeb && url.startsWith('content://')) {
      final albumId = int.tryParse(url.split('/').last);
      if (albumId == null || albumId <= 0) {
        throw const FormatException('无效的专辑封面');
      }
      source = _ContentAlbumArtProvider(albumId: albumId, sizePx: width);
    } else if (!kIsWeb && url.startsWith('file://')) {
      source = FileImage(File.fromUri(Uri.parse(url)));
    } else if (CoverService.isNeteaseImage(url)) {
      source = NeteaseImageProvider(CoverService.sized(url, width / 2) ?? url);
    } else {
      source = NetworkImage(
        _thumbnailUrl(url, width > height ? width : height),
      );
    }
    return ResizeImage.resizeIfNeeded(width, height, source);
  }

  @override
  Widget build(BuildContext context) {
    final child = _buildImage();
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: size.isFinite
          ? SizedBox.square(dimension: size, child: child)
          : SizedBox.expand(child: child),
    );
  }

  Widget _buildImage() {
    final imageUrl = url;
    final pixels = previewPixels;
    if (imageUrl == null || imageUrl.isEmpty) {
      return pixels == null ? _Fallback(icon: icon) : _playerPlaceholder();
    }
    if (imageUrl.startsWith('content://')) {
      return _ContentUriImage(
        uri: imageUrl,
        size: size,
        borderRadius: borderRadius,
        icon: icon,
      );
    }
    // 固定尺寸按 2 倍图取，铺满容器的大封面取 1024。
    final dimension = size.isFinite ? size : null;
    final full = dimension == null ? 1024 : (dimension * 2).round();
    if (pixels != null) return _withPreview(imageUrl, full, pixels);
    if (!kIsWeb && imageUrl.startsWith('file://')) {
      return Image.file(
        File.fromUri(Uri.parse(imageUrl)),
        fit: BoxFit.cover,
        width: dimension,
        height: dimension,
        cacheWidth: full,
        cacheHeight: full,
        errorBuilder: (_, _, _) => _Fallback(icon: icon),
      );
    }
    return RetryableNetworkImage(
      url: _thumbnailUrl(imageUrl, full),
      width: dimension,
      height: dimension,
      cacheWidth: full,
      cacheHeight: full,
      placeholderBuilder: (_) =>
          _ShimmerBox(size: size, borderRadius: borderRadius),
    );
  }

  Widget _playerPlaceholder() => ColoredBox(
    color: const Color(0x1FFFFFFF),
    child: Center(child: Icon(icon, color: Colors.white54, size: 48)),
  );

  Widget _withPreview(String url, int full, int pixels) {
    final preview = Image(
      image: provider(url, pixels, pixels),
      fit: BoxFit.cover,
      frameBuilder: (_, child, frame, sync) =>
          sync || frame != null ? child : _playerPlaceholder(),
      errorBuilder: (_, _, _) => _playerPlaceholder(),
    );
    return Image(
      image: provider(url, full, full),
      fit: BoxFit.cover,
      // 只在高清图尚未解码时订阅预览。命中高清缓存时不再绘制第二层。
      frameBuilder: (_, child, frame, sync) =>
          sync || frame != null ? child : preview,
      errorBuilder: (_, _, _) => preview,
    );
  }
}

/// 加载 content:// URI 的图片（用于本地音乐专辑封面）。
///
/// 通过按 `(albumId, sizePx)` 判等的 [ImageProvider] 直接接入 Flutter `ImageCache`，
/// 并合并并发同专辑通道请求与缓存无封面结果，避免同专辑多首歌曲同时滚入视口时
/// 产生 N 次重复 IPC 与 N 份重复位图解码。
class _ContentUriImage extends StatelessWidget {
  const _ContentUriImage({
    required this.uri,
    required this.size,
    required this.borderRadius,
    required this.icon,
  });

  final String uri;
  final double size;
  final double borderRadius;
  final IconData icon;

  int get _targetSizePx =>
      size.isFinite ? (size * 2).round().clamp(96, 512) : 512;

  @override
  Widget build(BuildContext context) {
    final albumId = int.tryParse(uri.split('/').last);
    if (albumId == null || albumId <= 0) {
      return _Fallback(icon: icon);
    }
    final sizePx = _targetSizePx;
    return Image(
      image: ResizeImage.resizeIfNeeded(
        sizePx,
        sizePx,
        _ContentAlbumArtProvider(albumId: albumId, sizePx: sizePx),
      ),
      fit: BoxFit.cover,
      width: size.isFinite ? size : null,
      height: size.isFinite ? size : null,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => _Fallback(icon: icon),
    );
  }
}

class _ContentAlbumArtProvider extends ImageProvider<_ContentAlbumArtProvider> {
  const _ContentAlbumArtProvider({required this.albumId, required this.sizePx});

  static const _channel = MethodChannel('kgka_music_hl/local_music');
  static const _maxMissingEntries = 256;
  static final Map<String, Future<Uint8List?>> _inflight = {};
  static final LinkedHashSet<int> _missingAlbumIds = LinkedHashSet();

  final int albumId;
  final int sizePx;

  @override
  Future<_ContentAlbumArtProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<_ContentAlbumArtProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    _ContentAlbumArtProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: 'content://albumart/${key.albumId}@${key.sizePx}',
    );
  }

  static Future<Uint8List?> _fetchBytes(int albumId, int sizePx) {
    if (_missingAlbumIds.contains(albumId)) {
      return Future.value(null);
    }
    final inflightKey = '$albumId@$sizePx';
    final existing = _inflight[inflightKey];
    if (existing != null) return existing;
    final future = _channel
        .invokeMethod<Uint8List>('getAlbumArt', {
          'albumId': albumId,
          'sizePx': sizePx,
        })
        .then((bytes) {
          if (bytes == null || bytes.isEmpty) {
            _missingAlbumIds.remove(albumId);
            _missingAlbumIds.add(albumId);
            while (_missingAlbumIds.length > _maxMissingEntries) {
              _missingAlbumIds.remove(_missingAlbumIds.first);
            }
            return null;
          }
          return bytes;
        })
        .whenComplete(() {
          _inflight.remove(inflightKey);
        });
    _inflight[inflightKey] = future;
    return future;
  }

  Future<ui.Codec> _loadAsync(
    _ContentAlbumArtProvider key,
    ImageDecoderCallback decode,
  ) async {
    final bytes = await _fetchBytes(key.albumId, key.sizePx);
    if (bytes == null || bytes.isEmpty) {
      throw StateError('Empty album art for albumId=${key.albumId}');
    }
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) =>
      other is _ContentAlbumArtProvider &&
      other.albumId == albumId &&
      other.sizePx == sizePx;

  @override
  int get hashCode => Object.hash(albumId, sizePx);
}

class _Fallback extends StatelessWidget {
  const _Fallback({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colorScheme.primary.withValues(alpha: .88),
            const Color(0xFF70D6FF),
            colorScheme.secondary.withValues(alpha: .72),
          ],
        ),
      ),
      child: Icon(icon, color: Colors.white, size: 28),
    );
  }
}

/// 图片加载时的占位效果（静态轻量渲染，避免多 Ticker 导致高刷滑动掉帧）。
class _ShimmerBox extends StatelessWidget {
  const _ShimmerBox({required this.size, required this.borderRadius});

  final double size;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseColor = isDark
        ? colorScheme.surfaceContainerHighest.withValues(alpha: 0.6)
        : colorScheme.surfaceContainer;

    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: baseColor,
          borderRadius: BorderRadius.circular(borderRadius),
        ),
        child: SizedBox(
          width: size.isFinite ? size : null,
          height: size.isFinite ? size : null,
        ),
      ),
    );
  }
}
