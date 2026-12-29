import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueListenable, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import '../design_tokens.dart';
import 'audio_quality_sheet.dart';
import 'favorite_button.dart';
import 'player_queue_view.dart';
import 'song_artwork.dart';
import 'state_selector.dart';
import 'toast.dart';

/// Material Slider 的指示器通过 OverlayPortal 挂在最近的 Overlay 上。
/// macOS 切换播放页时要同步移除滑块和浮层，否则 AXTree 会拒绝整次更新。
Widget playbackSlider({
  required double value,
  double max = 1,
  ValueChanged<double>? onChangeStart,
  required ValueChanged<double>? onChanged,
  ValueChanged<double>? onChangeEnd,
}) {
  final slider = Slider(
    value: value,
    max: max,
    onChangeStart: onChangeStart,
    onChanged: onChanged,
    onChangeEnd: onChangeEnd,
  );
  return defaultTargetPlatform == TargetPlatform.macOS
      ? Overlay.wrap(alwaysSizeToContent: true, child: slider)
      : slider;
}

/// 桌面端固定三段式底部播放栏（macOS / Windows / Linux 宽屏使用）。
///
/// 相比移动端悬浮胶囊 [MiniPlayer]，提供固定不遮挡列表的桌面交互：
/// - 左区：封面展开入口、歌名/歌手、收藏红心
/// - 中区：播放模式、上一首、播放/暂停、下一首、可拖拽进度条与时间戳
/// - 右区：音质切换、状态栏歌词开关、应用内独立音量与静音（支持滚轮微调）、队列抽屉
class DesktopPlayerBar extends StatefulWidget {
  const DesktopPlayerBar({
    super.key,
    required this.player,
    required this.auth,
    required this.onOpenPlayer,
    required this.onToggleQueue,
    this.queueOpen = false,
    this.effectsFrozen,
  });

  final PlayerController player;
  final AuthController auth;
  final VoidCallback onOpenPlayer;
  final VoidCallback onToggleQueue;
  final bool queueOpen;
  final ValueListenable<bool>? effectsFrozen;

  @override
  State<DesktopPlayerBar> createState() => _DesktopPlayerBarState();
}

