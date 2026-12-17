import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../design_tokens.dart';
import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import 'artwork.dart';
import 'favorite_button.dart';
import 'marquee_text.dart';
import 'player_queue_view.dart';
import 'toast.dart';

class CarLeftPlayerPanel extends StatelessWidget {
  const CarLeftPlayerPanel({
    super.key,
    required this.player,
    required this.auth,
    required this.onOpenPlayer,
  });

  final PlayerController player;
  final AuthController auth;
  final VoidCallback onOpenPlayer;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isSmallScreen = size.width < 960;
    final scaleRatio = (ThemeController.instance.carModeScale / 1.15).clamp(
      0.7,
      1.5,
    );
    final panelWidth = (isSmallScreen ? 320.0 : 380.0) * scaleRatio;
    final panelPadding = (isSmallScreen ? 14.0 : 20.0) * scaleRatio;

    if (size.height < 150) {
      return SizedBox(width: panelWidth);
    }
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return AnimatedBuilder(
      animation: player,
      builder: (context, _) {
        final song = player.currentSong;
        if (song == null) {
          final height = MediaQuery.sizeOf(context).height;
          final verticalPadding = height < 400 ? 10.0 : 24.0;
          final sysPadding = MediaQuery.paddingOf(context);
          return Container(
            width: panelWidth,
            color: colorScheme.surface,
            padding: EdgeInsets.fromLTRB(
              panelPadding,
              sysPadding.top + verticalPadding,
              panelPadding,
              sysPadding.bottom + verticalPadding,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildHeader(context, colorScheme),
                const Expanded(
                  child: Center(
                    child: Text(
                      '暂无播放歌曲',
                      style: TextStyle(
                        color: Colors.grey,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        return AnimatedBuilder(
          animation: auth,
          builder: (context, _) {
            final liked = auth.isLiked(song);
            final height = MediaQuery.sizeOf(context).height;
            final sysPadding = MediaQuery.paddingOf(context);
            final availableHeight = height - sysPadding.top - sysPadding.bottom;

            final isShortScreen = height < 500;
            final verticalPadding = isShortScreen ? 8.0 : 20.0;
            final bottomGap = isShortScreen ? 10.0 : 32.0;
            final controlsHeight = isShortScreen ? 68.0 : 80.0;

            final artworkSizeSubtractor = isShortScreen ? 250.0 : 310.0;
            final artworkSize = math
                .min(
                  panelWidth - panelPadding * 2,
                  availableHeight - artworkSizeSubtractor,
                )
                .clamp(80.0, 310.0)
                .toDouble();

            final gapSize = isShortScreen ? 10.0 : 20.0;
            final titleGap = isShortScreen ? 14.0 : 24.0;
            final progressGap = isShortScreen ? 16.0 : 28.0;

            final buttonMinWidth = isSmallScreen ? 42.0 : 52.0;
            final playBtnSize = isSmallScreen ? 56.0 : 64.0;
            final playIconSize = isSmallScreen ? 32.0 : 40.0;

            return Container(
              width: panelWidth,
              // 加上状态栏（top）和车机系统栏（bottom）的高度，避免被系统 UI 隐藏
              padding: EdgeInsets.fromLTRB(
                panelPadding,
                sysPadding.top + verticalPadding,
                panelPadding,
                sysPadding.bottom + verticalPadding,
              ),
              color: colorScheme.surface,
              child: ClipRect(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(context, colorScheme),
                    const Spacer(),
                    // Album Art
                    Center(
                      child: GestureDetector(
                        onTap: onOpenPlayer,
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.xl),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: .24),
                                blurRadius: 30,
                                offset: const Offset(0, 16),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(AppRadius.xl),
                            child: Artwork(
                              url: song.coverUrl,
                              size: artworkSize,
                              borderRadius: AppRadius.xl,
                            ),
                          ),
                        ),
                      ),
                    ),
                    SizedBox(height: gapSize),
                    // Title + Artist + Heart
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              MarqueeText(
                                text: song.title,
                                style: Theme.of(context).textTheme.titleMedium
                                    ?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 18,
                                    ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                song.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodyMedium
                                    ?.copyWith(
                                      color: colorScheme.onSurfaceVariant,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          onPressed:
                              FavoriteAction.canToggle(song) &&
                                  !auth.isLikePending(song)
                              ? () => FavoriteAction.toggle(context, auth, song)
                              : null,
                          icon: Icon(
                            liked
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            color: liked
                                ? Colors.redAccent
                                : colorScheme.onSurfaceVariant,
                            size: 26,
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: titleGap),
                    // Progress Bar
                    // 高频 position 独立订阅，不随进度全量重建车载面板；
                    // 联合 player：暂停期间新歌 duration 解析完成也能刷新。
                    RepaintBoundary(
                      child: ListenableBuilder(
                        listenable: Listenable.merge([
                          player,
                          player.positionNotifier,
                        ]),
                        builder: (context, _) {
                          final position = player.positionNotifier.value;
                          final duration = player.duration;
                          final max = duration.inMilliseconds <= 0
                              ? 1.0
                              : duration.inMilliseconds.toDouble();
                          final value = position.inMilliseconds
                              .clamp(0, max.toInt())
                              .toDouble();

                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight: 2,
                                  thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 3,
                                  ),
                                  overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 9,
                                  ),
                                  activeTrackColor: colorScheme.onSurface,
                                  inactiveTrackColor: isDark
                                      ? Colors.white.withValues(alpha: .20)
                                      : Colors.black.withValues(alpha: .12),
                                  thumbColor: colorScheme.onSurface,
                                ),
                                child: Slider(
                                  value: value,
                                  max: max,
                                  onChanged: (val) => player.previewSeek(
                                    Duration(milliseconds: val.round()),
                                  ),
                                  onChangeEnd: (val) => player.seek(
                                    Duration(milliseconds: val.round()),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    _formatDuration(position),
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(
                                          color: colorScheme.onSurfaceVariant,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w500,
                                        ),
                                  ),
                                  Text(
                                    _formatDuration(duration),
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(
                                          color: colorScheme.onSurfaceVariant,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w500,
                                        ),
                                  ),
                                ],
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                    SizedBox(height: progressGap),
                    SizedBox(
                      height: controlsHeight,
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: isSmallScreen ? 4 : 8,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            // Loop mode
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: BoxConstraints(
                                minWidth: buttonMinWidth,
                                minHeight: buttonMinWidth,
                              ),
                              icon: Icon(
                                _getPlaybackModeIcon(player.playbackMode),
                                size: isSmallScreen ? 24 : 28,
                                color: colorScheme.onSurface,
                              ),
                              onPressed: player.cyclePlaybackMode,
                            ),
                            // Prev
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: BoxConstraints(
                                minWidth: buttonMinWidth,
                                minHeight: buttonMinWidth,
                              ),
                              icon: Icon(
                                Icons.skip_previous_rounded,
                                size: isSmallScreen ? 30 : 36,
                                color: colorScheme.onSurface,
                              ),
                              onPressed: player.isPreparing
                                  ? null
                                  : player.previous,
                            ),
                            // Play/Pause (large circle/white or themed)
                            Container(
                              width: playBtnSize,
                              height: playBtnSize,
                              decoration: BoxDecoration(
                                color: isDark
                                    ? Colors.white
                                    : const Color(0xFF111216),
                                shape: BoxShape.circle,
                              ),
                              child: IconButton(
                                padding: EdgeInsets.zero,
                                icon: Icon(
                                  player.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  color: isDark
                                      ? const Color(0xFF111216)
                                      : Colors.white,
                                  size: playIconSize,
                                ),
                                onPressed: player.isPreparing
                                    ? null
                                    : player.togglePlay,
                              ),
                            ),
                            // Next
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: BoxConstraints(
                                minWidth: buttonMinWidth,
                                minHeight: buttonMinWidth,
                              ),
                              icon: Icon(
                                Icons.skip_next_rounded,
                                size: isSmallScreen ? 30 : 36,
                                color: colorScheme.onSurface,
                              ),
                              onPressed: player.isPreparing
                                  ? null
                                  : player.next,
                            ),
                            // Queue
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: BoxConstraints(
                                minWidth: buttonMinWidth,
                                minHeight: buttonMinWidth,
                              ),
                              icon: Icon(
                                Icons.queue_music_rounded,
                                size: isSmallScreen ? 24 : 28,
                                color: colorScheme.onSurface,
                              ),
                              onPressed: () => _showQueue(context),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Spacer(),
                    SizedBox(height: bottomGap),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context, ColorScheme colorScheme) {
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            shape: BoxShape.circle,
            border: Border.all(color: colorScheme.outlineVariant),
          ),
          child: Icon(
            Icons.music_note_rounded,
            color: colorScheme.onSurface,
            size: 16,
          ),
        ),
        const SizedBox(width: 8),
        Text(
          'KA MUSIC',
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w700,
            color: colorScheme.onSurface,
            letterSpacing: 0,
          ),
        ),
      ],
    );
  }

  IconData _getPlaybackModeIcon(PlaybackMode mode) {
    return switch (mode) {
      PlaybackMode.playlistLoop => Icons.repeat_rounded,
      PlaybackMode.shuffle => Icons.shuffle_rounded,
      PlaybackMode.singleLoop => Icons.repeat_one_rounded,
    };
  }

  void _showQueue(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: PlayerQueueView(
          player: player,
          auth: auth,
          onSongSelected: () => Navigator.of(sheetContext).pop(),
          onClear: () {
            final current = player.currentSong;
            if (current == null) return;
            Navigator.of(sheetContext).pop();
            player.playSong(current, queue: [current]);
            Toast.success('已清空播放队列');
          },
        ),
      ),
    );
  }

  String _formatDuration(Duration d) {
    if (d == Duration.zero) return '00:00';
    final minutes = d.inMinutes.toString().padLeft(2, '0');
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}
