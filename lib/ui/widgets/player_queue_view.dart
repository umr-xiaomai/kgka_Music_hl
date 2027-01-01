import 'dart:async';

import 'package:flutter/material.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import 'favorite_button.dart';
import 'marquee_text.dart';
import 'scroll_to_list_row.dart';
import 'song_artwork.dart';
import 'state_selector.dart';
import 'toast.dart';

void showPlayerQueue(
  BuildContext context, {
  required PlayerController player,
  required AuthController auth,
}) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    // 横屏默认半屏高度扣去标题后，往往看不到一首完整的歌曲。
    scrollControlDisabledMaxHeightRatio: .88,
    builder: (sheetContext) => SafeArea(
      child: PlayerQueueView(
        player: player,
        auth: auth,
        onSongSelected: () => Navigator.of(sheetContext).pop(),
      ),
    ),
  );
}

class PlaybackModeButton extends StatelessWidget {
  const PlaybackModeButton({
    super.key,
    required this.player,
    required this.color,
    required this.iconSize,
    this.constraints,
  });

  final PlayerController player;
  final Color color;
  final double iconSize;
  final BoxConstraints? constraints;

  @override
  Widget build(BuildContext context) {
    final fm = player.isPersonalFmActive;
    return IconButton(
      tooltip: player.playbackModeLabel,
      color: color,
      disabledColor: color.withValues(alpha: .65),
      padding: EdgeInsets.zero,
      constraints: constraints,
      iconSize: iconSize,
      icon: Icon(
        fm
            ? Icons.radio_rounded
            : switch (player.playbackMode) {
                PlaybackMode.playlistLoop => Icons.repeat_rounded,
                PlaybackMode.shuffle => Icons.shuffle_rounded,
                PlaybackMode.singleLoop => Icons.repeat_one_rounded,
              },
      ),
      onPressed: fm
          ? null
          : () {
              player.cyclePlaybackMode();
              Toast.show(
                '已切换到${player.playbackModeLabel}',
                duration: const Duration(milliseconds: 1100),
              );
            },
    );
  }
}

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

  /// 保留旧入口的自定义清空操作。应用内各布局均使用控制器默认行为。
  final VoidCallback? onClear;

  @override
  State<PlayerQueueView> createState() => _PlayerQueueViewState();
}