class _DesktopPlayerBarState extends State<DesktopPlayerBar> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final inverseFill = isDark ? Colors.white : const Color(0xFF111216);
    final inverseInk = isDark ? const Color(0xFF111216) : Colors.white;

    final innerContent = RepaintBoundary(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compactWidth = constraints.maxWidth < 960;
          return Padding(
            padding: EdgeInsets.symmetric(horizontal: compactWidth ? 12 : 18),
            child: Row(
              children: [
                // 左区：封面 + 歌曲信息 + 喜欢
                Expanded(
                  flex: 3,
                  child: ListenableSelector<Song?>(
                    listenable: widget.player,
                    selector: () => widget.player.currentSong,
                    builder: (context, song, _) =>
                        _buildTrackInfo(context, song, colorScheme),
                  ),
                ),
                SizedBox(width: compactWidth ? 8 : 12),
                // 中区：播控按钮 + 进度条
                Expanded(
                  flex: 4,
                  child:
                      ListenableSelector<
                        ({
                          bool hasSong,
                          bool isPlaying,
                          bool isPreparing,
                          bool isBuffering,
                        })
                      >(
                        listenable: widget.player,
                        selector: () => (
                          hasSong: widget.player.currentSong != null,
                          isPlaying: widget.player.isPlaying,
                          isPreparing: widget.player.isPreparing,
                          isBuffering: widget.player.isBuffering,
                        ),
                        builder: (context, state, _) => _buildCenterControls(
                          context,
                          hasSong: state.hasSong,
                          isPlaying: state.isPlaying,
                          isPreparing: state.isPreparing,
                          isBuffering: state.isBuffering,
                          colorScheme: colorScheme,
                          inverseFill: inverseFill,
                          inverseInk: inverseInk,
                        ),
                      ),
                ),
                SizedBox(width: compactWidth ? 8 : 12),
                // 右区：音质 + 状态栏歌词 + 独立音量（窄窗自动折叠为浮层按钮）+ 播放队列
                Expanded(
                  flex: compactWidth ? 2 : 3,
                  child:
                      ListenableSelector<
                        ({
                          bool isLocalPlaybackFile,
                          String playbackQualityLabel,
                          String playbackQualityBadge,
                          bool isDesktopLyricsSupported,
                          bool desktopLyricsEnabled,
                        })
                      >(
                        listenable: widget.player,
                        selector: () => (
                          isLocalPlaybackFile:
                              widget.player.isLocalPlaybackFile,
                          playbackQualityLabel:
                              widget.player.playbackQualityLabel,
                          playbackQualityBadge:
                              widget.player.playbackQualityBadge,
                          isDesktopLyricsSupported:
                              widget.player.isDesktopLyricsSupported,
                          desktopLyricsEnabled:
                              widget.player.desktopLyricsEnabled,
                        ),
                        builder: (context, _, _) => _buildRightUtilities(
                          context,
                          colorScheme,
                          compactWidth: compactWidth,
                        ),
                      ),
                ),
              ],
            ),
          );
        },
      ),
    );

    return ListenableSelector<({bool isLiquid, bool backgroundEnabled})>(
      listenable: ThemeController.instance,
      selector: () => (
        isLiquid: ThemeController.instance.liquidGlassEnabled,
        backgroundEnabled: ThemeController.instance.backgroundEnabled,
      ),
      child: innerContent,
      builder: (context, themeFlags, child) {
        final isLiquid = themeFlags.isLiquid;
        final useBlur = isLiquid && themeFlags.backgroundEnabled;

        Widget buildSurface({
          required bool freezeEffects,
          required Widget surfaceChild,
        }) {
          final activeBlur = useBlur && !freezeEffects;
          final surfaceAlpha = activeBlur ? .82 : (isLiquid ? .94 : .98);
          final surface = Container(
            height: 84,
            decoration: BoxDecoration(
              color: colorScheme.surface.withValues(alpha: surfaceAlpha),
              border: Border(
                top: BorderSide(color: colorScheme.outlineVariant),
              ),
            ),
            child: surfaceChild,
          );
          if (activeBlur) {
            return ClipRect(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                  surface,
                ],
              ),
            );
          }
          return surface;
        }

        if (useBlur && widget.effectsFrozen != null) {
          return ValueListenableBuilder<bool>(
            valueListenable: widget.effectsFrozen!,
            child: child,
            builder: (context, freezeEffects, frozenChild) => buildSurface(
              freezeEffects: freezeEffects,
              surfaceChild: frozenChild!,
            ),
          );
        }
        return buildSurface(freezeEffects: false, surfaceChild: child!);
      },
    );
  }

  Widget _buildTrackInfo(
    BuildContext context,
    Song? song,
    ColorScheme colorScheme,
  ) {
    if (song == null) {
      return Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              Icons.music_note_rounded,
              color: colorScheme.onSurfaceVariant,
              size: 22,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'KA Music',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      );
    }

    return Row(
      children: [
        _DesktopCoverTrigger(song: song, onTap: widget.onOpenPlayer),
        const SizedBox(width: 12),
        Expanded(
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: widget.onOpenPlayer,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    song.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        FavoriteIconButton(
          song: song,
          auth: widget.auth,
          size: 34,
          iconSize: 18,
        ),
      ],
    );
  }

  Widget _buildCenterControls(
    BuildContext context, {
    required bool hasSong,
    required bool isPlaying,
    required bool isPreparing,
    required bool isBuffering,
    required ColorScheme colorScheme,
    required Color inverseFill,
    required Color inverseInk,
  }) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            PlaybackModeButton(
              player: widget.player,
              color: colorScheme.onSurfaceVariant,
              iconSize: 18,
              constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: '上一首',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
              iconSize: 22,
              onPressed: hasSong
                  ? () => unawaited(widget.player.previous())
                  : null,
              icon: const Icon(Icons.skip_previous_rounded),
            ),
            const SizedBox(width: 6),
            SizedBox.square(
              dimension: 36,
              child: IconButton(
                tooltip: isPlaying ? '暂停 (空格)' : '播放 (空格)',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 36,
                  height: 36,
                ),
                style: IconButton.styleFrom(
                  backgroundColor: inverseFill,
                  foregroundColor: inverseInk,
                  disabledBackgroundColor: colorScheme.surfaceContainerHighest,
                ),
                onPressed: (!hasSong || (isPreparing && !isPlaying))
                    ? null
                    : () => unawaited(widget.player.togglePlay()),
                icon: isBuffering
                    ? SizedBox.square(
                        dimension: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: inverseInk,
                        ),
                      )
                    : Icon(
                        isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        size: 22,
                      ),
              ),
            ),
            const SizedBox(width: 6),
            IconButton(
              tooltip: '下一首',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
              iconSize: 22,
              onPressed: hasSong ? () => unawaited(widget.player.next()) : null,
              icon: const Icon(Icons.skip_next_rounded),
            ),
            const SizedBox(width: 8),
            IconButton(
              tooltip: '全屏歌词',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 32),
              iconSize: 18,
              color: colorScheme.onSurfaceVariant,
              onPressed: hasSong ? widget.onOpenPlayer : null,
              icon: const Icon(Icons.subtitles_outlined),
            ),
          ],
        ),
        const SizedBox(height: 2),
        _DesktopProgressBar(player: widget.player, hasSong: hasSong),
      ],
    );
  }

  Widget _buildRightUtilities(
    BuildContext context,
    ColorScheme colorScheme, {
    required bool compactWidth,
  }) {
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        // 音质徽标
        Tooltip(
          message: widget.player.isLocalPlaybackFile
              ? '本地文件无法切换音质'
              : '切换音质（当前：${widget.player.playbackQualityLabel}）',
          child: InkWell(
            onTap: () => showPlaybackQualityPicker(context, widget.player),
            borderRadius: BorderRadius.circular(AppRadius.xs),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                border: Border.all(color: colorScheme.outlineVariant),
                borderRadius: BorderRadius.circular(AppRadius.xs),
              ),
              child: Text(
                widget.player.playbackQualityBadge,
                maxLines: 1,
                softWrap: false,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  fontSize: 10.5,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
        if (widget.player.isDesktopLyricsSupported) ...[
          SizedBox(width: compactWidth ? 2 : 4),
          IconButton(
            tooltip: isMac ? '状态栏歌词' : '桌面歌词',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            iconSize: 19,
            color: widget.player.desktopLyricsEnabled
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
            onPressed: () async {
              final next = !widget.player.desktopLyricsEnabled;
              await widget.player.setDesktopLyricsEnabled(next);
              if (next && widget.player.desktopLyricsEnabled) {
                Toast.show(isMac ? '已开启状态栏歌词' : '已开启桌面歌词');
              }
            },
            icon: const Icon(Icons.lyrics_outlined),
          ),
        ],
        SizedBox(width: compactWidth ? 2 : 4),
        // 应用内独立音量控制：窄窗口折叠为点击弹出滑块按钮，宽窗口直接内联展示滑块（均支持滚轮微调）
        if (compactWidth)
          DesktopVolumeButton(
            player: widget.player,
            size: 32,
            iconSize: 20,
            iconColor: colorScheme.onSurfaceVariant,
            backgroundColor: Colors.transparent,
          )
        else
          ValueListenableBuilder<double>(
            valueListenable: widget.player.volumeNotifier,
            builder: (context, volume, _) {
              return Listener(
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent) {
                    final delta = event.scrollDelta.dy < 0 ? 0.05 : -0.05;
                    unawaited(widget.player.adjustVolume(delta));
                  }
                },
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: widget.player.isMuted
                          ? '取消静音'
                          : '静音（当前 ${(volume * 100).round()}%）',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      iconSize: 20,
                      color: colorScheme.onSurfaceVariant,
                      onPressed: () => unawaited(widget.player.toggleMute()),
                      icon: Icon(_volumeIcon(volume)),
                    ),
                    SizedBox(
                      width: 82,
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 5,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 11,
                          ),
                        ),
                        child: playbackSlider(
                          value: volume.clamp(0.0, 1.0),
                          onChanged: (value) => unawaited(
                            widget.player.setVolume(value, persist: false),
                          ),
                          onChangeEnd: (value) => unawaited(
                            widget.player.setVolume(value, persist: true),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        const SizedBox(width: 2),
        IconButton(
          tooltip: '播放队列',
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 34, height: 34),
          iconSize: 21,
          color: widget.queueOpen
              ? colorScheme.primary
              : colorScheme.onSurfaceVariant,
          onPressed: widget.onToggleQueue,
          icon: const Icon(Icons.queue_music_rounded),
        ),
      ],
    );
  }
}

