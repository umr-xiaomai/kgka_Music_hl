import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/song_recognition_controller.dart';
import '../../core/api_client.dart';
import '../../main.dart' show KaMusicApp;
import '../../models/music_models.dart';
import '../../services/macos_system_service.dart';
import '../../services/music_api.dart';
import '../../services/song_recognition_service.dart';
import '../design_tokens.dart';
import '../widgets/app_section.dart';
import '../widgets/artwork.dart';
import '../widgets/state_selector.dart';
import '../widgets/toast.dart';

class SongRecognitionPage extends StatefulWidget {
  const SongRecognitionPage({
    super.key,
    required this.player,
    required this.auth,
    this.onSearchSong,
    this.controller,
    this.autoStart = true,
  });

  final PlayerController player;
  final AuthController auth;
  // 独立路由未传回调时，通过 Navigator 返回搜索词。
  final ValueChanged<String>? onSearchSong;
  final SongRecognitionController? controller;
  final bool autoStart;

  @override
  State<SongRecognitionPage> createState() => _SongRecognitionPageState();
}

class _SongRecognitionPageState extends State<SongRecognitionPage>
    with WidgetsBindingObserver {
  final _capture = PlatformAudioCaptureSource();
  late final SongRecognitionController _controller;
  late final bool _ownsController;
  ApiClient? _ownedClient;
  Future<void>? _stopping;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _controller = widget.controller ?? _createController();
    WidgetsBinding.instance.addObserver(this);
    if (widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.isCurrentOf(context) != false) {
          _controller.startRecognition();
        }
      });
    }
  }

  SongRecognitionController _createController() {
    // 优先复用应用的登录会话和网络配置。独立挂载页面时由页面管理连接。
    final app = context.findAncestorWidgetOfExactType<KaMusicApp>();
    final client = app?.client ?? (_ownedClient = ApiClient());
    final api = app?.api ?? (MusicApi(client)..setSession(widget.auth.session));
    return SongRecognitionController(
      player: widget.player,
      captureSource: _capture,
      provider: KugouAudioMatchProvider(client),
      resolver: SongMatchResolver(musicApi: api),
    );
  }

  void _stop() {
    if (!_controller.isActive) return;
    _stopping ??= _controller.cancelRecognition().whenComplete(() {
      _stopping = null;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 桌面快捷键可以从识曲页直接打开搜索或设置，原路由此时仍挂载。
    if (ModalRoute.isCurrentOf(context) == false) _stop();
    // 车机或播放浮层覆盖页面时，TickerMode 会被关闭。此时立即结束采集，
    // 避免页面仍挂载却继续占用麦克风。
    if (!TickerMode.valuesOf(context).enabled && _controller.isActive) _stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 系统权限弹窗也会触发 inactive，真正退到后台才停止。
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    if (_ownsController) {
      // 取消和销毁都会释放采集并检查临停，等待前一次恢复完成再销毁。
      if (_stopping case final pending?) {
        unawaited(pending.whenComplete(_controller.dispose));
      } else {
        _controller.dispose();
      }
    }
    _ownedClient?.close();
    super.dispose();
  }

  Future<void> _openSettings() async {
    try {
      // permission_handler 没有注册 macOS 插件，直接打开系统麦克风面板。
      final opened = MacosSystemService.isMacOS
          ? await launchUrl(
              Uri.parse(
                'x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone',
              ),
            )
          : await _capture.openSettings();
      if (opened) return;
    } catch (_) {
      // 系统不支持跳转时仍然提供手动开启路径。
    }
    if (mounted) Toast.info('请在系统设置的隐私与安全性中开启麦克风权限');
  }

  bool _showing(SongRecognitionCandidate candidate) =>
      mounted &&
      ModalRoute.isCurrentOf(context) != false &&
      _controller.candidates.contains(candidate);

  Future<void> _play(SongRecognitionCandidate candidate) async {
    try {
      await _controller.playCandidate(candidate);
      if (!_showing(candidate)) return;
      final player = widget.player;
      if (player.errorMessage?.isNotEmpty != true) {
        if (player.isPlaying && player.currentSong?.id == candidate.song.id) {
          Toast.success('正在播放《${candidate.song.title}》');
        }
        return;
      }
    } catch (_) {
      if (!_showing(candidate)) return;
    }
    Toast.error('播放失败，请尝试搜索更多音源');
  }

  Future<void> _queue(SongRecognitionCandidate candidate) async {
    try {
      final added = await _controller.queueCandidateNext(candidate);
      if (!_showing(candidate)) return;
      if (added) {
        Toast.success('已加入待播列表');
      } else {
        Toast.info('已是当前歌曲或已在待播列表中');
      }
    } catch (_) {
      if (_showing(candidate)) Toast.error('加入待播列表失败，请重试');
    }
  }

  void _search(SongRecognitionCandidate candidate) {
    final query = '${candidate.displayTitle} ${candidate.song.artist}'.trim();
    final onSearch = widget.onSearchSong;
    if (onSearch != null) {
      onSearch(query);
    } else {
      Navigator.of(context).pop(query);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _stop();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: const BackButton(),
          titleSpacing: 0,
          title: const Text('听歌识曲'),
        ),
        body: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListenableSelector<SongRecognitionPhase>(
                listenable: _controller,
                selector: () => _controller.phase,
                builder: (context, phase, _) => _body(phase),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(SongRecognitionPhase phase) {
    final start = _controller.startRecognition;
    switch (phase) {
      case SongRecognitionPhase.idle:
      case SongRecognitionPhase.requestingPermission:
      case SongRecognitionPhase.listening:
      case SongRecognitionPhase.matching:
        return _ListeningView(controller: _controller, onStop: _stop);
      case SongRecognitionPhase.matched:
        return _Matches(
          candidates: _controller.candidates,
          onPlay: _play,
          onQueue: _queue,
          onSearch: _search,
          onRestart: start,
        );
      case SongRecognitionPhase.noMatch:
        return _Notice(
          icon: Icons.music_off_rounded,
          title: '未识别到歌曲',
          message: '请靠近音源播放 5–10 秒原声后再试',
          action: '重新识别',
          onPressed: start,
        );
      case SongRecognitionPhase.permissionDenied:
        final permanent = _controller.isPermissionPermanentlyDenied;
        final restricted = _controller.isPermissionRestricted;
        return _Notice(
          icon: Icons.mic_off_rounded,
          title: restricted ? '麦克风受系统限制' : '需要麦克风权限',
          message: restricted
              ? '当前设备或系统策略限制使用麦克风，无法进行听歌识曲。'
              : permanent
              ? '请在系统设置中允许使用麦克风，返回后重新检测。录音仅用于本次识曲。'
              : '麦克风用于短暂聆听周围的音乐，识别结束后不会保存录音。',
          action: restricted
              ? '返回'
              : permanent
              ? '前往系统设置'
              : '允许麦克风权限并重试',
          onPressed: restricted
              ? () => Navigator.of(context).maybePop()
              : permanent
              ? _openSettings
              : start,
          onRecheck: permanent ? start : null,
        );
      case SongRecognitionPhase.unsupported:
        return _Notice(
          icon: Icons.mic_none_rounded,
          title: '当前平台暂不支持麦克风听歌识曲（Android 与 macOS 已支持）',
          action: '返回',
          onPressed: () => Navigator.of(context).maybePop(),
        );
      case SongRecognitionPhase.error:
        return _Notice(
          icon: Icons.error_outline_rounded,
          title: '识别失败',
          message: _controller.errorMessage,
          action: '重试',
          onPressed: start,
        );
    }
  }
}

class _ListeningView extends StatefulWidget {
  const _ListeningView({required this.controller, required this.onStop});

  final SongRecognitionController controller;
  final VoidCallback onStop;

  @override
  State<_ListeningView> createState() => _ListeningViewState();
}

class _ListeningViewState extends State<_ListeningView>
    with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2400),
  );

  @override
  void initState() {
    super.initState();
    _syncPulse();
  }

  @override
  void didUpdateWidget(_ListeningView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPulse();
  }

  void _syncPulse() {
    final phase = widget.controller.phase;
    final animate =
        phase == SongRecognitionPhase.listening ||
        phase == SongRecognitionPhase.matching;
    if (animate && !_pulse.isAnimating) {
      _pulse.repeat();
    } else if (!animate) {
      _pulse.stop();
    }
  }

  @override
  void dispose() {
    _pulse.stop();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final controller = widget.controller;
    final active = controller.isActive;
    final matching = controller.phase == SongRecognitionPhase.matching;
    final toggle = active ? widget.onStop : controller.startRecognition;
    return LayoutBuilder(
      builder: (context, constraints) {
        final diameter = math.min(constraints.maxWidth - AppSpacing.xxl, 408.0);
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                RepaintBoundary(
                  child: CustomPaint(
                    painter: _RipplePainter(_pulse, controller, colors.primary),
                    child: SizedBox.square(
                      dimension: diameter,
                      child: Center(
                        child: IconButton.filled(
                          tooltip: active ? '停止识别' : '开始识别',
                          style: IconButton.styleFrom(
                            fixedSize: Size.square(diameter * .43),
                            shape: const CircleBorder(),
                            backgroundColor: colors.primary,
                            foregroundColor: colors.onPrimary,
                          ),
                          iconSize: diameter * .19,
                          icon: Icon(
                            matching
                                ? Icons.music_note_rounded
                                : Icons.graphic_eq_rounded,
                          ),
                          onPressed: toggle,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.xl),
                ListenableSelector<
                  ({int seconds, bool secondRound, bool quiet})
                >(
                  listenable: controller,
                  selector: () => (
                    seconds: controller.elapsed.inSeconds,
                    secondRound:
                        controller.elapsed > const Duration(seconds: 5),
                    quiet: controller.isLowVolumeHint,
                  ),
                  builder: (context, status, _) {
                    final text = switch (controller.phase) {
                      SongRecognitionPhase.requestingPermission => '正在申请麦克风权限…',
                      SongRecognitionPhase.matching => '正在识别旋律…',
                      SongRecognitionPhase.listening =>
                        status.secondRound ? '继续聆听以提高准确度…' : '正在聆听周围音乐…',
                      _ => '轻触开始识别',
                    };
                    return Column(
                      children: [
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            text,
                            textAlign: TextAlign.center,
                            style: theme.textTheme.headlineSmall,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        Text(
                          _pulse.isAnimating
                              ? formatDuration(controller.elapsed)
                              : '请靠近正在播放音乐的音源',
                          style: theme.textTheme.bodyLarge?.copyWith(
                            color: colors.onSurfaceVariant,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        SizedBox(
                          height: 64,
                          child: status.quiet
                              ? const Center(child: _Tag('声音太小，请靠近音源播放'))
                              : null,
                        ),
                      ],
                    );
                  },
                ),
                if (active)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.stop_rounded),
                    label: const Text('停止识别'),
                    onPressed: widget.onStop,
                  )
                else
                  FilledButton.icon(
                    icon: const Icon(Icons.mic_rounded),
                    label: const Text('开始识别'),
                    onPressed: toggle,
                  ),
                const SizedBox(height: AppSpacing.xl),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _RipplePainter extends CustomPainter {
  _RipplePainter(this.pulse, this.controller, this.color)
    : super(repaint: Listenable.merge([pulse, controller]));

  final AnimationController pulse;
  final SongRecognitionController controller;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final level = pulse.isAnimating ? controller.amplitude : 0.0;
    final progress = pulse.isAnimating ? pulse.value : 0.0;
    final angle = progress * 2 * math.pi;
    final inner = radius * (.48 + .02 * math.sin(angle) + .08 * level);
    final paint = Paint();
    canvas.drawCircle(
      center,
      radius,
      paint
        ..shader = RadialGradient(
          colors: [color.withValues(alpha: .23), color.withValues(alpha: 0)],
          stops: const [.4, 1],
        ).createShader(Offset.zero & size),
    );
    paint
      ..shader = null
      ..style = PaintingStyle.stroke;
    for (var i = 0; i < 3; i++) {
      final t = (progress + i / 3) % 1;
      paint
        ..strokeWidth = 1.2 + level * 2
        ..color = color.withValues(alpha: (.36 + .28 * level) * (1 - t));
      canvas.drawCircle(center, inner + (radius - inner) * t, paint);
    }
    paint
      ..color = color.withValues(alpha: .55)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 72; i++) {
      final theta = i * math.pi / 36;
      final direction = Offset.fromDirection(theta);
      final wave =
          (math.sin(theta * 7 + angle * 3) + math.sin(theta * 4 - angle * 2)) *
              .25 +
          .5;
      final height = 2 + radius * wave * (.035 + .15 * level);
      canvas.drawLine(
        center + direction * (inner + 5),
        center + direction * (inner + 5 + height),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_RipplePainter oldDelegate) =>
      color != oldDelegate.color ||
      pulse != oldDelegate.pulse ||
      controller != oldDelegate.controller;
}

extension on SongRecognitionCandidate {
  // 服务层为播放器保留完整版本名，识曲卡片单独展示版本，跳搜时不限定版本。
  String get displayTitle {
    final title = song.title.trim();
    final suffix = versionSuffix?.trim() ?? '';
    return suffix.isNotEmpty && title.endsWith(' $suffix')
        ? title.substring(0, title.length - suffix.length).trimRight()
        : title;
  }
}

String? _readableRecognitionAlbum(SongRecognitionCandidate candidate) {
  final song = candidate.song;
  for (final value in [song.albumName, candidate.rawAlbumName]) {
    if (value == null) continue;
    final album = value.trim();
    if (album.isEmpty ||
        album == '()' ||
        album == '{}' ||
        album == '[]' ||
        RegExp(r'^\d+$').hasMatch(album) ||
        album.startsWith('{') ||
        album.startsWith('[') ||
        album.contains('\uFFFD') ||
        RegExp(r'(?:%[0-9A-Fa-f]{2}){2,}').hasMatch(album)) {
      continue;
    }
    final normalizedAlbum = album.replaceAll(RegExp(r'\s+'), ' ').trim();
    final normalizedTitle = candidate.displayTitle
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final normalizedSongTitle = song.title
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (normalizedAlbum == normalizedTitle ||
        normalizedAlbum == normalizedSongTitle) {
      continue;
    }
    return album;
  }
  return null;
}

class _Matches extends StatelessWidget {
  const _Matches({
    required this.candidates,
    required this.onPlay,
    required this.onQueue,
    required this.onSearch,
    required this.onRestart,
  });

  final List<SongRecognitionCandidate> candidates;
  final ValueChanged<SongRecognitionCandidate> onPlay;
  final ValueChanged<SongRecognitionCandidate> onQueue;
  final ValueChanged<SongRecognitionCandidate> onSearch;
  final VoidCallback onRestart;

  @override
  Widget build(BuildContext context) {
    final top = candidates.first;
    final topPlayable = top.hasPlayableHash;
    return Column(
      children: [
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(AppSpacing.lg),
            itemCount: candidates.length,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AppPanel(
                      borderRadius: AppRadius.xxl,
                      child: Column(
                        children: [
                          _CandidateInfo(candidate: top, featured: true),
                          const SizedBox(height: AppSpacing.xl),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton.icon(
                                  icon: const Icon(Icons.play_arrow_rounded),
                                  label: const Text('立即播放'),
                                  onPressed: topPlayable
                                      ? () => onPlay(top)
                                      : null,
                                ),
                              ),
                              const SizedBox(width: AppSpacing.sm),
                              Expanded(
                                child: OutlinedButton.icon(
                                  icon: const Icon(Icons.queue_music_rounded),
                                  label: const Text('下一首播放'),
                                  onPressed: topPlayable
                                      ? () => onQueue(top)
                                      : null,
                                ),
                              ),
                            ],
                          ),
                          if (!topPlayable) ...[
                            const SizedBox(height: AppSpacing.sm),
                            Text(
                              '该候选暂无可用音源，请搜索更多音源',
                              style: Theme.of(context).textTheme.bodySmall,
                              textAlign: TextAlign.center,
                            ),
                          ],
                          const SizedBox(height: AppSpacing.xs),
                          TextButton.icon(
                            icon: const Icon(Icons.search_rounded),
                            label: const Text('搜索更多音源'),
                            onPressed: () => onSearch(top),
                          ),
                        ],
                      ),
                    ),
                    if (candidates.length > 1) ...[
                      const SizedBox(height: AppSpacing.xxl),
                      const AppSectionHeader(title: '更多候选'),
                      const SizedBox(height: AppSpacing.sm),
                    ],
                  ],
                );
              }
              final candidate = candidates[index];
              final playable = candidate.hasPlayableHash;
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                child: Row(
                  children: [
                    Expanded(child: _CandidateInfo(candidate: candidate)),
                    IconButton(
                      tooltip: '立即播放',
                      icon: const Icon(Icons.play_arrow_rounded),
                      onPressed: playable ? () => onPlay(candidate) : null,
                    ),
                    IconButton(
                      tooltip: '下一首播放',
                      icon: const Icon(Icons.queue_music_rounded),
                      onPressed: playable ? () => onQueue(candidate) : null,
                    ),
                    IconButton(
                      tooltip: '搜索更多音源',
                      icon: const Icon(Icons.search_rounded),
                      onPressed: () => onSearch(candidate),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            AppSpacing.md,
            AppSpacing.lg,
            AppSpacing.xl,
          ),
          child: FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(204, 50)),
            icon: const Icon(Icons.graphic_eq_rounded),
            label: const Text('再识一首'),
            onPressed: onRestart,
          ),
        ),
      ],
    );
  }
}

class _CandidateInfo extends StatelessWidget {
  const _CandidateInfo({required this.candidate, this.featured = false});

  final SongRecognitionCandidate candidate;
  final bool featured;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final song = candidate.song;
    final album = _readableRecognitionAlbum(candidate);
    final version = candidate.versionSuffix?.trim() ?? '';
    final offset =
        candidate.timeOffsetMs > 0 &&
            (song.duration == null ||
                candidate.timeOffsetMs < song.duration!.inMilliseconds)
        ? Duration(milliseconds: candidate.timeOffsetMs)
        : null;
    final subtitle = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Row(
      children: [
        Artwork(
          url: song.coverUrl,
          size: featured
              ? (MediaQuery.sizeOf(context).width >= 680 ? 156 : 112)
              : 52,
          borderRadius: featured ? AppRadius.xl : AppRadius.md,
        ),
        SizedBox(width: featured ? AppSpacing.lg : AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpacing.xs,
            children: [
              Text(
                candidate.displayTitle,
                maxLines: featured ? 2 : 1,
                overflow: TextOverflow.ellipsis,
                style: featured
                    ? theme.textTheme.headlineSmall
                    : theme.textTheme.titleSmall,
              ),
              if (version.isNotEmpty) _Tag(version),
              Text(
                song.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: featured ? theme.textTheme.bodyLarge : subtitle,
              ),
              if (featured && album != null)
                Text(
                  album,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: subtitle,
                ),
              if (offset != null)
                Text(
                  '匹配位置 ${formatDuration(offset)}',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(AppRadius.pill),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.onPrimaryContainer,
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.icon,
    required this.title,
    required this.action,
    required this.onPressed,
    this.message,
    this.onRecheck,
  });

  final IconData icon;
  final String title;
  final String? message;
  final String action;
  final VoidCallback onPressed;
  final VoidCallback? onRecheck;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.xxl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircleAvatar(
            radius: 48,
            backgroundColor: theme.colorScheme.primaryContainer,
            foregroundColor: theme.colorScheme.onPrimaryContainer,
            child: Icon(icon, size: 44),
          ),
          const SizedBox(height: AppSpacing.xl),
          Text(
            title,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleLarge,
          ),
          if (message case final message?) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.xl),
          FilledButton(onPressed: onPressed, child: Text(action)),
          if (onRecheck != null)
            TextButton(onPressed: onRecheck, child: const Text('重新检测')),
        ],
      ),
    );
  }
}
