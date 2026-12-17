import 'dart:async';

import 'package:flutter/material.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import 'favorite_button.dart';
import 'marquee_text.dart';
import 'scroll_to_list_row.dart';
import 'song_artwork.dart';

class PlayerQueueView extends StatefulWidget {
  const PlayerQueueView({
    super.key,
    required this.player,
    required this.auth,
    this.onSongSelected,
    this.onClear,
  });

  final PlayerController player;
  final AuthController auth;
  final VoidCallback? onSongSelected;
  final VoidCallback? onClear;

  @override
  State<PlayerQueueView> createState() => _PlayerQueueViewState();
}

class _PlayerQueueViewState extends State<PlayerQueueView> {
  final _scrollController = ScrollController();
  final _listKey = GlobalKey();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.player,
      builder: (context, _) {
        final player = widget.player;
        final queue = player.queue;
        final currentIndex = player.currentIndex;
        final colors = Theme.of(context).colorScheme;
        final currentSong = player.currentSong;

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 10, 10),
              child: Row(
                children: [
                  if (currentSong != null) ...[
                    SongArtwork(song: currentSong, size: 48, borderRadius: 10),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '播放队列',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          currentIndex >= 0
                              ? '${queue.length} 首 · 当前第 ${currentIndex + 1} 首'
                              : '${queue.length} 首',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (widget.onClear case final onClear?)
                    TextButton(
                      onPressed: queue.length > 1 ? onClear : null,
                      child: const Text('清空'),
                    ),
                  IconButton(
                    tooltip: '定位到当前歌曲',
                    onPressed: currentIndex < 0
                        ? null
                        : () => scrollToListRow(
                            controller: _scrollController,
                            listKey: _listKey,
                            index: currentIndex,
                          ),
                    icon: const Icon(Icons.my_location_rounded, size: 20),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: colors.outlineVariant),
            Expanded(
              child: queue.isEmpty
                  ? Center(
                      child: Text(
                        '播放队列为空',
                        style: TextStyle(color: colors.onSurfaceVariant),
                      ),
                    )
                  : CustomScrollView(
                      controller: _scrollController,
                      slivers: [
                        SliverPrototypeExtentList.builder(
                          key: _listKey,
                          itemCount: queue.length,
                          prototypeItem: const SizedBox(height: 68),
                          itemBuilder: (context, index) {
                            final song = queue[index];
                            final active = index == currentIndex;
                            return _QueueRow(
                              song: song,
                              index: index,
                              active: active,
                              isPlaying: player.isPlaying,
                              auth: widget.auth,
                              onTap: () {
                                widget.onSongSelected?.call();
                                unawaited(
                                  player.playSong(
                                    song,
                                    queue: queue,
                                    preservePersonalFmSession:
                                        player.isPersonalFmActive,
                                  ),
                                );
                              },
                            );
                          },
                        ),
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({
    required this.song,
    required this.index,
    required this.active,
    required this.isPlaying,
    required this.auth,
    required this.onTap,
  });

  final Song song;
  final int index;
  final bool active;
  final bool isPlaying;
  final AuthController auth;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final titleStyle = Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: active ? colors.onSurface : colors.onSurface.withValues(alpha: .9),
      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
      height: 1.15,
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Material(
        color: active
            ? colors.onSurface.withValues(alpha: .045)
            : Colors.transparent,
        child: SizedBox(
          height: 68,
          child: ListTile(
            selected: active,
            selectedTileColor: Colors.transparent,
            tileColor: Colors.transparent,
            contentPadding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
            horizontalTitleGap: 10,
            minLeadingWidth: 0,
            minVerticalPadding: 4,
            dense: true,
            onTap: onTap,
            leading: SizedBox(
              width: 80,
              child: Row(
                children: [
                  SizedBox(
                    width: 28,
                    child: active
                        ? Icon(
                            isPlaying
                                ? Icons.graphic_eq_rounded
                                : Icons.pause_rounded,
                            size: 17,
                            color: colors.onSurface,
                          )
                        : Text(
                            '${index + 1}'.padLeft(2, '0'),
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: colors.onSurfaceVariant,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                          ),
                  ),
                  const SizedBox(width: 8),
                  SongArtwork(song: song, size: 44, borderRadius: 8),
                ],
              ),
            ),
            title: active
                ? MarqueeText(text: song.title, style: titleStyle)
                : Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: titleStyle,
                  ),
            subtitle: Text(
              song.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
                height: 1.15,
              ),
            ),
            trailing: FavoriteIconButton(song: song, auth: auth, size: 36),
          ),
        ),
      ),
    );
  }
}
