import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../controllers/auth_controller.dart';
import '../controllers/player_controller.dart';
import '../services/music_api.dart';
import '../services/playback_guard.dart';
import '../ui/widgets/toast.dart';

/// 处理 AI / 外部唤起的 Deep Link（URL Scheme: kgka://）。
///
/// 支持协议：
/// - kgka://play?keyword=周杰伦 (自动搜索并播放第一首)
/// - kgka://play?song=七里香
/// - kgka://control?action=next | prev | toggle | play | pause (控制播控)
/// - kgka://search?keyword=周杰伦 (打开搜索)
/// - kgka://player (打开播放页，小部件长按/封面点击使用)
/// - kgka://favorite (已停用：桌面小部件收藏统一走后台 MediaSession 自定义动作，
///   外部 URL Scheme 不允许直接触发收藏写操作)
class DeepLinkService {
  static const _channel = MethodChannel('kgka_music_hl/deep_link');
  static bool _initialized = false;

  /// 初始化监听原生发送的 Deep Link。
  static void initialize({
    required PlayerController player,
    required MusicApi api,
    AuthController? auth,
    Future<void>? playbackRestored,
    VoidCallback? onOpenPlayer,
    ValueChanged<String>? onOpenSearch,
  }) {
    if (_initialized) return;
    _initialized = true;

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onDeepLink') {
        final link = call.arguments as String?;
        if (link != null) {
          await handleLink(
            link,
            player: player,
            api: api,
            auth: auth,
            playbackRestored: playbackRestored,
            onOpenPlayer: onOpenPlayer,
            onOpenSearch: onOpenSearch,
          );
        }
      }
    });

    // 检查冷启动传入的初始链接
    unawaited(
      _channel
          .invokeMethod<String>('getInitialLink')
          .then((link) {
            if (link != null && link.isNotEmpty) {
              handleLink(
                link,
                player: player,
                api: api,
                auth: auth,
                playbackRestored: playbackRestored,
                onOpenPlayer: onOpenPlayer,
                onOpenSearch: onOpenSearch,
              );
            }
          })
          .catchError((_) {}),
    );
  }

  /// 解析并执行 Deep Link 指令。
  static Future<void> handleLink(
    String link, {
    required PlayerController player,
    required MusicApi api,
    AuthController? auth,
    Future<void>? playbackRestored,
    VoidCallback? onOpenPlayer,
    ValueChanged<String>? onOpenSearch,
  }) async {
    try {
      final uri = Uri.tryParse(link);
      if (uri == null || uri.scheme != 'kgka') return;

      final actionHost = uri.host.toLowerCase();
      final params = uri.queryParameters;

      if (actionHost == 'search') {
        onOpenSearch?.call(params['keyword']?.trim() ?? '');
      } else if (actionHost == 'play') {
        if (auth != null) {
          if (auth.isRestoring) {
            try {
              await auth.localCredentialsRestored.timeout(
                const Duration(seconds: 5),
              );
            } catch (_) {}
          }
          if (!auth.isLoggedIn) {
            Toast.info('请先登录后再通过外部链接点播');
            return;
          }
        }
        final query =
            params['keyword'] ??
            params['song'] ??
            params['q'] ??
            params['title'];
        if (query != null && query.trim().isNotEmpty) {
          final songs = await api.searchSongs(query.trim(), pageSize: 10);
          if (songs.isNotEmpty) {
            // 外部唤起按 externalLink 过闸门：疑似外放态（只连通话
            // 通道的蓝牙/路由未确认）拒绝，防网页/第三方 App 静默外放。
            await player.playSong(
              songs.first,
              queue: songs,
              playOrigin: PlayOrigin.externalLink,
            );
          }
        }
      } else if (actionHost == 'control') {
        if (playbackRestored != null && player.currentSong == null) {
          try {
            await playbackRestored.timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
        final cmd = (params['action'] ?? params['cmd'])?.toLowerCase();
        switch (cmd) {
          case 'next':
            await player.externalSkip();
            break;
          case 'prev':
          case 'previous':
            await player.externalSkip(back: true);
            break;
          case 'play':
            await player.play(origin: PlayOrigin.externalLink);
            break;
          case 'pause':
            await player.pause();
            break;
          case 'toggle':
            await player.togglePlay(origin: PlayOrigin.externalLink);
            break;
        }
      } else if (actionHost == 'player') {
        // 小部件封面/长按：打开播放页。
        onOpenPlayer?.call();
      } else if (actionHost == 'favorite') {
        // Android 桌面小部件已迁移到后台 MediaSession 自定义动作（WidgetFavoriteReceiver），
        // 外部 URL Scheme（含浏览器、第三方 App 与桌面命令）一律禁止触发远端收藏写操作。
        debugPrint(
          '[DeepLinkService] blocked external favorite mutation on '
          '${defaultTargetPlatform.name}',
        );
        Toast.info('为防止外部链接误改收藏，请在应用内点击收藏');
        return;
      }
    } on PlaylistWriteUnconfirmed catch (error) {
      Toast.info(error.message);
    } catch (e) {
      debugPrint('[DeepLinkService] handleLink error: $e');
    }
  }
}