class _DesktopCoverTrigger extends StatefulWidget {
  const _DesktopCoverTrigger({required this.song, required this.onTap});

  final Song song;
  final VoidCallback onTap;

  @override
  State<_DesktopCoverTrigger> createState() => _DesktopCoverTriggerState();
}

class _DesktopCoverTriggerState extends State<_DesktopCoverTrigger> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Tooltip(
          message: '展开全屏播放页',
          child: SizedBox.square(
            dimension: 50,
            child: Stack(
              fit: StackFit.expand,
              children: [
                SongArtwork(song: widget.song, size: 50, borderRadius: 10),
                AnimatedOpacity(
                  opacity: _hovered ? 1.0 : 0.0,
                  duration: AppMotion.fast,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: .46),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Center(
                      child: Icon(
                        Icons.open_in_full_rounded,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopProgressBar extends StatefulWidget {
  const _DesktopProgressBar({required this.player, required this.hasSong});

  final PlayerController player;
  final bool hasSong;

  @override
  State<_DesktopProgressBar> createState() => _DesktopProgressBarState();
}

class _DesktopProgressBarState extends State<_DesktopProgressBar> {
  late Listenable _listenable;
  double? _draggingProgress;
  Song? _draggingSong;
  int? _draggingRequestSerial;

  @override
  void initState() {
    super.initState();
    _listenable = Listenable.merge([
      widget.player,
      widget.player.positionNotifier,
    ]);
  }

  @override
  void didUpdateWidget(covariant _DesktopProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      _listenable = Listenable.merge([
        widget.player,
        widget.player.positionNotifier,
      ]);
    }
  }

  bool _sameTrack(Song? a, Song? b) {
    if (a == null || b == null) return false;
    return a.source == b.source && a.id == b.id && a.hash == b.hash;
  }

  bool _isDragValidForCurrentSong() {
    return _draggingSong != null &&
        _sameTrack(_draggingSong, widget.player.currentSong) &&
        _draggingRequestSerial == widget.player.playRequestSerial;
  }

  void _clearDragState() {
    _draggingProgress = null;
    _draggingSong = null;
    _draggingRequestSerial = null;
  }

  String _formatDuration(Duration duration) {
    final totalSeconds = duration.inSeconds.clamp(0, 359999);
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: TickerAwareListenableBuilder(
        listenable: _listenable,
        builder: (context, _) {
          final duration = widget.player.duration;
          final durationMs = duration.inMilliseconds;
          final position = widget.player.positionNotifier.value;
          final liveProgress = durationMs > 0
              ? (position.inMilliseconds / durationMs).clamp(0.0, 1.0)
              : 0.0;
          final dragActive =
              _draggingProgress != null && _isDragValidForCurrentSong();
          final sliderValue = dragActive ? _draggingProgress! : liveProgress;
          final displayPosition = dragActive && durationMs > 0
              ? Duration(
                  milliseconds: (_draggingProgress! * durationMs).round(),
                )
              : position;

          return Row(
            children: [
              SizedBox(
                width: 42,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    _formatDuration(displayPosition),
                    maxLines: 1,
                    softWrap: false,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: SizedBox(
                  height: 24,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 5,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 11,
                      ),
                    ),
                    child: playbackSlider(
                      value: sliderValue,
                      onChangeStart: (!widget.hasSong || durationMs <= 0)
                          ? null
                          : (value) {
                              setState(() {
                                _draggingSong = widget.player.currentSong;
                                _draggingRequestSerial =
                                    widget.player.playRequestSerial;
                                _draggingProgress = value;
                              });
                            },
                      onChanged: (!widget.hasSong || durationMs <= 0)
                          ? null
                          : (value) {
                              setState(() {
                                if (_draggingSong == null) {
                                  _draggingSong = widget.player.currentSong;
                                  _draggingRequestSerial =
                                      widget.player.playRequestSerial;
                                }
                                if (_isDragValidForCurrentSong()) {
                                  _draggingProgress = value;
                                }
                                // 只在手势结束后清空绑定，防止后续移动绑定新曲。
                              });
                            },
                      onChangeEnd: (!widget.hasSong || durationMs <= 0)
                          ? null
                          : (value) {
                              final dragSong = _draggingSong;
                              final dragSerial = _draggingRequestSerial;
                              final valid = _isDragValidForCurrentSong();
                              setState(_clearDragState);
                              if (!valid) return;
                              unawaited(
                                widget.player.seek(
                                  Duration(
                                    milliseconds: (value * durationMs).round(),
                                  ),
                                  expectedSong: dragSong,
                                  expectedPlayRequest: dragSerial,
                                ),
                              );
                            },
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 42,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _formatDuration(duration),
                    maxLines: 1,
                    softWrap: false,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

IconData _volumeIcon(double volume) {
  if (volume <= 0.0001) return Icons.volume_off_rounded;
  if (volume < 0.45) return Icons.volume_down_rounded;
  return Icons.volume_up_rounded;
}

/// 紧凑音量按钮（供全屏横屏播放页顶栏使用，点击弹出轻量调节浮层，支持滚轮调节）。
class DesktopVolumeButton extends StatelessWidget {
  const DesktopVolumeButton({
    super.key,
    required this.player,
    this.size = 40,
    this.iconSize = 20,
    this.iconColor = Colors.white,
    this.backgroundColor,
  });

  final PlayerController player;
  final double size;
  final double iconSize;
  final Color iconColor;
  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: player.volumeNotifier,
      builder: (context, volume, _) {
        return Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent) {
              final delta = event.scrollDelta.dy < 0 ? 0.05 : -0.05;
              unawaited(player.adjustVolume(delta));
            }
          },
          child: SizedBox.square(
            dimension: size,
            child: Material(
              color: backgroundColor ?? Colors.white.withValues(alpha: .10),
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                tooltip: '音量 ${(volume * 100).round()}%',
                padding: EdgeInsets.zero,
                iconSize: iconSize,
                color: iconColor,
                icon: Icon(_volumeIcon(volume)),
                onPressed: () => _showVolumePopover(context),
              ),
            ),
          ),
        );
      },
    );
  }

  void _showVolumePopover(BuildContext context) {
    final renderBox = context.findRenderObject() as RenderBox?;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (renderBox == null || overlay == null) return;
    final offset = renderBox.localToGlobal(Offset.zero, ancestor: overlay);

    showDialog<void>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (dialogContext) {
        final top = (offset.dy + size + 8).clamp(
          16.0,
          overlay.size.height - 96.0,
        );
        final right = (overlay.size.width - offset.dx - size).clamp(
          16.0,
          overlay.size.width - 236.0,
        );
        return Stack(
          children: [
            Positioned(
              top: top,
              right: right,
              child: Material(
                elevation: 10,
                borderRadius: BorderRadius.circular(AppRadius.lg),
                color: Theme.of(dialogContext).colorScheme.surface,
                child: ValueListenableBuilder<double>(
                  valueListenable: player.volumeNotifier,
                  builder: (context, volume, _) {
                    return Container(
                      width: 220,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: player.isMuted ? '取消静音' : '静音',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(_volumeIcon(volume), size: 20),
                            onPressed: () => unawaited(player.toggleMute()),
                          ),
                          Expanded(
                            child: playbackSlider(
                              value: volume.clamp(0.0, 1.0),
                              onChanged: (v) => unawaited(
                                player.setVolume(v, persist: false),
                              ),
                              onChangeEnd: (v) =>
                                  unawaited(player.setVolume(v, persist: true)),
                            ),
                          ),
                          SizedBox(
                            width: 34,
                            child: Text(
                              '${(volume * 100).round()}%',
                              textAlign: TextAlign.right,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