class _PlayerQueueViewState extends State<PlayerQueueView>
    with AutomaticKeepAliveClientMixin {
  final _scrollController = ScrollController();
  final _listKey = GlobalKey();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  Future<void> _clear() async {
    final player = widget.player;
    final queue = player.queue;
    final pending = player.pendingSongs;
    final current = player.currentSong;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空播放队列？'),
        content: const Text('仅保留当前歌曲，不影响原歌单。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    if (player != widget.player ||
        !identical(current, player.currentSong) ||
        !identical(queue, player.queue) ||
        !identical(pending, player.pendingSongs)) {
      Toast.info('队列已更新，请重新确认');
      return;
    }
    await player.clearUpcoming();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ListenableSelector<
      ({
        int queueId,
        int queueLen,
        int pendingId,
        int pendingLen,
        int currentIndex,
        String? currentSongKey,
        bool isPlaying,
        bool isFm,
      })
    >(
      listenable: widget.player,
      selector: () {
        final player = widget.player;
        final queue = player.queue;
        final pending = player.pendingSongs;
        final song = player.currentSong;
        return (
          queueId: identityHashCode(queue),
          queueLen: queue.length,
          pendingId: identityHashCode(pending),
          pendingLen: pending.length,
          currentIndex: player.currentIndex,
          currentSongKey: song == null
              ? null
              : '${song.source.name}|${song.id}|${song.hash}|${song.coverUrl}',
          isPlaying: player.isPlaying,
          isFm: player.isPersonalFmActive,
        );
      },
      builder: (context, _, _) {
        final player = widget.player;
        final queue = player.queue;
        final pending = player.pendingSongs;
        final currentIndex = player.currentIndex;
        final colors = Theme.of(context).colorScheme;
        final currentSong = player.currentSong;
        final width = MediaQuery.sizeOf(context).width;
        final compact = width < 300;
        final canClear =
            queue.length > 1 || pending.isNotEmpty || player.isPersonalFmActive;

        return Column(
          children: [
            Padding(
              padding: compact
                  ? const EdgeInsets.only(left: 8)
                  : const EdgeInsets.fromLTRB(20, 6, 10, 10),
              child: Row(
                children: [
                  if (currentSong != null &&
                      width >= (pending.isEmpty ? 340 : 390)) ...[
                    SongArtwork(song: currentSong, size: 48, borderRadius: 10),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          width < 190 ? '队列' : '播放队列',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          currentIndex >= 0 && !compact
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
                  if (compact)
                    IconButton(
                      tooltip: '清空播放队列',
                      onPressed: canClear ? widget.onClear ?? _clear : null,
                      icon: const Icon(Icons.clear_all_rounded),
                    )
                  else
                    TextButton(
                      onPressed: canClear ? widget.onClear ?? _clear : null,
                      child: const Text('清空'),
                    ),
                  if (pending.isNotEmpty && !compact)
                    IconButton(
                      tooltip: '定位到待播歌曲',
                      onPressed: () => _scrollController.jumpTo(0),
                      icon: const Icon(Icons.playlist_play_rounded),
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
              child: queue.isEmpty && pending.isEmpty
                  ? Center(
                      child: Text(
                        '播放队列为空',
                        style: TextStyle(color: colors.onSurfaceVariant),
                      ),
                    )
                  : CustomScrollView(
                      controller: _scrollController,
                      slivers: [
                        if (pending.isNotEmpty) ...[
                          _SectionTitle('待播 · ${pending.length} 首'),
                          SliverReorderableList(
                            // 切歌消费待播曲时取消旧拖动，避免索引指向另一首。
                            key: ObjectKey(pending),
                            itemExtent: 68,
                            itemCount: pending.length,
                            onReorderItem: (from, to) {
                              if (identical(pending, player.pendingSongs)) {
                                unawaited(player.movePending(from, to));
                              }
                            },
                            itemBuilder: (context, index) {
                              final song = pending[index];
                              return _QueueRow(
                                key: ObjectKey(song),
                                song: song,
                                index: index,
                                active: false,
                                isPlaying: false,
                                auth: widget.auth,
                                draggable: pending.length > 1,
                                onRemove: () {
                                  if (identical(pending, player.pendingSongs)) {
                                    unawaited(player.removePendingAt(index));
                                  }
                                },
                                onTap: () {
                                  if (!identical(
                                    pending,
                                    player.pendingSongs,
                                  )) {
                                    return;
                                  }
                                  widget.onSongSelected?.call();
                                  unawaited(player.playPendingAt(index));
                                },
                              );
                            },
                          ),
                          _SectionTitle(
                            player.isPersonalFmActive ? '私人 FM' : '播放列表',
                          ),
                        ],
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
                              onRemove: active
                                  ? null
                                  : () {
                                      if (identical(queue, player.queue)) {
                                        unawaited(player.removeQueueAt(index));
                                      }
                                    },
                              onTap: () {
                                if (!identical(queue, player.queue)) return;
                                widget.onSongSelected?.call();
                                unawaited(player.playQueueAt(index));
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

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 6),
        child: Text(title, style: Theme.of(context).textTheme.labelLarge),
      ),
    );
  }
}

class _QueueRow extends StatelessWidget {
  const _QueueRow({
    super.key,
    this.draggable = false,
    this.onRemove,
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
  final VoidCallback? onRemove;
  final bool draggable;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 300;
    final titleStyle = Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: active ? colors.primary : colors.onSurface.withValues(alpha: .9),
      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
      height: 1.15,
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Material(
        color: active
            ? colors.primary.withValues(alpha: .1)
            : Colors.transparent,
        child: SizedBox(
          height: 68,
          child: ListTile(
            selected: active,
            selectedTileColor: Colors.transparent,
            tileColor: Colors.transparent,
            contentPadding: compact
                ? EdgeInsets.zero
                : const EdgeInsets.fromLTRB(12, 0, 8, 0),
            horizontalTitleGap: compact ? 4 : 10,
            minLeadingWidth: 0,
            minVerticalPadding: 4,
            dense: true,
            onTap: onTap,
            leading: SizedBox(
              width: compact ? 32 : 84,
              child: Row(
                children: [
                  SizedBox(
                    width: 32,
                    child: draggable
                        ? ReorderableDragStartListener(
                            index: index,
                            child: const SizedBox(
                              height: 48,
                              child: Icon(
                                Icons.drag_handle_rounded,
                                semanticLabel: '拖动排序',
                              ),
                            ),
                          )
                        : active
                        ? Icon(
                            isPlaying
                                ? Icons.graphic_eq_rounded
                                : Icons.pause_rounded,
                            size: 19,
                            semanticLabel: '当前歌曲',
                            color: colors.primary,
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
                  if (!compact) ...[
                    const SizedBox(width: 8),
                    SongArtwork(song: song, size: 44, borderRadius: 8),
                  ],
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
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FavoriteIconButton(song: song, auth: auth, size: 36),
                if (onRemove != null)
                  IconButton(
                    tooltip: '移除',
                    visualDensity: compact ? VisualDensity.compact : null,
                    iconSize: 20,
                    icon: const Icon(Icons.close_rounded),
                    onPressed: onRemove,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
