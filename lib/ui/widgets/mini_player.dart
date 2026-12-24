import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import '../../services/cover_service.dart';
import '../design_tokens.dart';
import '../pages/player_page.dart';
import 'favorite_button.dart';
import 'cover_palette.dart';
import 'song_artwork.dart';
import 'state_selector.dart';

/// 全局紧凑迷你播放器。
///
/// 用封面缩略图给胶囊背景着色，主要入口和原有手势不变：
/// 点击打开播放器，长按切换播放状态。
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({
    super.key,
    required this.player,
    required this.auth,
    this.onOpenPlayer,
  });

  final PlayerController player;
  final AuthController auth;
  final VoidCallback? onOpenPlayer;

  void _openPlayerByRoute(BuildContext context) {
    Navigator.of(context).push(PlayerRoute(player, auth));
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    if (size.width > size.height && ThemeController.instance.carModeEnabled) {
      return const SizedBox.shrink();
    }

    return ListenableSelector<
      ({
        String songKey,
        bool isPlaying,
        bool isBuffering,
        bool isPreparing,
        bool showFavorite,
      })?
    >(
      listenable: player,
      selector: () {
        final song = player.currentSong;
        if (song == null) return null;
        return (
          songKey:
              '${song.source.name}|${song.id}|${song.albumAudioId}|${song.hash}|${song.title}|${song.artist}|${song.coverUrl}',
          isPlaying: player.isPlaying,
          isBuffering: player.isBuffering,
          isPreparing: player.isPreparing,
          showFavorite: player.showMiniPlayerFavorite,
        );
      },
      builder: (context, _, _) {
        final song = player.currentSong;
        if (song == null) {
          return const SizedBox.shrink();
        }

        final colorScheme = Theme.of(context).colorScheme;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final inverseFill = isDark ? Colors.white : const Color(0xFF111216);
        final inverseInk = isDark ? const Color(0xFF111216) : Colors.white;
        final openPlayer = onOpenPlayer ?? () => _openPlayerByRoute(context);
        final cover = CoverService.instance.resolveSync(song);
        // SongArtwork 补取封面时只会重建自身，底色也要等同一个请求返回。
        Future<Color?> tint(String? url) =>
            CoverPalette.colorFor(url, thumbnailPixels: 100);
        final tintFuture = cover != null
            ? tint(cover)
            : song.source == SongSource.netease
            ? CoverService.instance.resolve(song).then(tint)
            : null;

        return Align(
          alignment: Alignment.bottomCenter,
          // 作为 Scaffold 底栏时只占播放器本身的高度，避免列表为整屏留白。
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: RepaintBoundary(
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    boxShadow: AppShadow.floating,
                  ),
                  child: Material(
                    color: colorScheme.surface.withValues(alpha: .96),
                    surfaceTintColor: Colors.transparent,
                    shape: StadiumBorder(
                      side: BorderSide(color: colorScheme.outlineVariant),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: openPlayer,
                      onLongPress: () {
                        HapticFeedback.lightImpact();
                        unawaited(player.togglePlay());
                      },
                      child: SizedBox(
                        height: 68,
                        child: Stack(
                          children: [
                            if (tintFuture != null)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: FutureBuilder<Color?>(
                                    key: ValueKey(cover ?? song),
                                    future: tintFuture,
                                    builder: (_, snapshot) {
                                      final color = snapshot.data;
                                      if (color == null) {
                                        return const SizedBox.shrink();
                                      }
                                      return DecoratedBox(
                                        decoration: BoxDecoration(
                                          gradient: LinearGradient(
                                            colors: [
                                              color.withValues(
                                                alpha: isDark ? .24 : .16,
                                              ),
                                              color.withValues(alpha: .04),
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(10, 8, 8, 9),
                              child: Row(
                                children: [
                                  SongArtwork(
                                    song: song,
                                    size: 50,
                                    borderRadius: 12,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Semantics(
                                      label: '${song.title}，${song.artist}',
                                      child: ExcludeSemantics(
                                        child: RichText(
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          textScaler: MediaQuery.textScalerOf(
                                            context,
                                          ).clamp(maxScaleFactor: 1.2),
                                          text: TextSpan(
                                            children: [
                                              TextSpan(
                                                text: song.title,
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .titleSmall
                                                    ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      height: 1.16,
                                                    ),
                                              ),
                                              TextSpan(
                                                text: '\n${song.artist}',
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .bodySmall
                                                    ?.copyWith(
                                                      color: colorScheme
                                                          .onSurfaceVariant,
                                                      height: 1.2,
                                                    ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  // 可在设置中关闭收藏按钮（issue #206：误触率高）。
                                  if (player.showMiniPlayerFavorite)
                                    FavoriteIconButton(
                                      song: song,
                                      auth: auth,
                                      size: 36,
                                      iconSize: 19,
                                    ),
                                  SizedBox.square(
                                    dimension: 38,
                                    child: IconButton(
                                      tooltip: player.isPlaying ? '暂停' : '播放',
                                      padding: EdgeInsets.zero,
                                      constraints:
                                          const BoxConstraints.tightFor(
                                            width: 38,
                                            height: 38,
                                          ),
                                      style: IconButton.styleFrom(
                                        backgroundColor: inverseFill,
                                        foregroundColor: inverseInk,
                                      ),
                                      onPressed: player.isPreparing
                                          ? null
                                          : () =>
                                                unawaited(player.togglePlay()),
                                      icon: player.isBuffering
                                          ? SizedBox.square(
                                              dimension: 16,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: inverseInk,
                                              ),
                                            )
                                          : Icon(
                                              player.isPlaying
                                                  ? Icons.pause_rounded
                                                  : Icons.play_arrow_rounded,
                                              size: 22,
                                            ),
                                    ),
                                  ),
                                  SizedBox.square(
                                    dimension: 38,
                                    child: IconButton(
                                      tooltip: '下一首',
                                      padding: EdgeInsets.zero,
                                      constraints:
                                          const BoxConstraints.tightFor(
                                            width: 38,
                                            height: 38,
                                          ),
                                      onPressed: player.isPreparing
                                          ? null
                                          : () => unawaited(player.next()),
                                      icon: const Icon(
                                        Icons.skip_next_rounded,
                                        size: 23,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Positioned(
                              left: 26,
                              right: 26,
                              bottom: 3,
                              child: RepaintBoundary(
                                child: TickerAwareListenableBuilder(
                                  listenable: player.positionNotifier,
                                  builder: (context, _) {
                                    final durationMs =
                                        player.duration.inMilliseconds;
                                    final positionMs = player
                                        .positionNotifier
                                        .value
                                        .inMilliseconds;
                                    final progress = durationMs <= 0
                                        ? 0.0
                                        : (positionMs / durationMs).clamp(
                                            0.0,
                                            1.0,
                                          );
                                    return ClipRRect(
                                      borderRadius: BorderRadius.circular(99),
                                      child: LinearProgressIndicator(
                                        minHeight: 2,
                                        value: progress,
                                        color: colorScheme.onSurface,
                                        backgroundColor:
                                            colorScheme.outlineVariant,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 与首页覆盖层使用同一套位移和拖动逻辑。路由仍由 Navigator 管理返回栈。
class PlayerRoute extends PageRoute<void> {
  PlayerRoute(this.player, this.auth);

  final PlayerController player;
  final AuthController auth;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 280);
  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 240);
  @override
  bool get maintainState => true;
  @override
  Color? get barrierColor => null;
  @override
  String? get barrierLabel => null;

  void _close() {
    if (!isActive || !isCurrent) return;
    navigator?.pop();
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return PlayerRouteSemantics(
      animation: animation,
      child: PlayerPage(
        player: player,
        auth: auth,
        onClose: _close,
        transition: controller,
      ),
    );
  }
}
